import CryptoKit
import Darwin
import Foundation

/// 单个普通文件的产品上限（目录树按 512 GiB 总量单独限制）。
public let hmTransMaxSingleFileBytes: Int64 = 50 * 1_024 * 1_024 * 1_024

/// 已落盘前缀的内容复验结果。
struct ReceiveResumePlan {
    let verifiedOffset: Int64
    let verifiedBlockCount: Int
}

/// 接收端为单文件续传维护的块哈希 sidecar。
///
/// 仅凭 .part 文件大小恢复偏移是不安全的：崩溃、磁盘写回乱序或旧版本写入的
/// 半块数据都可能让大小正确的前缀内容错误，续传后会静默污染成品。
/// 因此每个完整块落盘后记录其 SHA-256，续传时逐块重算，只承认连续验证通过
/// 的块边界；任何缺失/不匹配都退回到更早边界或从 0 重收。
enum ReceiveResumeVerification {
    static let sidecarVersion = 1

    struct Header: Codable {
        var version: Int
        var chunkSize: Int
        var fileSize: Int64
        var fileName: String
        var sha256: String
    }

    static func sidecarURL(partURL: URL) -> URL {
        partURL.deletingPathExtension().appendingPathExtension("part.blocks.jsonl")
    }

    /// 全部通过则返回可安全续传的偏移；不可靠时返回 nil，调用方必须从 0 重收。
    static func verify(partURL: URL, sidecarURL: URL, meta: FileMeta) -> ReceiveResumePlan? {
        guard meta.chunkSize >= 1, meta.chunkSize <= 16 * 1_024 * 1_024, meta.fileSize >= 0 else {
            return nil
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: partURL.path),
              let partNumber = attributes[.size] as? NSNumber else { return nil }
        let partSize = partNumber.int64Value
        guard partSize >= 0, partSize <= meta.fileSize else { return nil }
        guard let sidecarData = try? Data(contentsOf: sidecarURL), !sidecarData.isEmpty else { return nil }
        let lines = sidecarData.split(separator: 0x0A, omittingEmptySubsequences: false)
        guard let headerLine = lines.first,
              let header = try? JSONDecoder().decode(Header.self, from: Data(headerLine)),
              header.version == sidecarVersion,
              header.chunkSize == meta.chunkSize,
              header.fileSize == meta.fileSize,
              header.fileName == meta.fileName,
              header.sha256 == meta.sha256 else { return nil }

        let fullBlocksAvailable = Int(min(partSize, meta.fileSize) / Int64(meta.chunkSize))
        guard fullBlocksAvailable > 0 else {
            return ReceiveResumePlan(verifiedOffset: 0, verifiedBlockCount: 0)
        }
        guard let handle = try? FileHandle(forReadingFrom: partURL) else { return nil }
        defer { try? handle.close() }

        var verifiedBlocks = 0
        for index in 0..<fullBlocksAvailable {
            guard index + 1 < lines.count else { break }
            let line = lines[index + 1]
            let fields = line.split(separator: 0x20, maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2,
                  String(decoding: fields[0], as: UTF8.self) == String(index),
                  fields[1].count == 64,
                  isValidHMTransSHA256(String(decoding: fields[1], as: UTF8.self)) else { break }
            do {
                try handle.seek(toOffset: UInt64(index) * UInt64(meta.chunkSize))
                guard let block = try handle.read(upToCount: meta.chunkSize),
                      block.count == meta.chunkSize else { break }
                let digest = SHA256.hash(data: block).map { String(format: "%02x", $0) }.joined()
                guard hmTransSecureHexEquals(digest, String(decoding: fields[1], as: UTF8.self)) else { break }
                verifiedBlocks = index + 1
            } catch {
                break
            }
        }
        return ReceiveResumePlan(
            verifiedOffset: Int64(verifiedBlocks) * Int64(meta.chunkSize),
            verifiedBlockCount: verifiedBlocks
        )
    }

    /// 把 .part 和 sidecar 都截断到已连续验证的边界；调用前必须已通过 verify。
    static func truncate(partURL: URL, sidecarURL: URL, meta: FileMeta, plan: ReceiveResumePlan) throws {
        let offset = UInt64(plan.verifiedOffset)
        let partHandle = try FileHandle(forWritingTo: partURL)
        try partHandle.truncate(atOffset: offset)
        try? partHandle.synchronize()
        try? partHandle.close()

        guard let sidecarData = try? Data(contentsOf: sidecarURL) else { return }
        let lines = sidecarData.split(separator: 0x0A, omittingEmptySubsequences: false)
        guard let headerLine = lines.first else { return }
        var rebuilt = Data(headerLine)
        rebuilt.append(0x0A)
        for index in 0..<plan.verifiedBlockCount where index + 1 < lines.count {
            rebuilt.append(lines[index + 1])
            rebuilt.append(0x0A)
        }
        try rebuilt.write(to: sidecarURL, options: .atomic)
        setOwnerOnlyPermissions(for: sidecarURL)
    }

    static func makeRecorder(
        sidecarURL: URL,
        meta: FileMeta,
        startingOffset: Int64
    ) throws -> ReceiveBlockHashRecorder {
        try ReceiveBlockHashRecorder(sidecarURL: sidecarURL, meta: meta, startingOffset: startingOffset)
    }

    static func reset(partURL: URL, sidecarURL: URL) {
        try? FileManager.default.removeItem(at: partURL)
        try? FileManager.default.removeItem(at: sidecarURL)
    }
}

/// 顺序接收时按固定块大小聚合数据并追加块哈希。最后不足一块的尾部不记录：
/// 它永远通过完整文件 SHA-256 校验，不作为续传边界。
final class ReceiveBlockHashRecorder {
    private let chunkSize: Int
    private let handle: FileHandle
    private var buffer = Data()
    private var nextBlockIndex: Int

