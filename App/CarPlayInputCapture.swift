// 输入抓包（诊断用，只记录不发送）。
//
// 目的：一次打包把所有可能的按键通道都挂上，用一次实车骑行就确定「车机到底把按键送到哪」。
// 目前并存的假设有四条，这个文件覆盖前三条，第四条在 ReceiverViewController 的 pressesBegan：
//   1. AVRCP 媒体键（CFMOTO MotoPlay 的假定路径，opencfmoto / motolink 都指向它）→ MPRemoteCommandCenter
//   2. 音频路由 / 蓝牙状态（车机蓝牙模块有没有连上本机）→ AVAudioSession 通知
//   3. 手柄 / HID 遥控 → GCController、GCKeyboard
//   4. 硬件键盘方向键 → UIResponder.pressesBegan（见 ReceiverViewController）
//
// 所有输出都走 onLine → 面板日志 + Documents/Diagnostics/current.log，不改变任何发送行为。
import AVFoundation
import Foundation
import GameController
import MediaPlayer
import UIKit

final class CarPlayInputCapture {
    static let shared = CarPlayInputCapture()

    /// 主线程日志出口，由 ReceiverViewController 接到面板与诊断文件。
    var onLine: ((String) -> Void)?
    /// 抓包行有变化（主线程）；按键抓包页用它实时刷新列表。
    var onRecentChanged: (() -> Void)?

    /// 一次可绑定的物理按键（结构化，不再是一行字符串）。
    struct CapturedKey: Equatable, Sendable {
        /// 稳定标识，绑定用它：`avrcp.nextTrack` / `volume.up` / `keyboard.82` / `gamepad.buttonA`。
        let id: String
        let source: String
        let label: String
        /// 一次事件应该连发几次（音量键一次跳 2 步就是 2）。
        let repeats: Int
        /// 这次是单击还是双击（双击由本文件按时间窗口判定）。
        let gesture: KeyGesture
        var at: Date
    }

    /// 结构化事件（主线程）：绑定层用它把物理键转成 CarPlay 动作。
    var onKey: ((CapturedKey) -> Void)?
    /// 可绑定键的列表有变化。
    var onKeysChanged: (() -> Void)?
    /// Now Playing 抢占状态变了（true=已抢占），后台保活据此让位/收回。
    var onClaimChanged: ((Bool) -> Void)?
    private(set) var recentKeys: [CapturedKey] = []

    /// 自己盯静音播放是否被停（Siri / 车机 HFP / 路由切换都会停它）。
    private var claimWatchdog: Timer?
    private var claimRetries = 0
    /// MPVolumeView 必须挂在视图层级里才能改系统音量。
    private var volumeView: MPVolumeView?
    /// 我们自己重钉导致的音量回调，用来避掉重复计数。
    private var expectedPin: Float?
    private var pinFailedLogged = false
    /// 一轮按键"爆发"的状态：同一次按下（含按住连发）里数几次。
    private struct Burst {
        var lastAt: Date
        var count: Int
        var pending: DispatchWorkItem?
        var longFired: Bool
    }
    private var bursts: [String: Burst] = [:]
    /// 两次事件相隔这么久以内算同一轮（按住时的连发都落在一轮里）。
    static let doubleTapWindow: TimeInterval = 0.28
    /// 爆发内的判定：≥3 次且间隔小于这个值 → 认为按住了。
    static let holdRepeatWindow: TimeInterval = 0.45

    // MARK: - 回环与刷屏防护

    // 实车日志里出现过一次自激回环：抓到一条 AVRCP 后按「透传」发媒体键 HID，
    // iOS 把这条 HID 投给「正在播放的应用」，而接管期间正在播放的就是我们自己，
    // MPRemoteCommandCenter 再触发一次 → 又透传一次。一轮 33ms（正好是一次 HID 往返），
    // 而且每代还会分裂出新的一条，几十秒后四路并行刷日志，主线程被拖死。
    //
    // 现在两道闸：能确认是自己发出去的回响就静默吃掉；同一键每秒超过上限也丢弃。
    /// 刚发出去的媒体控制；同名命令在这个窗口内回来就算回响。
    private var injectedAt: [CarPlayControl: Date] = [:]
    /// 注入记录会被发送队列（后台）写、回响判定（命令回调线程不定）读，用锁护住。
    private let echoLock = NSLock()
    static let echoWindow: TimeInterval = 0.8
    private var echoCount = 0
    private var lastEchoReport = Date.distantPast

