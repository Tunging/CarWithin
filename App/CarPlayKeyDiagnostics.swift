// 按键链路诊断（只读）。目的：在真车机上按几下，就能看出三件事：
//   1. 车机/仪表到底发来哪些键——未映射的键以前是静默丢弃的，现在留一行；
//   2. 按住不放时来源侧的重复频率——每行带"同一来源同一键"与上一次的间隔 Δ；
//   3. 每个键最终发给 iPhone 的 HID 报文——用来核对描述符与实际轮询值。
// 这里只生成日志文本，不参与任何发送决策，也不改变按键行为。
import Foundation

/// 一次按键要发给 iPhone 的动作：HID 报文，或 Siri 命令。
enum CarPlayKeyAction {
    case hid(device: String, deviceName: String, report: Data, release: Data)
    case siri

    static func make(_ control: CarPlayControl) -> CarPlayKeyAction {
        let knobUp = CarPlayInfo.knobReport()
        switch control {
        case .home:
            return .hid(device: CarPlayInfo.HID.knob, deviceName: "旋钮",
                        report: CarPlayInfo.knobReport(home: true), release: knobUp)
        case .back:
            return .hid(device: CarPlayInfo.HID.knob, deviceName: "旋钮",
                        report: CarPlayInfo.knobReport(back: true), release: knobUp)
        case .select:
            return .hid(device: CarPlayInfo.HID.knob, deviceName: "旋钮",
                        report: CarPlayInfo.knobReport(select: true), release: knobUp)
        case .knobPrevious:
            return .hid(device: CarPlayInfo.HID.knob, deviceName: "旋钮",
                        report: CarPlayInfo.knobReport(wheel: -1), release: knobUp)
        case .knobNext:
            return .hid(device: CarPlayInfo.HID.knob, deviceName: "旋钮",
                        report: CarPlayInfo.knobReport(wheel: 1), release: knobUp)
        case .previous:
            return .hid(device: CarPlayInfo.HID.media, deviceName: "媒体",
                        report: Data([CarPlayInfo.MediaKey.previous.rawValue]), release: Data([0]))
        case .playPause:
            return .hid(device: CarPlayInfo.HID.media, deviceName: "媒体",
                        report: Data([CarPlayInfo.MediaKey.playPause.rawValue]), release: Data([0]))
        case .next:
            return .hid(device: CarPlayInfo.HID.media, deviceName: "媒体",
                        report: Data([CarPlayInfo.MediaKey.next.rawValue]), release: Data([0]))
        case .siri:
            return .siri
        case .hookSwitch:
            return .hid(device: CarPlayInfo.HID.telephony, deviceName: "电话",
                        report: Data([CarPlayInfo.TelephonyKey.hookSwitch.rawValue]), release: Data([0]))
        }
    }

    /// "旋钮 报文=00 00 00 FF 释放=00 00 00 00"
    var summary: String {
        switch self {
        case let .hid(_, deviceName, report, release):
            return "\(deviceName) 报文=\(CarPlayKeyDiagnostics.hex(report)) 释放=\(CarPlayKeyDiagnostics.hex(release))"
        case .siri:
            return "Siri 命令 siriAction=2,3"
        }
    }
}

enum CarPlayKeyDiagnostics {
    private static let lock = NSLock()
    /// 每个"来源 + 键"上一次按下的时刻，用来算重复间隔。
    private static var lastPressAt: [String: Date] = [:]

    /// 一行按键诊断：来源 → 映射到的控制、实际报文、与上一次同一来源同一键的间隔。
    static func line(source: String, control: CarPlayControl, action: CarPlayKeyAction, sent: Bool) -> String {
        let key = source + "|" + control.rawValue
        let now = Date()
        lock.lock()
        let previous = lastPressAt[key]
        lastPressAt[key] = now
        lock.unlock()
        var text = "[按键] \(source) → \(control.title)（\(control.rawValue)）\(action.summary)"
        if let previous {
            text += String(format: " Δ=%.0fms", now.timeIntervalSince(previous) * 1000)
        } else {
            text += " Δ=首次"
        }
        if !sent { text += "（CarPlay 未连接，未发送）" }
        return text
    }

    static func hex(_ data: Data) -> String {
        data.isEmpty ? "—" : data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
