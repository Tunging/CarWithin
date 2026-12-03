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

    /// 「音量键当方向键」打开时，给两个音量键补默认动作（骑手没显式设过才补）。
    /// 默认：音量 ▲ = 上一项，音量 ▼ = 下一项 —— 和车把上下键的方向一致。
    static func applyVolumeDefaultsIfNeeded() {
        if control(for: "volume.up") == nil { set(.knobPrevious, for: "volume.up") }
        if control(for: "volume.down") == nil { set(.knobNext, for: "volume.down") }
    }
}
