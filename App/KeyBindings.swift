// 按键绑定：把"抓包里实际收到的物理键"绑到 CarPlay 动作上，存本机，立即生效。
//
// 为什么单独一层：春风这类车机的按键通道事先不知道（蓝牙 AVRCP / 车机 HID / 硬件键盘 都有可能），
// 所以不在代码里写死映射，而是在车旁现场绑：按一下车把键，抓包页出现它，再给它选一个动作。
// 绑定立即生效，不需要重新打包或重启投屏。
import Foundation

/// 同一个物理键上的手势。目前只区分单击与双击：AVRCP 与音量通道都给不出按下/抬起，
/// 所以拿不到长按；双击靠两次事件的时间间隔判定。
enum KeyGesture: String, Codable, CaseIterable {
    case single, double, long

    var title: String {
        switch self {
        case .single: return "单击"
        case .double: return "双击"
        case .long: return "长按"
        }
    }

    /// 说明用的短句，写在菜单里让人知道当前绑的是什么。
    var storageSuffix: String? {
        switch self {
        case .single: return nil
        case .double: return "@double"
        case .long: return "@long"
        }
    }

    /// 存储键：单击沿用裸 keyID（旧数据直接兼容），双击/长按各加后缀。
    func storageKey(_ keyID: String) -> String {
        keyID + (storageSuffix ?? "")
    }

    static func baseKeyID(_ storageKey: String) -> String {
        for gesture in KeyGesture.allCases {
            if let suffix = gesture.storageSuffix, storageKey.hasSuffix(suffix) {
                return String(storageKey.dropLast(suffix.count))
            }
        }
        return storageKey
    }

    /// 从存储键反推手势（没有后缀就是单击）。
    static func from(storageKey: String) -> KeyGesture {
        for gesture in KeyGesture.allCases {
            if let suffix = gesture.storageSuffix, storageKey.hasSuffix(suffix) { return gesture }
        }
        return .single
    }
}

enum KeyBindingStore {
    private static let defaultsKey = "keyBindings"

