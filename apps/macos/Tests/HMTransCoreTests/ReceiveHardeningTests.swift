import Foundation
import Testing
@testable import HMTransCore

private final class HardeningReceivedBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ReceivedFile?

    func record(_ file: ReceivedFile?) {
        guard let file else { return }
        lock.lock(); value = file; lock.unlock()
    }

    func load() -> ReceivedFile? {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

private func hardeningTempRoot(_ name: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("HMTransHardening-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func hardeningMeta(
    data: Data,
    chunkSize: Int = 1024,
    fileName: String = "resume.bin"
) -> FileMeta {
    FileMeta(
        transferId: "resume-" + UUID().uuidString,
        fileName: fileName,
        fileSize: Int64(data.count),
        sha256: sha256Hex(for: data),
        chunkSize: chunkSize,
        totalChunks: data.isEmpty ? 0 : (data.count + chunkSize - 1) / chunkSize
    )
}

/// 断点续传不能只信 .part 的大小：已落盘前缀必须按块逐项复验，
/// 内容被篡改时只能承认到最后一个连续正确块，绝不发布污染结果。
@Test("续传 sidecar 逐块复验前缀并在块内容被篡改时截断到安全边界")
func resumeSidecarDetectsTamperedPrefix() throws {
    let root = try hardeningTempRoot("sidecar")
    defer { try? FileManager.default.removeItem(at: root) }

    let partURL = root.appendingPathComponent("payload.part")
    let sidecarURL = ReceiveResumeVerification.sidecarURL(partURL: partURL)
    let chunkSize = 1024
    let data = Data((0..<(chunkSize * 4)).map { UInt8(($0 * 37 + 11) % 251) })
    try data.write(to: partURL)
    let meta = hardeningMeta(data: data, chunkSize: chunkSize)

    let recorder = try ReceiveResumeVerification.makeRecorder(
        sidecarURL: sidecarURL, meta: meta, startingOffset: 0
    )
    recorder.append(data)
    recorder.finish()

    let intact = try #require(ReceiveResumeVerification.verify(
        partURL: partURL, sidecarURL: sidecarURL, meta: meta
    ))
    #expect(intact.verifiedOffset == Int64(data.count))
    #expect(intact.verifiedBlockCount == 4)

    var tampered = try Data(contentsOf: partURL)
    tampered[chunkSize * 2 + 7] ^= 0xFF
    try tampered.write(to: partURL)
    let detected = try #require(ReceiveResumeVerification.verify(
        partURL: partURL, sidecarURL: sidecarURL, meta: meta
    ))
    #expect(detected.verifiedOffset == Int64(chunkSize * 2))
    #expect(detected.verifiedBlockCount == 2)

    try ReceiveResumeVerification.truncate(
        partURL: partURL, sidecarURL: sidecarURL, meta: meta, plan: detected
    )
    #expect(try Data(contentsOf: partURL).count == chunkSize * 2)

    // 真实接收链路中 .part 由 readPayload 写入、recorder 只记块哈希；
    // 这里同时补写 .part 以模拟续传后半段的数据落盘。
    let remainder = data.subdata(in: (chunkSize * 2)..<data.count)
    let partHandle = try FileHandle(forWritingTo: partURL)
    try partHandle.seekToEnd()
    try partHandle.write(contentsOf: remainder)
    try partHandle.close()
    let resumed = try ReceiveResumeVerification.makeRecorder(
        sidecarURL: sidecarURL, meta: meta, startingOffset: Int64(chunkSize * 2)
    )
    resumed.append(remainder)
    resumed.finish()
    let verified = try #require(ReceiveResumeVerification.verify(
        partURL: partURL, sidecarURL: sidecarURL, meta: meta
    ))
    #expect(verified.verifiedOffset == Int64(data.count))
    #expect(try Data(contentsOf: partURL) == data)
}

