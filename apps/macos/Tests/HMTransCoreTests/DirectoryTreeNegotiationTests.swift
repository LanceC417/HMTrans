import Foundation
import Testing
@testable import HMTransCore

private final class ReceivedTreeBox: @unchecked Sendable {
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

    func reset() {
        lock.lock(); value = nil; lock.unlock()
    }
}

/// 回归：发送端发完 file_meta 后先等 receive_decision 才发清单。
/// 接收端接受后必须先回执再读清单字节，否则双方互相等待直至发送端超时。
@Test("目录树接收在接受后先回 receive_decision 再读清单")
func directoryTreeTransferCompletesOverLoopback() async throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory
        .appendingPathComponent("HMTransTreeNegotiation-\(UUID().uuidString)", isDirectory: true)
    let sourceDirectory = root.appendingPathComponent("input", isDirectory: true)
        .appendingPathComponent("图库", isDirectory: true)
    let outputDirectory = root.appendingPathComponent("output", isDirectory: true)
    try fileManager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: root) }

    let nestedDirectory = sourceDirectory.appendingPathComponent("nested", isDirectory: true)
    try fileManager.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
    let alphaData = Data("alpha".utf8)
    let betaData = Data(repeating: 0x3C, count: 4096)
    try alphaData.write(to: sourceDirectory.appendingPathComponent("alpha.txt"))
    try betaData.write(to: nestedDirectory.appendingPathComponent("beta.bin"))
    try fileManager.createDirectory(
        at: sourceDirectory.appendingPathComponent("empty", isDirectory: true),
        withIntermediateDirectories: true
    )

    let source = try buildTreeSource(root: sourceDirectory, transferId: "tree-negotiation-test")
    #expect(source.fileCount == 2)
    #expect(source.totalSize == Int64(alphaData.count + betaData.count))

    let receiver = PersistentFileReceiver()
    let receivedBox = ReceivedTreeBox()
    // 与断点续传测试（58000...60000）错开端口段，避免并行执行抢占。
    let port = UInt16.random(in: 60_100...62_000)
    try receiver.start(port: port, outputDirectory: outputDirectory.path, shouldAccept: { _ in .accept }) { result in
        if case .success(let file) = result { receivedBox.record(file) }
    }
    defer { receiver.stop() }
    try await Task.sleep(for: .milliseconds(500))

    try sendDirectoryTree(
        source: source,
        host: "127.0.0.1",
        port: port,
        transferId: "tree-negotiation-test"
    )

    for _ in 0..<100 where receivedBox.load() == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    let receivedURL = try #require(receivedBox.load()?.url)

    #expect(receivedURL.lastPathComponent == "图库")
    #expect(try Data(contentsOf: receivedURL.appendingPathComponent("alpha.txt")) == alphaData)
    #expect(try Data(contentsOf: receivedURL.appendingPathComponent("nested/beta.bin")) == betaData)
    var isDirectory: ObjCBool = false
    #expect(fileManager.fileExists(
        atPath: receivedURL.appendingPathComponent("empty").path,
        isDirectory: &isDirectory
    ))
    #expect(isDirectory.boolValue)
}

/// tree-v2：清单不含逐文件哈希，哈希以「字节 + HMAC 尾帧」的方式随流发送。
/// 端到端验证结构清单、逐条目流式计算校验、空文件、空目录与嵌套目录。
@Test("tree-v2 回环可接收普通及纯空目录", arguments: [false, true])
func streamingTreeTransferCompletesOverLoopback(emptyRoot: Bool) async throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory
        .appendingPathComponent("HMTransStreamTree-\(UUID().uuidString)", isDirectory: true)
    let sourceDirectory = root.appendingPathComponent("input", isDirectory: true)
        .appendingPathComponent("图库", isDirectory: true)
    let outputDirectory = root.appendingPathComponent("output", isDirectory: true)
    try fileManager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: root) }

    let alphaData = Data("alpha".utf8)
    let betaData = Data(repeating: 0x3C, count: 700_001)
    if !emptyRoot {
        let nestedDirectory = sourceDirectory.appendingPathComponent("nested", isDirectory: true)
        try fileManager.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: sourceDirectory.appendingPathComponent("empty", isDirectory: true),
            withIntermediateDirectories: true
        )
        try alphaData.write(to: sourceDirectory.appendingPathComponent("alpha.txt"))
        try betaData.write(to: nestedDirectory.appendingPathComponent("beta.bin"))
        try Data().write(to: nestedDirectory.appendingPathComponent("empty.txt"))
    }

    let transferID = UUID().uuidString
    let source = try buildStreamingTreeSource(root: sourceDirectory, transferId: transferID)
    #expect(source.treeVersion == 2)
    #expect(source.fileCount == (emptyRoot ? 0 : 3))
    #expect(source.entries.allSatisfy { $0.entry.isDirectory || $0.entry.sha256 == nil })
    #expect(source.totalSize == (emptyRoot ? 0 : Int64(alphaData.count + betaData.count)))

    let sharedSecret = String(repeating: "ab", count: 32)
    let receiver = PersistentFileReceiver()
    receiver.setTreeEntrySecretProvider { _ in sharedSecret }
    let receivedBox = ReceivedTreeBox()
    let port = UInt16.random(in: 62_100...63_500)
    try receiver.start(port: port, outputDirectory: outputDirectory.path, shouldAccept: { _ in .accept }) { result in
        if case .success(let file) = result { receivedBox.record(file) }
    }
    defer { receiver.stop() }
    try await Task.sleep(for: .milliseconds(500))

    try sendStreamingDirectoryTree(
        source: source,
        host: "127.0.0.1",
        port: port,
        transferId: transferID,
        senderDeviceId: "pad-stream-test",
        sharedSecret: sharedSecret
    )

    for _ in 0..<200 where receivedBox.load() == nil {
        try await Task.sleep(for: .milliseconds(50))
    }
    let receivedURL = try #require(receivedBox.load()?.url)

    #expect(receivedURL.lastPathComponent == "图库")
    if emptyRoot {
        #expect(try fileManager.contentsOfDirectory(atPath: receivedURL.path).isEmpty)
        return
    }
    #expect(try Data(contentsOf: receivedURL.appendingPathComponent("alpha.txt")) == alphaData)
    #expect(try Data(contentsOf: receivedURL.appendingPathComponent("nested/beta.bin")) == betaData)
    #expect(try Data(contentsOf: receivedURL.appendingPathComponent("nested/empty.txt")).isEmpty)
    var isDirectory: ObjCBool = false
    #expect(fileManager.fileExists(
        atPath: receivedURL.appendingPathComponent("empty").path,
        isDirectory: &isDirectory
    ))
    #expect(isDirectory.boolValue)
}