    init(sidecarURL: URL, meta: FileMeta, startingOffset: Int64) throws {
        guard meta.chunkSize >= 1, startingOffset >= 0,
              startingOffset % Int64(meta.chunkSize) == 0 else {
            throw HMTransError.usage("续传偏移未对齐到块边界")
        }
        chunkSize = meta.chunkSize
        nextBlockIndex = Int(startingOffset / Int64(meta.chunkSize))
        buffer.reserveCapacity(meta.chunkSize)
        if startingOffset == 0 {
            let header = ReceiveResumeVerification.Header(
                version: ReceiveResumeVerification.sidecarVersion,
                chunkSize: meta.chunkSize,
                fileSize: meta.fileSize,
                fileName: meta.fileName,
                sha256: meta.sha256
            )
            let data = try JSONEncoder().encode(header)
            try (data + Data([0x0A])).write(to: sidecarURL, options: .atomic)
            setOwnerOnlyPermissions(for: sidecarURL)
        }
        guard FileManager.default.fileExists(atPath: sidecarURL.path) else {
            throw HMTransError.system("续传块记录缺失")
        }
        handle = try FileHandle(forWritingTo: sidecarURL)
        try handle.seekToEnd()
    }

    func append(_ data: Data) {
        buffer.append(data)
        while buffer.count >= chunkSize {
            let block = buffer.prefix(chunkSize)
            buffer.removeFirst(chunkSize)
            let digest = SHA256.hash(data: block).map { String(format: "%02x", $0) }.joined()
            let line = Data("\(nextBlockIndex) \(digest)\n".utf8)
            try? handle.write(contentsOf: line)
            nextBlockIndex += 1
        }
    }

    func finish() {
        try? handle.synchronize()
        try? handle.close()
    }
}

func setOwnerOnlyPermissions(for url: URL, isDirectory: Bool = false) {
    let mode: mode_t = isDirectory ? 0o700 : 0o600
    _ = chmod(url.path, mode)
}