@Test("续传 sidecar 头信息与当前任务不一致时拒绝复用，未写满的尾块不作为续传边界")
func resumeSidecarRejectsMismatchedHeaderAndPartialTail() throws {
    let root = try hardeningTempRoot("sidecar-header")
    defer { try? FileManager.default.removeItem(at: root) }

    let partURL = root.appendingPathComponent("payload.part")
    let sidecarURL = ReceiveResumeVerification.sidecarURL(partURL: partURL)
    let chunkSize = 1024
    let data = Data((0..<(chunkSize * 3)).map { UInt8(($0 * 13 + 5) % 241) })
    try data.write(to: partURL)
    let meta = hardeningMeta(data: data, chunkSize: chunkSize, fileName: "alpha.bin")

    let recorder = try ReceiveResumeVerification.makeRecorder(
        sidecarURL: sidecarURL, meta: meta, startingOffset: 0
    )
    recorder.append(data)
    recorder.finish()

    let otherMeta = hardeningMeta(data: data, chunkSize: chunkSize, fileName: "beta.bin")
    #expect(ReceiveResumeVerification.verify(
        partURL: partURL, sidecarURL: sidecarURL, meta: otherMeta
    ) == nil)

    try Data(data.prefix(1500)).write(to: partURL)
    let partial = try #require(ReceiveResumeVerification.verify(
        partURL: partURL, sidecarURL: sidecarURL, meta: meta
    ))
    #expect(partial.verifiedBlockCount == 1)
    #expect(partial.verifiedOffset == Int64(chunkSize))
}

@Test("0 字节载荷的续传 sidecar 合法且复位会清理分片")
func resumeSidecarHandlesEmptyPayload() throws {
    let root = try hardeningTempRoot("sidecar-empty")
    defer { try? FileManager.default.removeItem(at: root) }

    let partURL = root.appendingPathComponent("empty.part")
    let sidecarURL = ReceiveResumeVerification.sidecarURL(partURL: partURL)
    let meta = hardeningMeta(data: Data(), chunkSize: 1024, fileName: "empty.txt")
    try Data().write(to: partURL)

    let recorder = try ReceiveResumeVerification.makeRecorder(
        sidecarURL: sidecarURL, meta: meta, startingOffset: 0
    )
    recorder.finish()
    let plan = try #require(ReceiveResumeVerification.verify(
        partURL: partURL, sidecarURL: sidecarURL, meta: meta
    ))
    #expect(plan.verifiedOffset == 0)
    #expect(plan.verifiedBlockCount == 0)

    ReceiveResumeVerification.reset(partURL: partURL, sidecarURL: sidecarURL)
    #expect(!FileManager.default.fileExists(atPath: partURL.path))
    #expect(!FileManager.default.fileExists(atPath: sidecarURL.path))
}

@Test("过期配对挑战在派生密钥前被明确拒绝")
func expiredPairingChallengeIsRejected() throws {
    let initiator = try PairingInitiatorState(
        requesterDeviceId: "synthetic-pad",
        requesterName: "Synthetic Pad",
        requesterPlatform: "HarmonyOS",
        requesterSystemVersion: "5.0",
        requesterIP: "127.0.0.1",
        requesterPort: 51_888,
        requesterFingerprint: "synthetic-fingerprint",
        targetDeviceId: "synthetic-mac",
        targetFingerprint: "synthetic-mac-fingerprint",
        code: "246810"
    )
    let nowMillis = Int64(Date().timeIntervalSince1970 * 1_000)
    let challenge = PairingChallenge(
        accepted: true,
        requestId: initiator.request.requestId,
        issuedAt: nowMillis - 300_000,
        expiresAt: nowMillis - 1_000
    )
    do {
        _ = try initiator.answer(challenge)
        Issue.record("过期挑战不应完成握手")
    } catch {
        #expect(String(describing: error).contains("过期"))
    }
}

@Test("超长 UTF-8 文件名按字符边界截断，不产生半个多字节字符")
func longUTF8FileNameIsTruncatedSafely() {
    let chinese = String(repeating: "汉", count: 100)
    let prefix = utf8SafePrefix(chinese, maxBytes: 255)
    #expect(prefix.utf8.count == 255)
    #expect(prefix == String(repeating: "汉", count: 85))
    #expect(!prefix.unicodeScalars.contains { $0.value == 0xFFFD })

    let mixed = "a" + chinese
    #expect(utf8SafePrefix(mixed, maxBytes: 4) == "a汉")
}

@Test("原子发布在同卷移动时保留完整内容且源文件被移除")
func atomicPublishMovesPayloadOnSameVolume() throws {
    let root = try hardeningTempRoot("publish")
    defer { try? FileManager.default.removeItem(at: root) }
    let sourceDirectory = root.appendingPathComponent("staging", isDirectory: true)
    let destinationDirectory = root.appendingPathComponent("output", isDirectory: true)
    try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

    let payload = Data(repeating: 0x6B, count: 65_537)
    let sourceURL = sourceDirectory.appendingPathComponent("payload.part")
    let destinationURL = destinationDirectory.appendingPathComponent("payload.bin")
    try payload.write(to: sourceURL)

    try atomicPublish(source: sourceURL, destination: destinationURL)

    #expect(!FileManager.default.fileExists(atPath: sourceURL.path))
    #expect(try Data(contentsOf: destinationURL) == payload)
}