    /// 同一键每秒最多放行这么多条，多的丢掉（车机蓝牙模块会几十赫兹重复上报同一个键）。
    static let keyBurstLimit = 8
    private struct KeyWindow {
        var start: Date
        var count: Int
        var dropped: Int
    }
    private var keyWindows: [String: KeyWindow] = [:]

    /// 透传发出媒体键后记一笔，用来识别它绕回来的那一声。
    func noteInjectedMediaControl(_ control: CarPlayControl) {
        guard Self.isMediaControl(control) else { return }
        let stamp = Date()
        echoLock.lock(); injectedAt[control] = stamp; echoLock.unlock()
    }

    /// 接管期间正在播放的就是自己，媒体键发出去只会绕回来，透传没有意义。
    var isClaimingNowPlaying: Bool { nowPlaying }

    private var lastPassThroughNotice = Date.distantPast
    /// 透传被拦下时说一声，不然「按了没反应」很难查。最多 10 秒说一次。
    func notePassThroughBlocked(_ label: String) {
        let now = Date()
        guard now.timeIntervalSince(lastPassThroughNotice) >= 10 else { return }
        lastPassThroughNotice = now
        line("\(label)：接管期间不向音乐透传（iOS 会把媒体键投回本机，自己咬自己）。要控音乐请先「暂停接管」")
    }

    private static func isMediaControl(_ control: CarPlayControl) -> Bool {
        switch control {
        case .playPause, .next, .previous: return true
        default: return false
        }
    }

    private static func mediaControl(forAVRCP name: String) -> CarPlayControl? {
        switch name {
        case "play", "pause", "togglePlayPause": return .playPause
        case "nextTrack", "skipForward": return .next
        case "previousTrack", "skipBackward": return .previous
        default: return nil
        }
    }

    /// 是我们自己刚发出去的控制回响吗？一次注入只回响一次，吃掉后清掉，避免吞掉下一次真按。
    private func consumeEcho(_ name: String) -> Bool {
        guard let control = Self.mediaControl(forAVRCP: name) else { return false }
        let now = Date()
        echoLock.lock()
        let sentAt = injectedAt[control]
        var echoed = false
        if let sentAt {
            injectedAt[control] = nil
            echoed = now.timeIntervalSince(sentAt) < Self.echoWindow
        }
        if echoed { echoCount += 1 }
        let shouldReport = echoed && now.timeIntervalSince(lastEchoReport) >= 3
        if shouldReport { lastEchoReport = now; }
        let count = echoCount
        if shouldReport { echoCount = 0 }
        echoLock.unlock()
        // 回环本身不再逐条记日志（那正是刷屏的来源），最多每 3 秒汇总一行。
        if shouldReport {
            line("媒体键回环：忽略 \(count) 条自己发出的命令（接管期间 iOS 会把媒体键投回本机）")
        }
        return echoed
    }

    /// 每秒上限：超出的丢掉，等这一秒过去再补一行汇总。
    private func admit(_ id: String, label: String, now: Date) -> Bool {
        var window = keyWindows[id] ?? KeyWindow(start: now, count: 0, dropped: 0)
        if now.timeIntervalSince(window.start) >= 1 {
            if window.dropped > 0 { line("\(label)：忽略 \(window.dropped) 条重复上报") }
            window = KeyWindow(start: now, count: 0, dropped: 0)
        }
        window.count += 1
        keyWindows[id] = window
        guard window.count > Self.keyBurstLimit else { return true }
        window.dropped += 1
        keyWindows[id] = window
        return false
    }


    /// 用户开关（默认开）。关掉后仍可手动「开始」，但下次启动投屏不会自动挂。
    static let enabledDefaultsKey = "keyCaptureEnabled"
    static var isEnabledByUser: Bool {
        get { (UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledDefaultsKey) }
    }

    var isRunning: Bool { running }