/// tree-dedup-v1：同一文件夹第二次发送时，内容未变化的文件应跳过传输，
/// 同名但内容被改过的文件必须重传，新增文件正常发送。
@Test("tree-dedup-v1 重复发送时跳过未变化内容并重传改动文件")
func dedupeSkipsUnchangedEntries() async throws {
    let fileManager = FileManager.default
    let root = fileManager.temporaryDirectory
        .appendingPathComponent("HMTransDedup-\(UUID().uuidString)", isDirectory: true)
    let sourceDirectory = root.appendingPathComponent("input", isDirectory: true)
        .appendingPathComponent("图库", isDirectory: true)
    let outputDirectory = root.appendingPathComponent("output", isDirectory: true)
    try fileManager.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
    try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    defer { try? fileManager.removeItem(at: root) }

    let unchanged = Data(repeating: 0x41, count: 8_192)
    let mutableSameSize = Data(repeating: 0x11, count: 4_096)
    try unchanged.write(to: sourceDirectory.appendingPathComponent("keep.bin"))
    try mutableSameSize.write(to: sourceDirectory.appendingPathComponent("changed.bin"))

    let catalog = TreeContentCatalog(fileURL: root.appendingPathComponent("catalog.json"))
    let receiver = PersistentFileReceiver()
    receiver.setTreeCatalog(catalog)
    let box = ReceivedTreeBox()
    let port = UInt16.random(in: 63_600...65_000)
    try receiver.start(port: port, outputDirectory: outputDirectory.path, shouldAccept: { _ in .accept }) { result in
        if case .success(let file) = result { box.record(file) }
    }
    defer { receiver.stop() }
    try await Task.sleep(for: .milliseconds(400))

    let firstSource = try buildStreamingTreeSource(
        root: sourceDirectory,
        transferId: "dedup-first"
    )
    try sendStreamingDirectoryTree(
        source: firstSource,
        host: "127.0.0.1",
        port: port,
        transferId: "dedup-first",
        senderDeviceId: "pad-dedup-test",
        dedupe: true
    )
    for _ in 0..<200 where box.load() == nil { try await Task.sleep(for: .milliseconds(50)) }
    let firstURL = try #require(box.load()?.url)

    // 改内容但保持大小不变：只有哈希能发现差异；再加一个新文件。
    try Data(repeating: 0x22, count: 4_096).write(to: sourceDirectory.appendingPathComponent("changed.bin"))
    try Data("brand new".utf8).write(to: sourceDirectory.appendingPathComponent("added.txt"))
    box.reset()

    let secondSource = try buildStreamingTreeSource(
        root: sourceDirectory,
        transferId: "dedup-second"
    )
    let startedAt = Date()
    try sendStreamingDirectoryTree(
        source: secondSource,
        host: "127.0.0.1",
        port: port,
        transferId: "dedup-second",
        senderDeviceId: "pad-dedup-test",
        dedupe: true
    )
    for _ in 0..<200 where box.load() == nil { try await Task.sleep(for: .milliseconds(50)) }
    let secondURL = try #require(box.load()?.url)
    let elapsed = Date().timeIntervalSince(startedAt)

    #expect(secondURL.lastPathComponent == "图库-1")
    #expect(try Data(contentsOf: secondURL.appendingPathComponent("keep.bin")) == unchanged)
    #expect(try Data(contentsOf: secondURL.appendingPathComponent("changed.bin")) == Data(repeating: 0x22, count: 4_096))
    #expect(try Data(contentsOf: secondURL.appendingPathComponent("added.txt")) == Data("brand new".utf8))
    #expect(try Data(contentsOf: firstURL.appendingPathComponent("changed.bin")) == mutableSameSize)
    // 去重路径不应比全量复制慢；这里只做宽松上界，避免 CI 抖动。
    #expect(elapsed < 5.0)
}