@Test("单文件 0 字节载荷可完成接收并保留为空文件")
func emptyFileRoundTrip() async throws {
    let fileManager = FileManager.default
    let root = try hardeningTempRoot("empty-roundtrip")
    defer { try? fileManager.removeItem(at: root) }
    let inputDirectory = root.appendingPathComponent("input", isDirectory: true)
    let outputDirectory = root.appendingPathComponent("output", isDirectory: true)
    try fileManager.createDirectory(at: inputDirectory, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

    let sourceURL = inputDirectory.appendingPathComponent("empty.txt")
    try Data().write(to: sourceURL)
    let transferID = "empty-roundtrip-\(UUID().uuidString)"
    let port: UInt16 = 63_111

    let receiver = PersistentFileReceiver()
    let receivedBox = HardeningReceivedBox()
    try receiver.start(port: port, outputDirectory: outputDirectory.path, shouldAccept: { _ in .accept }) { result in
        if case .success(let file) = result { receivedBox.record(file) }
    }
    defer { receiver.stop() }
    try await Task.sleep(for: .milliseconds(500))

    try sendFile(fileURL: sourceURL, host: "127.0.0.1", port: port, transferId: transferID)
    for _ in 0..<100 where receivedBox.load() == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    let receivedURL = try #require(receivedBox.load()?.url)
    #expect(fileManager.fileExists(atPath: receivedURL.path))
    #expect(try Data(contentsOf: receivedURL).isEmpty)
}

@Test("目录树发送包含 0 字节文件（v1 清单路径）")
func directoryTreeSendsEmptyFile() async throws {
    let fileManager = FileManager.default
    let root = try hardeningTempRoot("tree-empty")
    defer { try? fileManager.removeItem(at: root) }
    let sourceRoot = root.appendingPathComponent("input", isDirectory: true)
        .appendingPathComponent("图库0", isDirectory: true)
    let outputDirectory = root.appendingPathComponent("output", isDirectory: true)
    try fileManager.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

    let emptyData = Data()
    let normalData = Data(repeating: 0x2A, count: 4096)
    try emptyData.write(to: sourceRoot.appendingPathComponent("empty.txt"))
    try normalData.write(to: sourceRoot.appendingPathComponent("normal.bin"))

    let transferID = "tree-empty-\(UUID().uuidString)"
    let source = try buildTreeSource(root: sourceRoot, transferId: transferID)
    #expect(source.entries.contains { $0.entry.path == "empty.txt" && $0.entry.size == 0 })

    let port: UInt16 = 63_222
    let receiver = PersistentFileReceiver()
    let receivedBox = HardeningReceivedBox()
    try receiver.start(port: port, outputDirectory: outputDirectory.path, shouldAccept: { _ in .accept }) { result in
        if case .success(let file) = result { receivedBox.record(file) }
    }
    defer { receiver.stop() }
    try await Task.sleep(for: .milliseconds(500))

    try sendDirectoryTree(source: source, host: "127.0.0.1", port: port, transferId: transferID)
    for _ in 0..<100 where receivedBox.load() == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    let receivedURL = try #require(receivedBox.load()?.url)
    #expect(try Data(contentsOf: receivedURL.appendingPathComponent("empty.txt")).isEmpty)
    #expect(try Data(contentsOf: receivedURL.appendingPathComponent("normal.bin")) == normalData)
}

/// 旧实现只看 .part 大小就直接续传；前缀被写坏时最终整文件 SHA-256 必然失败。
/// 新实现必须检测到不可信前缀并从 0 重收，最终发布正确内容。
@Test("单文件续传发现已落盘前缀被篡改时重收而不是发布污染结果")
func singleFileResumeRecoversFromTamperedPrefix() async throws {
    let fileManager = FileManager.default
    let root = try hardeningTempRoot("tampered-resume")
    defer { try? fileManager.removeItem(at: root) }
    let inputDirectory = root.appendingPathComponent("input", isDirectory: true)
    let outputDirectory = root.appendingPathComponent("output", isDirectory: true)
    try fileManager.createDirectory(at: inputDirectory, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

    let sourceURL = inputDirectory.appendingPathComponent("tampered.bin")
    let sourceData = Data((0..<(4 * 1_048_576)).map { UInt8(($0 * 7 + 3) % 251) })
    try sourceData.write(to: sourceURL)
    let transferID = "tampered-resume-\(UUID().uuidString)"
    let port: UInt16 = 63_333

    let receiver = PersistentFileReceiver()
    let receivedBox = HardeningReceivedBox()
    try receiver.start(port: port, outputDirectory: outputDirectory.path, shouldAccept: { _ in .accept }) { result in
        if case .success(let file) = result { receivedBox.record(file) }
    }
    defer { receiver.stop() }
    try await Task.sleep(for: .milliseconds(500))

    let control = TransferControl()
    let firstSender = Task.detached { () -> Result<Void, Error> in
        Result {
            try sendFile(
                fileURL: sourceURL,
                host: "127.0.0.1",
                port: port,
                transferId: transferID,
                control: control,
                onProgress: { current, _ in
                    if current >= 2 * 1_048_576 {
                        control.cancel()
                    }
                }
            )
        }
    }
    let firstResult = await firstSender.value
    if case .success = firstResult {
        Issue.record("首次发送应被取消")
    }
    try await Task.sleep(for: .milliseconds(300))

    let stagingRoot = (try fileManager.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    ))
        .appendingPathComponent("HMTrans", isDirectory: true)
        .appendingPathComponent("Staging", isDirectory: true)
    let safeTransferID = transferID.replacingOccurrences(
        of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression
    )
    let partURL = stagingRoot.appendingPathComponent("\(safeTransferID).part")
    for _ in 0..<100 where !fileManager.fileExists(atPath: partURL.path) {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(fileManager.fileExists(atPath: partURL.path))
    var tampered = try Data(contentsOf: partURL)
    #expect(!tampered.isEmpty)
    tampered[0] ^= 0xFF
    try tampered.write(to: partURL)

    try sendFile(fileURL: sourceURL, host: "127.0.0.1", port: port, transferId: transferID)
    for _ in 0..<200 where receivedBox.load() == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    let receivedURL = try #require(receivedBox.load()?.url)
    #expect(try Data(contentsOf: receivedURL) == sourceData)
}

@Test("接收方显式拒绝配对时，发送端收到明确原因而不是静默超时")
func pairingRejectionReasonReachesInitiator() async throws {
    let root = try hardeningTempRoot("pairing-reject")
    defer { try? FileManager.default.removeItem(at: root) }

    let port: UInt16 = 63_444
    let receiver = PersistentFileReceiver()
    try receiver.start(
        port: port,
        outputDirectory: root.path,
        onPairingRequest: { _ in .reject(reason: "user_rejected") },
        shouldAccept: { _ in .reject(reason: "user_rejected") },
        onConnectionResult: { _ in }
    )
    defer { receiver.stop() }
    try await Task.sleep(for: .milliseconds(300))

    do {
        _ = try requestPairing(
            host: "127.0.0.1",
            port: port,
            requesterDeviceId: "synthetic-pad",
            requesterName: "Synthetic Pad",
            requesterPlatform: "HarmonyOS",
            requesterSystemVersion: "5.0",
            requesterIP: "127.0.0.1",
            requesterPort: 51_888,
            code: "246810",
            requesterFingerprint: String(repeating: "a", count: 32),
            targetDeviceId: "synthetic-mac",
            targetFingerprint: String(repeating: "b", count: 32)
        )
        Issue.record("被拒绝的配对不应成功")
    } catch {
        #expect(String(describing: error).contains("user_rejected"))
    }
}

@Test("配对密钥与暂存文件使用仅当前用户可读写的权限")
func privatePermissionsAreOwnerOnly() throws {
    let root = try hardeningTempRoot("permissions")
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("secret.bin")
    let directory = root.appendingPathComponent("private", isDirectory: true)
    try Data("secret".utf8).write(to: file)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    setOwnerOnlyPermissions(for: file)
    setOwnerOnlyPermissions(for: directory, isDirectory: true)

    let fileMode = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
    let directoryMode = (try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue
    #expect(fileMode == 0o600)
    #expect(directoryMode == 0o700)
}

private extension Result {
    var isFailureHardening: Bool {
        if case .failure = self { return true }
        return false
    }
}