    /// 主线程状态摘要，写进导出的日志头部和设置页。
    var status: String {
        running ? "已开启（AVRCP \(targets.count) 个，Now Playing=\(nowPlaying ? "是" : "否")）" : "未开启"
    }

    private static let recentLimit = 400
    private var recent: [String] = []
    var recentCount: Int { recent.count }
    var recentText: String { recent.joined(separator: "\n") }
    func clearRecent() {
        recent.removeAll()
        onRecentChanged?()
    }

    private var running = false
    private var targets: [(MPRemoteCommand, Any)] = []
    private var player: AVAudioPlayer?
    private var volumeObservation: NSKeyValueObservation?
    private var lastVolume: Float = 0.5
    private var observers: [NSObjectProtocol] = []
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private init() {}

    /// 带毫秒的行。重复率诊断全靠这个时间戳，所以不复用面板的最小精度时间。
    /// 时间戳在调用线程取，格式化统一在主线程（DateFormatter 不线程安全）。
    /// 供界面层写一行用户操作记录。
    func note(_ text: String) { line(text) }

    /// 记录一次可绑定的物理键（主线程）。同一键只保留最新一条。
    /// `repeats` 用来表达音量键的"一次跳了 n 步"：绑定层会连发 n 次。
    /// 同一个键上如果绑了双击，单击会等一个窗口再提交，避免"单击 + 双击"连发两次动作。
    private func key(_ id: String, source: String, label: String, repeats: Int = 1) {
        let repeats = max(1, min(repeats, 4))
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let now = Date()
            guard self.admit(id, label: label, now: now) else { return }
            var burst = self.bursts[id] ?? Burst(lastAt: now, count: 0, pending: nil, longFired: false)
            let gap = now.timeIntervalSince(burst.lastAt)
            // 隔得太久，算新的一轮。
            if burst.count > 0 && gap >= Self.holdRepeatWindow {
                burst.pending?.cancel()
                burst = Burst(lastAt: now, count: 0, pending: nil, longFired: false)
            }
            burst.lastAt = now
            burst.count += 1

            let hasDouble = KeyBindingStore.hasDouble(for: id)
            let hasLong = KeyBindingStore.hasLong(for: id)
            let needsWindow = hasDouble || hasLong

            switch burst.count {
            case 1:
                if needsWindow {
                    // 先挂起，双击/长按都还有机会；窗口过去还没人跟上就是单击。
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.bursts[id]?.pending = nil
                        self.emit(id: id, source: source, label: label, repeats: repeats, gesture: .single)
                    }
                    burst.pending = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.doubleTapWindow, execute: work)
                } else {
                    self.emit(id: id, source: source, label: label, repeats: repeats, gesture: .single)
                }
            case 2:
                if gap < Self.doubleTapWindow, hasDouble {
                    burst.pending?.cancel()
                    burst.pending = nil
                    self.emit(id: id, source: source, label: label, repeats: repeats, gesture: .double)
                } else if needsWindow {
                    // 间隔超过双击窗口：这次当独立的一击，重新挂窗口。
                    burst.pending?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.bursts[id]?.pending = nil
                        self.emit(id: id, source: source, label: label, repeats: repeats, gesture: .single)
                    }
                    burst.pending = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.doubleTapWindow, execute: work)
                } else {
                    self.emit(id: id, source: source, label: label, repeats: repeats, gesture: .single)
                }
            default:
                if hasLong, !burst.longFired, gap < Self.holdRepeatWindow {
                    // 同一轮里来了第三次且间隔很短：按住了。整轮只认一次长按。
                    burst.longFired = true
                    burst.pending?.cancel()
                    burst.pending = nil
                    self.emit(id: id, source: source, label: label, repeats: repeats, gesture: .long)
                } else if !hasLong, burst.longFired == false, burst.pending == nil {
                    // 没绑长按：继续按就继续当单击，手感才顺。
                    self.emit(id: id, source: source, label: label, repeats: repeats, gesture: .single)
                }
            }
            self.bursts[id] = burst
        }
    }

    private func emit(id: String, source: String, label: String, repeats: Int, gesture: KeyGesture) {
        let captured = CapturedKey(id: id, source: source, label: label,
                                   repeats: repeats, gesture: gesture, at: Date())
        recentKeys.removeAll { $0.id == id }
        recentKeys.insert(captured, at: 0)
        if recentKeys.count > 40 { recentKeys.removeLast(recentKeys.count - 40) }
        onKey?(captured)
        onKeysChanged?()
    }

    /// 硬件键盘的按键由 ReceiverViewController.pressesBegan 转进来。
    func keyFromKeyboard(code: Int, characters: String) {
        key("keyboard.\(code)", source: "键盘", label: "键盘 \(characters.isEmpty ? "#\(code)" : characters)（\(code)）")
    }

    private func line(_ text: String) {
        let now = Date()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let line = "[抓包 \(self.formatter.string(from: now))] \(text)"
            self.onLine?(line)
            self.recent.append(line)
            if self.recent.count > Self.recentLimit { self.recent.removeFirst(self.recent.count - Self.recentLimit) }
            self.onRecentChanged?()
        }
    }

    // MARK: - 生命周期

    func beginIfEnabled() {
        guard Self.isEnabledByUser else {
            line("用户已关闭按键抓包，本次不挂通道（可在设置 → 按键抓包里打开）")
            return
        }
        begin()
    }

    func begin() {
        guard !running else { return }
        running = true
        // 音量重钉打开时先把两个音量键的默认动作补上，否则按下去什么都不会发生。
        if Self.isPinningEnabled { KeyBindingStore.applyVolumeDefaultsIfNeeded() }
        line("开始：AVRCP + 音频路由 + 音量键 + 手柄，共 4 条通道；键盘方向键见 pressesBegan")
        beginAVRCP()
        beginAudioRoute()
        beginGameControllers()
        logRoute("当前路由")
    }

    func end() {
        guard running else { return }
        running = false
        for (command, token) in targets { command.removeTarget(token) }
        targets.removeAll()
        volumeObservation = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        claimWatchdog?.invalidate(); claimWatchdog = nil
        bursts.values.forEach { $0.pending?.cancel() }
        bursts.removeAll()
        keyWindows.removeAll()
        echoLock.lock(); injectedAt.removeAll(); echoCount = 0; echoLock.unlock()
        player?.stop()
        player = nil
        if nowPlaying { nowPlaying = false; onClaimChanged?(false) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        line("已停止")
    }

    // MARK: - 1. AVRCP 媒体键

    private var nowPlaying = false

    private func beginAVRCP() {
        let center = MPRemoteCommandCenter.shared()
        let commands: [(MPRemoteCommand, String)] = [
            (center.playCommand, "play"),
            (center.pauseCommand, "pause"),
            (center.togglePlayPauseCommand, "togglePlayPause"),
            (center.nextTrackCommand, "nextTrack"),
            (center.previousTrackCommand, "previousTrack"),
            (center.skipForwardCommand, "skipForward"),
            (center.skipBackwardCommand, "skipBackward"),
            (center.seekForwardCommand, "seekForward"),
            (center.seekBackwardCommand, "seekBackward"),
            (center.stopCommand, "stop"),
            (center.changePlaybackPositionCommand, "changePlaybackPosition"),
        ]
        for (command, name) in commands {
            let token = command.addTarget { [weak self] event in
                guard let self else { return .commandFailed }
                var detail = ""
                // 自己发出去的媒体键被系统投回来了，静默吃掉，别再透传一遍。
                if self.consumeEcho(name) { return .success }
                if let seek = event as? MPSeekCommandEvent {
                    // begin/end 是唯一能观测到"按住"的地方：FAST_FORWARD / REWIND。
                    detail = seek.type == .beginSeeking ? " begin（按住开始）" : " end（松开）"
                } else if let position = event as? MPChangePlaybackPositionCommandEvent {
                    detail = String(format: " %.2fs", position.positionTime)
                }
                self.line("AVRCP \(name)\(detail)")
                self.key("avrcp.\(name)", source: "AVRCP", label: "AVRCP \(name)")
                // 吃掉事件：抓包期间不让 iOS 顺带去做默认动作（例如真的切歌）。
                return .success
            }
            targets.append((command, token))
        }
        line("AVRCP 已注册 \(commands.count) 个命令（是否收到取决于本机是否为 Now Playing）")
        claimNowPlaying()
    }

    /// 成为 Now Playing 需要：**非混音**会话 + 真的在放音 + nowPlayingInfo。
    /// 不强行换类别（CarAudio 路径需要 .playAndRecord），但必须把 mixWithOthers 去掉：
    /// 混音会话永远不会是「正在播放」，媒体键就不会投递到这里。
    private func claimNowPlaying() {
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [])
            } else if session.categoryOptions.contains(.mixWithOthers) {
                try session.setCategory(session.category, mode: session.mode,
                                        options: session.categoryOptions.subtracting(.mixWithOthers))
            }
            try session.setActive(true)
            try startSilentPlayer()
            publishNowPlayingInfo()
            let wasClaiming = nowPlaying
            nowPlaying = true
            if !wasClaiming {
                claimRetries = 0
                line("已抢占 Now Playing（类别=\(session.category.rawValue)，混音=\(session.categoryOptions.contains(.mixWithOthers))）；若正在放歌可能被暂停")
                onClaimChanged?(true)
            }
            startClaimWatchdog()
        } catch {
            // 这里**不**通知后台保活收回会话：那会让两个静音播放互相抢，
            // 而且抓包还在运行，它会自己继续重试。
            if nowPlaying { nowPlaying = false }
            if claimRetries <= 3 || claimRetries % 10 == 0 {
                line("抢占 Now Playing 失败：\(error.localizedDescription)（会继续重试）")
            }
        }
        if volumeObservation == nil { observeVolume(session) }
    }

    private func startSilentPlayer() throws {
        if let player, player.isPlaying { return }
        let player = try AVAudioPlayer(data: Self.silentWAV())
        player.numberOfLoops = -1
        player.volume = 0
        guard player.play() else { throw NSError(domain: "CarWithin", code: 1,
                                                 userInfo: [NSLocalizedDescriptionKey: "系统拒绝播放静音"]) }
        self.player = player
        pinVolume()
    }

    private func publishNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            // 接管期间这块会出现在锁屏、控制中心和车机的「正在播放」上，
            // 写品牌名会让人以为在放我们的音频，所以直接写明状态。
            MPMediaItemPropertyTitle: "按键接管中",
            MPMediaItemPropertyArtist: "CarWithin",
            MPMediaItemPropertyAlbumTitle: "车把按键 → CarPlay",
            MPMediaItemPropertyPlaybackDuration: 3600,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
    }

    /// 静音播放随时可能被 Siri、车机 HFP、路由切换停掉；停了就不再是 Now Playing。
    /// 这里自己盯，不依赖后台保活（它已经把会话让给我们了）。
    private func startClaimWatchdog() {
        guard claimWatchdog == nil else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.running, self.nowPlaying, self.player?.isPlaying != true else { return }
            self.claimRetries += 1
            if self.claimRetries <= 3 || self.claimRetries % 10 == 0 {
                self.line("静音播放被停，第 \(self.claimRetries) 次重新抢占 Now Playing")
            }
            self.claimNowPlaying()
        }
        RunLoop.main.add(timer, forMode: .common)
        claimWatchdog = timer
    }

    // MARK: - 3. 音量键（可选：重钉后当方向键）

    /// 重钉目标：中间值，两个方向都有余量。
    static let pinLevel: Float = 0.5
    static let pinDefaultsKey = "volumePinEnabled"
    /// 把音量键当方向键用：每次音量变化后立刻把音量设回中间值。
    static var isPinningEnabled: Bool {
        get { (UserDefaults.standard.object(forKey: pinDefaultsKey) as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: pinDefaultsKey) }
    }

    /// MPVolumeView 必须在视图层级里，它内部的 slider 才能改系统音量。
    func attachVolumeControl(to host: UIView) {
        if let volumeView, volumeView.window != nil { return }
        volumeView?.removeFromSuperview()
        let view = MPVolumeView(frame: CGRect(x: -3000, y: -3000, width: 100, height: 100))
        view.showsRouteButton = false
        view.showsVolumeSlider = true
        host.addSubview(view)
        volumeView = view
    }

    private var volumeSlider: UISlider? {
        volumeView?.subviews.compactMap { $0 as? UISlider }.first
    }

    /// 把系统音量拉回中间值。iOS 没有公开 API，只能借 MPVolumeView 的滑杆（审核 2.5.9 风险）。
    private func pinVolume(attempt: Int = 0) {
        guard Self.isPinningEnabled else { return }
        guard let slider = volumeSlider else {
            if !pinFailedLogged {
                pinFailedLogged = true
                line("找不到系统音量滑杆，无法重钉：音量会被按键推满")
            }
            return
        }
        expectedPin = Self.pinLevel
        if abs(slider.value - Self.pinLevel) > 0.001 { slider.setValue(Self.pinLevel, animated: false) }
        // 两个事件都发：新版 iOS 上只发 touchUpInside 有时不生效，音量会一路漂走。
        slider.sendActions(for: .valueChanged)
        slider.sendActions(for: .touchUpInside)
        lastVolume = Self.pinLevel
        guard attempt < 2 else {
            if !pinFailedLogged {
                pinFailedLogged = true
                line("重钉没有生效：系统音量仍会随按键变化")
            }
            return
        }
        // 120 ms 后核一次：没拉回来就再试（每多一次都用全量事件）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, Self.isPinningEnabled, self.nowPlaying else { return }
            let actual = AVAudioSession.sharedInstance().outputVolume
            guard abs(actual - Self.pinLevel) > 0.06 else { return }
            self.pinVolume(attempt: attempt + 1)
        }
    }

    /// 打开开关/套用预设时立刻把音量拉回中间值。
    /// 没占到 Now Playing 时不动系统音量，免得用户只是翻设置音量就被改。
    func applyVolumePinNow() { guard nowPlaying else { return }; pinVolume() }

    /// 设置页上的状态文字。
    var volumePinStatus: String {
        guard Self.isPinningEnabled else { return "关闭：音量键只改音量" }
        return volumeSlider == nil ? "已开启，但找不到系统音量滑杆" : "已开启：音量固定 50%，按键当作方向键"
    }

    /// ▲▼ 车把音量键唯一的观测方式：系统音量的变化（iOS 音量 16 档）。
    private func observeVolume(_ session: AVAudioSession) {
        lastVolume = session.outputVolume
        if Self.isPinningEnabled { pinVolume() }
        volumeObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let self, let value = change.newValue else { return }
            DispatchQueue.main.async { self.volumeChanged(to: value) }
        }
    }

    private func volumeChanged(to value: Float) {
        // 我们自己重钉引起的回调：吃掉，不要当成一次按键。
        if let expected = expectedPin {
            expectedPin = nil
            if abs(value - expected) < 0.02 { lastVolume = value; return }
        }
        let delta = value - lastVolume
        lastVolume = value
        guard abs(delta) >= 0.0625 / 2 else { return }
        let steps = max(1, Int((abs(delta) / 0.0625).rounded()))
        let up = delta > 0
        let asKeys = Self.isPinningEnabled && nowPlaying
        line(String(format: "音量 %.2f（Δ%+.2f，约 %d 步）%@", value, delta, steps,
                    asKeys ? "→ 方向键 1 次，已重钉回 0.5" : "（仅记录）"))
        if asKeys {
            // 只按方向算一次：车机可能发的是"绝对音量"（每次都给同一个目标值），
            // 步数在这种情形下不代表按了几下，连发会一次跳好几格。
            key(up ? "volume.up" : "volume.down", source: "音量", label: up ? "音量 ▲" : "音量 ▼")
            pinVolume()
        }
    }

    // MARK: - 2. 音频路由 / 蓝牙状态

    private func beginAudioRoute() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            self?.logRoute("路由变化（\(Self.describe(reason))）")
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            self?.line("音频被打断：\(type == .began ? "开始" : type == .ended ? "结束" : "未知")")
            // Siri / 通话占完会话后要抢回来，否则音量键和 AVRCP 都会失效。
            guard type == .ended, let self, self.running else { return }
            self.claimNowPlaying()
        })
    }

    private func logRoute(_ tag: String) {
        let session = AVAudioSession.sharedInstance()
        func describe(_ ports: [AVAudioSessionPortDescription]) -> String {
            ports.isEmpty ? "无" : ports.map { "\($0.portType.rawValue)/\($0.portName)" }.joined(separator: "、")
        }
        line("\(tag)：输出=\(describe(session.currentRoute.outputs)) 输入=\(describe(session.currentRoute.inputs)) 其他音频=\(session.isOtherAudioPlaying) 类别=\(session.category.rawValue)")
    }

    private static func describe(_ reason: AVAudioSession.RouteChangeReason?) -> String {
        switch reason {
        case .newDeviceAvailable: return "接入新设备"
        case .oldDeviceUnavailable: return "设备断开"
        case .categoryChange: return "类别改变"
        case .override: return "被覆盖"
        case .wakeFromSleep: return "唤醒"
        case .noSuitableRouteForCategory: return "无适合路由"
        case .routeConfigurationChange: return "路由配置改变"
        default: return "其它"
        }
    }

    // MARK: - 3. 手柄 / HID 遥控

    private func beginGameControllers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            self?.line("手柄接入：\(controller.vendorName ?? "未知") 类别=\(controller.productCategory) 扩展=\(controller.extendedGamepad != nil)")
            self?.observe(controller)
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            self?.line("手柄断开：\(controller.vendorName ?? "未知")")
        })
        observers.append(center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] note in
            guard let keyboard = note.object as? GCKeyboard else { return }
            self?.line("键盘接入：\(keyboard.vendorName ?? "未知")")
        })
        observers.append(center.addObserver(forName: .GCKeyboardDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            self?.line("键盘断开")
        })
        let existing = GCController.controllers()
        existing.forEach { observe($0) }
        line("手柄通道就绪，当前已连接 \(existing.count) 个")
    }

    /// 手柄按键当作可绑定的键：如果仪表其实是以蓝牙手柄/遥控的身份发键，这里就能收到。
    private func observe(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        pad.valueChangedHandler = { [weak self] _, element in
            guard let self, let button = Self.gamepadButton(element, pad) else { return }
            let pressed = (element as? GCControllerButtonInput)?.isPressed ?? false
            self.line("手柄 \(button.label) \(pressed ? "按下" : "松开")")
            if pressed { self.key("gamepad.\(button.id)", source: "手柄", label: "手柄 \(button.label)") }
        }
    }

    private static func gamepadButton(_ element: GCControllerElement, _ pad: GCExtendedGamepad) -> (id: String, label: String)? {
        if element === pad.buttonA { return ("buttonA", "A") }
        if element === pad.buttonB { return ("buttonB", "B") }
        if element === pad.buttonX { return ("buttonX", "X") }
        if element === pad.buttonY { return ("buttonY", "Y") }
        if element === pad.leftShoulder { return ("leftShoulder", "LB") }
        if element === pad.rightShoulder { return ("rightShoulder", "RB") }
        if element === pad.dpad.up { return ("dpadUp", "方向 ↑") }
        if element === pad.dpad.down { return ("dpadDown", "方向 ↓") }
        if element === pad.dpad.left { return ("dpadLeft", "方向 ←") }
        if element === pad.dpad.right { return ("dpadRight", "方向 →") }
        if element === pad.buttonMenu { return ("menu", "Menu") }
        if element === pad.buttonOptions { return ("options", "Options") }
        return nil
    }

    // MARK: - 静音 WAV

    /// 1 秒 8 kHz 单声道 16 位静音，做成一整个内存中的 WAV。
    private static func silentWAV(sampleRate: Int = 8000, seconds: Int = 1) -> Data {
        let rate = UInt32(max(1, sampleRate))
        let dataSize = rate * UInt32(max(1, seconds)) * 2
        var wav = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36) + dataSize)
        wav.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))          // PCM
        append(UInt16(1))          // 单声道
        append(rate)
        append(rate * 2)           // byte rate
        append(UInt16(2))          // block align
        append(UInt16(16))         // 位深
        wav.append(contentsOf: Array("data".utf8))
        append(dataSize)
        wav.append(Data(count: Int(dataSize)))
        return wav
    }
}