    /// 键标识 → 动作。键标识由 CarPlayInputCapture 生成，例如 `avrcp.nextTrack`、`volume.up`，
    /// 或 `keyboard.82`、`gamepad.buttonA`。
    /// 只含单击绑定（旧接口的语义），完整快照用 `raw`。
    static var all: [String: CarPlayControl] {
        guard let raw = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] else { return [:] }
        return raw.compactMapValues(CarPlayControl.init(rawValue:))
            .filter { $0.key.hasSuffix("@double") == false }
    }

    /// 某个键的全部手势绑定，用来渲染一行里的「单击 / 双击」。
    static func gestures(for keyID: String) -> [KeyGesture] {
        KeyGesture.allCases.filter { control(for: keyID, gesture: $0) != nil }
    }

    static func control(for keyID: String, gesture: KeyGesture = .single) -> CarPlayControl? {
        guard let name = UserDefaults.standard.dictionary(forKey: defaultsKey)?[gesture.storageKey(keyID)] as? String else { return nil }
        return CarPlayControl(rawValue: name)
    }

    /// nil 表示取消这个键在这个手势上的绑定。
    static func set(_ control: CarPlayControl?, for keyID: String, gesture: KeyGesture = .single) {
        var raw = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
        let storage = gesture.storageKey(keyID)
        if let control {
            raw[storage] = control.rawValue
        } else {
            raw.removeValue(forKey: storage)
        }
        UserDefaults.standard.set(raw, forKey: defaultsKey)
    }

    /// 这个键上有没有绑双击/长按——决定单击要不要等窗口。
    static func hasDouble(for keyID: String) -> Bool {
        control(for: keyID, gesture: .double) != nil
    }
    static func hasLong(for keyID: String) -> Bool {
        control(for: keyID, gesture: .long) != nil
    }
    /// 单击需要等窗口吗：绑了双击或长按就得等，否则零延迟。
    static func needsHoldWindow(for keyID: String) -> Bool {
        hasDouble(for: keyID) || hasLong(for: keyID)
    }

    /// 某个动作现在绑在哪个键的哪个手势上（一个动作只保留一个绑定）。
    static func binding(for control: CarPlayControl) -> (keyID: String, gesture: KeyGesture)? {
        for (storage, name) in raw where CarPlayControl(rawValue: name) == control {
            return (KeyGesture.baseKeyID(storage), KeyGesture.from(storageKey: storage))
        }
        return nil
    }

    /// 把动作绑到某个键的手势上；同一个动作之前的绑定会被清掉（一个动作只留一个）。
    static func assign(_ control: CarPlayControl, to keyID: String, gesture: KeyGesture) {
        var next = raw.filter { CarPlayControl(rawValue: $0.value) != control }
        next[gesture.storageKey(keyID)] = control.rawValue
        replaceAll(next)
    }

    /// 取消某个动作的全部绑定。
    static func clearBinding(for control: CarPlayControl) {
        replaceAll(raw.filter { CarPlayControl(rawValue: $0.value) != control })
    }

    /// 可选的按键：已知的固定五个 + 已绑定的 + 本次抓到的，去重后固定键排前面。
    static var availableKeyIDs: [String] {
        let builtIn = ["volume.up", "volume.down", "avrcp.previousTrack", "avrcp.nextTrack", "avrcp.togglePlayPause"]
        var ids = Set(builtIn)
        ids.formUnion(raw.keys.map(KeyGesture.baseKeyID))
        ids.formUnion(CarPlayInputCapture.shared.recentKeys.map(\.id))
        let rest = ids.subtracting(builtIn).sorted { label(for: $0) < label(for: $1) }
        return builtIn.filter(ids.contains) + rest
    }

    /// 绑定了动作的物理键个数（同一键的单击与双击只算一个）。
    static var boundKeyCount: Int {
        Set(all.keys.map(KeyGesture.baseKeyID)).count
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    /// 原始快照（键标识 → 动作名），预设靠它保存与还原。
    static var raw: [String: String] {
        (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
    }

    /// 整表替换；动作名无效的条目直接丢掉，避免坏数据卡住整份绑定。
    static func replaceAll(_ raw: [String: String]) {
        UserDefaults.standard.set(raw.filter { CarPlayControl(rawValue: $0.value) != nil }, forKey: defaultsKey)
    }

    // MARK: 未绑定时的媒体键透传

    private static let passthroughKey = "mediaPassthroughEnabled"
    /// 没配导航动作的 ◀ ▶ ★ 是否照常切歌（默认开）。关掉就是彻底静默。
    static var mediaPassthroughEnabled: Bool {
        get { (UserDefaults.standard.object(forKey: passthroughKey) as? Bool) ?? true }
        set { UserDefaults.standard.set(newValue, forKey: passthroughKey) }
    }

    /// AVRCP 键对应的媒体动作：把车把还原成"普通媒体键"。
    /// 不含 seek / fast-forward：按住那种会连发，透传会刷屏。
    static func passthroughControl(for keyID: String) -> CarPlayControl? {
        switch keyID {
        case "avrcp.previousTrack", "avrcp.skipBackward": return .previous
        case "avrcp.nextTrack", "avrcp.skipForward": return .next
        case "avrcp.play", "avrcp.pause", "avrcp.togglePlayPause": return .playPause
        default: return nil
        }
    }

    /// 键标识的可读名字。预设里的键本次可能还没按过，没有现成的 label，用这个兜底。
    static func label(for keyID: String) -> String {
        if keyID.hasPrefix("avrcp.") { return "AVRCP " + keyID.dropFirst(6) }
        if keyID.hasPrefix("keyboard.") { return "键盘 #" + keyID.dropFirst(9) }
        if keyID.hasPrefix("gamepad.") { return "手柄 " + keyID.dropFirst(8) }
        switch keyID {
        case "volume.up": return "音量 ▲"
        case "volume.down": return "音量 ▼"
        default: return keyID
        }
    }

    /// 「音量键当方向键」打开时，给两个音量键补默认动作（骑手没显式设过才补）。
    /// 默认：音量 ▲ = 上一项，音量 ▼ = 下一项 —— 和车把上下键的方向一致。
    static func applyVolumeDefaultsIfNeeded() {
        if control(for: "volume.up") == nil { set(.knobPrevious, for: "volume.up") }
        if control(for: "volume.down") == nil { set(.knobNext, for: "volume.down") }
    }
}

// MARK: - 预设方案

/// 一套完整的车把按键方案：键 → 动作，外加「音量键当方向键」的开关。
/// 预设存在本机 UserDefaults，套用后立即生效，不需要重打包。
struct KeyBindingPreset: Codable, Identifiable, Equatable {
    var name: String
    /// 键标识 → CarPlayControl.rawValue
    var bindings: [String: String]
    /// 套用时是否开启音量重钉（音量键当方向键）
    var volumePin: Bool

    var id: String { name }
    /// 方案里覆盖的物理键数（单击与双击算同一个键）。
    var controlCount: Int { Set(bindings.keys.map(KeyGesture.baseKeyID)).count }
}

enum KeyBindingPresets {
    private static let defaultsKey = "keyBindingPresets"
    private static let seededKey = "keyBindingPresetsSeeded"

    /// 内置方案之一：纯导航。◀ 返回 · ▶ 主页 · ★ 选择 · ▲ 上一项 · ▼ 下一项。
    /// 键位按 CFMOTO 150 AURA + 春风 5 寸的实测结果写。
    static let builtIn = KeyBindingPreset(name: "5 键（导航优先）", bindings: [
        "avrcp.previousTrack": CarPlayControl.back.rawValue,
        "avrcp.nextTrack": CarPlayControl.home.rawValue,
        "avrcp.togglePlayPause": CarPlayControl.select.rawValue,
        "volume.up": CarPlayControl.knobPrevious.rawValue,
        "volume.down": CarPlayControl.knobNext.rawValue,
    ], volumePin: true)

    /// 内置方案之二：导航 + 双击唱歌。单击做导航，双击顺手切歌，不用切方案。
    static let navAndMusic = KeyBindingPreset(name: "导航 + 双击音乐", bindings: [
        "avrcp.previousTrack": CarPlayControl.back.rawValue,
        "avrcp.nextTrack": CarPlayControl.home.rawValue,
        "avrcp.togglePlayPause": CarPlayControl.select.rawValue,
        "avrcp.previousTrack@double": CarPlayControl.previous.rawValue,
        "avrcp.nextTrack@double": CarPlayControl.next.rawValue,
        "avrcp.togglePlayPause@double": CarPlayControl.playPause.rawValue,
        "volume.up": CarPlayControl.knobPrevious.rawValue,
        "volume.down": CarPlayControl.knobNext.rawValue,
    ], volumePin: true)

    static var builtIns: [KeyBindingPreset] { [builtIn, navAndMusic] }

    static var presets: [KeyBindingPreset] {
        get {
            guard let data = UserDefaults.standard.data(forKey: defaultsKey),
                  let list = try? JSONDecoder().decode([KeyBindingPreset].self, from: data) else { return [] }
            return list
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: defaultsKey)
        }
    }

    /// 首次运行种入内置方案。
    static func seedIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: seededKey) else { return }
        UserDefaults.standard.set(true, forKey: seededKey)
        guard presets.isEmpty else { return }
        presets = builtIns
    }

    /// 把缺的内置方案补回来（删过或老版本升级用），返回补了几个。
    @discardableResult
    static func addMissingBuiltIns() -> Int {
        var list = presets
        var added = 0
        for preset in builtIns where !list.contains(where: { $0.name == preset.name }) {
            list.append(preset)
            added += 1
        }
        if added > 0 { presets = list }
        return added
    }

    /// 把当前绑定存成预设（同名覆盖），返回最终用的名字。
    @discardableResult
    static func saveCurrent(as name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let final = trimmed.isEmpty ? "方案 \(presets.count + 1)" : trimmed
        let preset = KeyBindingPreset(name: final, bindings: KeyBindingStore.raw,
                                      volumePin: CarPlayInputCapture.isPinningEnabled)
        var list = presets
        if let index = list.firstIndex(where: { $0.name == final }) {
            list[index] = preset
        } else {
            list.append(preset)
        }
        presets = list
        return final
    }

    static func apply(_ preset: KeyBindingPreset) {
        KeyBindingStore.replaceAll(preset.bindings)
        CarPlayInputCapture.isPinningEnabled = preset.volumePin
        if preset.volumePin { CarPlayInputCapture.shared.applyVolumePinNow() }
        lastAppliedName = preset.name
    }

    static func delete(named name: String) {
        presets = presets.filter { $0.name != name }
        if lastAppliedName == name { lastAppliedName = nil }
    }

    // MARK: 调整已保存的方案

    private static let lastAppliedKey = "keyBindingPresetsLastApplied"

    /// 最近套用的方案名。骑手改过绑定后它仍是"基准"，用来判断能不能「更新」。
    static var lastAppliedName: String? {
        get { UserDefaults.standard.string(forKey: lastAppliedKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastAppliedKey) }
    }

    static var lastApplied: KeyBindingPreset? {
        guard let name = lastAppliedName else { return nil }
        return presets.first { $0.name == name }
    }

    /// 用当前绑定（含音量重钉开关）覆盖掉这个方案，名字不变。
    static func update(_ preset: KeyBindingPreset) {
        var list = presets
        guard let index = list.firstIndex(where: { $0.name == preset.name }) else { return }
        list[index] = KeyBindingPreset(name: preset.name, bindings: KeyBindingStore.raw,
                                       volumePin: CarPlayInputCapture.isPinningEnabled)
        presets = list
        lastAppliedName = preset.name
    }

    /// 改名（不动绑定）。返回最终名字；空名或原名时返回 nil。
    @discardableResult
    static func rename(_ preset: KeyBindingPreset, to newName: String) -> String? {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != preset.name else { return nil }
        var list = presets
        guard let index = list.firstIndex(where: { $0.name == preset.name }) else { return nil }
        var final = trimmed
        var suffix = 2
        while list.contains(where: { $0.name == final }) {
            final = "\(trimmed) \(suffix)"
            suffix += 1
        }
        list[index].name = final
        presets = list
        if lastAppliedName == preset.name { lastAppliedName = final }
        return final
    }

    /// 「恢复默认」时清掉基准，避免"更新某方案"挂在已经不用的绑定上。
    static func clearLastApplied() { lastAppliedName = nil }

    /// 当前绑定（含音量重钉开关）是否就等于这个预设。
    static func isActive(_ preset: KeyBindingPreset) -> Bool {
        KeyBindingStore.raw == preset.bindings && CarPlayInputCapture.isPinningEnabled == preset.volumePin
    }
}
