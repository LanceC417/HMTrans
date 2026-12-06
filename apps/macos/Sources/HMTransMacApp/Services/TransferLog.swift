import Foundation
import OSLog

private let transferFlowLog = Logger(subsystem: "com.linksc.hmtrans.mac", category: "flow")

/// 统一日志同时写 OSLog 与文件。
/// OSLog 的 info 级消息默认只在内存中，事后用 log show 看不到；传输状态机出问题时
/// 只能靠文件日志回溯「首帧 / 协商 / 断连 / 恢复」的时序，因此这里保留文件兜底。
private enum TransferFileLog {
    private static let queue = DispatchQueue(label: "HMTrans.FileLog")
    private static let maximumBytes: UInt64 = 10 * 1_024 * 1_024
    /// 只在串行 queue 内读写；显式标注避免 Swift 6 把文件日志状态当成并发共享变量。
    nonisolated(unsafe) private static var prepared = false

    static func append(level: String, event: String, fields: String) {
        let stamp = Self.formatter.string(from: Date())
        var line = "\(stamp) \(level) \(event)"
        if !fields.isEmpty { line += "|\(fields)" }
        line += "\n"
        let data = Data(line.utf8)
        queue.async {
            guard let url = Self.logURL() else { return }
            Self.prepareIfNeeded(url: url)
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            Self.rotateIfNeeded(url: url)
        }
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private static func logDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent("Logs/HMTrans", isDirectory: true)
    }

    private static func logURL() -> URL? {
        guard let directory = logDirectory() else { return nil }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("transfer.log", isDirectory: false)
    }

    private static func prepareIfNeeded(url: URL) {
        guard !prepared else { return }
        prepared = true
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
    }

    private static func rotateIfNeeded(url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              size > maximumBytes else { return }
        let archived = url.deletingLastPathComponent().appendingPathComponent("transfer.1.log")
        try? FileManager.default.removeItem(at: archived)
        try? FileManager.default.moveItem(at: url, to: archived)
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }
}

/// 只记录事件名与结构化字段；调用方负责脱敏，不传文件内容和配对码。
func logFlow(_ event: String, _ fields: String = "") {
    transferFlowLog.info("\(event, privacy: .public)|\(fields, privacy: .public)")
    TransferFileLog.append(level: "I", event: event, fields: fields)
}

func logWarn(_ event: String, _ fields: String = "") {
    transferFlowLog.warning("\(event, privacy: .public)|\(fields, privacy: .public)")
    TransferFileLog.append(level: "W", event: event, fields: fields)
}

func logErrorFlow(_ event: String, _ fields: String = "") {
    transferFlowLog.error("\(event, privacy: .public)|\(fields, privacy: .public)")
    TransferFileLog.append(level: "E", event: event, fields: fields)
}

func basenameForLog(_ path: String) -> String {
    (path as NSString).lastPathComponent
}
