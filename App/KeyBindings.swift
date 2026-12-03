// 按键绑定：把"抓包里实际收到的物理键"绑到 CarPlay 动作上，存本机，立即生效。
//
// 为什么单独一层：春风这类车机的按键通道事先不知道（蓝牙 AVRCP / 车机 HID / 硬件键盘 都有可能），
// 所以不在代码里写死映射，而是在车旁现场绑：按一下车把键，抓包页出现它，再给它选一个动作。
// 绑定立即生效，不需要重新打包或重启投屏。
import Foundation

enum KeyBindingStore {
    private static let defaultsKey = "keyBindings"

    /// 键标识 → 动作。键标识由 CarPlayInputCapture 生成，例如 `avrcp.nextTrack`、`volume.up`，
    /// 或 `keyboard.82`、`gamepad.buttonA`。
    static var all: [String: CarPlayControl] {
        guard let raw = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] else { return [:] }
        return raw.compactMapValues(CarPlayControl.init(rawValue:))
    }

    static func control(for keyID: String) -> CarPlayControl? {
        guard let name = UserDefaults.standard.dictionary(forKey: defaultsKey)?[keyID] as? String else { return nil }
        return CarPlayControl(rawValue: name)
    }

    /// nil 表示取消这个键的绑定。
    static func set(_ control: CarPlayControl?, for keyID: String) {
        var raw = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
        if let control {
            raw[keyID] = control.rawValue
        } else {
            raw.removeValue(forKey: keyID)
        }
        UserDefaults.standard.set(raw, forKey: defaultsKey)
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
    var controlCount: Int { bindings.count }
}

enum KeyBindingPresets {
    private static let defaultsKey = "keyBindingPresets"
    private static let seededKey = "keyBindingPresetsSeeded"

    /// 首次启动预置的一套方案：按 CFMOTO 150 AURA + 春风 5 寸的实测键位写。
    /// ◀ 返回 · ▶ 主页 · ★ 选择 · ▲ 上一项 · ▼ 下一项（音量重钉打开）。
    static let builtIn = KeyBindingPreset(name: "5 键（实测推荐）", bindings: [
        "avrcp.previousTrack": CarPlayControl.back.rawValue,
        "avrcp.nextTrack": CarPlayControl.home.rawValue,
        "avrcp.togglePlayPause": CarPlayControl.select.rawValue,
        "volume.up": CarPlayControl.knobPrevious.rawValue,
        "volume.down": CarPlayControl.knobNext.rawValue,
    ], volumePin: true)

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

    /// 只在第一次运行、且一条预设都没有时种入内置方案。
    static func seedIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: seededKey) else { return }
        UserDefaults.standard.set(true, forKey: seededKey)
        guard presets.isEmpty else { return }
        presets = [builtIn]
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
    }

    static func delete(named name: String) {
        presets = presets.filter { $0.name != name }
    }

    /// 当前绑定（含音量重钉开关）是否就等于这个预设。
    static func isActive(_ preset: KeyBindingPreset) -> Bool {
        KeyBindingStore.raw == preset.bindings && CarPlayInputCapture.isPinningEnabled == preset.volumePin
    }
}
