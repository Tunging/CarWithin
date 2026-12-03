import Foundation

/// Bounded, on-device diagnostics. No network upload; exclude logs from backups.
enum LocalDiagnosticLog {
    private static let queue = DispatchQueue(label: "CarWithin.diagnostic-log", qos: .utility)
    private static let maximumBytes = 512 * 1024
    private static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Diagnostics", isDirectory: true)
    }
    static func append(_ line: String) {
        queue.async {
            do {
                var folder = directory
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var values = URLResourceValues(); values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
                let file = folder.appendingPathComponent("current.log")
                if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size >= maximumBytes {
                    let previous = folder.appendingPathComponent("previous.log")
                    try? FileManager.default.removeItem(at: previous)
                    try FileManager.default.moveItem(at: file, to: previous)
                }
                // Defensive redaction for accidentally interpolated credentials in future logs.
                let clean = line.replacingOccurrences(of: #"(?i)(password|pwd|privateKey|pairingKey)\s*[=:]\s*[^\s,}]+"#, with: "$1=<redacted>", options: .regularExpression)
                let bytes = Data((clean.prefix(8192) + "\n").utf8)
                if !FileManager.default.fileExists(atPath: file.path) {
                    try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } else {
                    let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
                    try handle.seekToEnd(); try handle.write(contentsOf: bytes)
                }
            } catch { /* Diagnostics must not stop a projection session. */ }
        }
    }
    /// 导出全部日志（上一份 + 当前）成一个带时间戳的文件，供分享给别人看。
    /// `header` 由调用方拼环境信息（车型、输出方式、抓包状态），打开文件就能看出是什么场景。
    static func export(header: String = "", completion: @escaping (URL?) -> Void) {
        queue.async {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = formatter.string(from: Date())
            var text = "CarWithin 诊断日志\n导出时间：\(stamp)\n"
            if !header.isEmpty { text += header.hasSuffix("\n") ? header : header + "\n" }
            var wroteAny = false
            for name in ["previous.log", "current.log"] {
                guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { continue }
                wroteAny = true
                text += "\n---- \(name)（\(data.count) 字节）----\n"
                text += String(decoding: data, as: UTF8.self)
            }
            if !wroteAny { text += "\n（快照时日志还是空的）\n" }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("CarWithin-diagnostics-\(stamp).txt")
            do {
                try Data(text.utf8).write(to: url, options: .atomic)
                DispatchQueue.main.async { completion(url) }
            } catch {
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }
}
