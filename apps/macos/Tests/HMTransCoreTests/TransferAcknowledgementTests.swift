import Foundation
import Network
import Testing
@testable import HMTransCore

private struct MessageEnvelope: Decodable {
    let type: String
}

private final class ReceivedTransferBox: @unchecked Sendable {
    private let lock = NSLock()
    private var file: ReceivedFile?

    func record(_ file: ReceivedFile?) {
        lock.lock(); self.file = file; lock.unlock()
    }

    func load() -> ReceivedFile? {
        lock.lock(); defer { lock.unlock() }
        return file
    }
}

private final class ReadyContinuationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func resume(_ continuation: CheckedContinuation<Void, Error>, error: Error? = nil) {
        lock.lock()
        guard !resumed else { lock.unlock(); return }
        resumed = true
        lock.unlock()
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }
}

private final class AcceptedConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<NWConnection, Error>?
    private var connection: NWConnection?

    func wait() async throws -> NWConnection {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NWConnection, Error>) in
            lock.lock()
            if let connection {
                self.connection = nil
                lock.unlock()
                continuation.resume(returning: connection)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    func accept(_ connection: NWConnection) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        self.connection = continuation == nil ? connection : nil
        lock.unlock()
        continuation?.resume(returning: connection)
    }
}

private final class ListenerReadyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ready = false

    var isReady: Bool {
        lock.lock(); defer { lock.unlock() }
        return ready
    }

    func markReady() {
        lock.lock(); ready = true; lock.unlock()
    }
}

private final class TestLineReader {
    private var buffer = Data()

    func readBytes(_ count: Int, from connection: NWConnection) async throws -> Data {
        while buffer.count < count {
            let chunk = try await receiveChunk(from: connection)
            guard !chunk.isEmpty else { throw HMTransError.protocolError("读取到空数据") }
            buffer.append(chunk)
        }
        let result = Data(buffer.prefix(count))
        buffer.removeSubrange(..<buffer.index(buffer.startIndex, offsetBy: count))
        return result
    }

    func readLine(from connection: NWConnection) async throws -> String {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                return String(decoding: line, as: UTF8.self)
            }
            guard buffer.count <= 64 * 1_024 else { throw HMTransError.protocolError("控制消息超过 64 KiB") }
            let chunk = try await receiveChunk(from: connection)
            guard !chunk.isEmpty else { throw HMTransError.protocolError("读取到空数据") }
            buffer.append(chunk)
        }
    }

    private func receiveChunk(from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { data, _, isComplete, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else if isComplete { continuation.resume(throwing: HMTransError.protocolError("连接已关闭")) }
                else { continuation.resume(throwing: HMTransError.protocolError("读取到空数据")) }
            }
        }
    }
}

private func connectToReceiver(port: UInt16) async throws -> NWConnection {
    guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
        throw HMTransError.usage("无效端口：\(port)")
    }
    let connection = NWConnection(
        host: NWEndpoint.Host("127.0.0.1"),
        port: endpointPort,
        using: .tcp
    )
    let ready = ReadyContinuationBox()
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        connection.stateUpdateHandler = { (state: NWConnection.State) in
            switch state {
            case .ready: ready.resume(continuation)
            case .failed(let error): ready.resume(continuation, error: error)
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "HMTransTests.AckSender"))
    }
    return connection
}

private func sendLine<T: Encodable>(_ value: T, connection: NWConnection) async throws {
    var data = try JSONEncoder().encode(value)
    data.append(0x0A)
    try await sendData(data, connection: connection)
}

private func sendData(_ data: Data, connection: NWConnection) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        connection.send(content: data, completion: .contentProcessed { error in
            if let error { continuation.resume(throwing: error) }
            else { continuation.resume() }
        })
    }
}

@Test("最终回执丢失时接收端重发，直到发送端确认")
func receiverRetriesFinalResultUntilAcknowledged() async throws {
    try await exerciseFinalResult(dropFirstResult: true, acknowledge: true)
}

@Test("旧发送端读取最终回执后关闭连接仍算接收成功")
func legacySenderCanCloseAfterFinalResult() async throws {
    let started = ContinuousClock.now
    try await exerciseFinalResult(dropFirstResult: false, acknowledge: false)
    #expect(started.duration(to: .now) < .seconds(2))
}

private func exerciseFinalResult(dropFirstResult: Bool, acknowledge: Bool) async throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("HMTransAckTest-\(UUID().uuidString)", isDirectory: true)
    let output = root.appendingPathComponent("output", isDirectory: true)
    try manager.createDirectory(at: output, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: root) }

    let payload = Data("final-result-acknowledgement".utf8)
    let source = root.appendingPathComponent("payload.bin")
    try payload.write(to: source)
    let transferID = "ack-test-\(UUID().uuidString)"
    let port = UInt16.random(in: 61_000...63_000)
    let receiver = PersistentFileReceiver()
    let received = ReceivedTransferBox()
    try receiver.start(port: port, outputDirectory: output.path, shouldAccept: { _ in .accept }) { result in
        if case .success(let file) = result { received.record(file) }
    }
    defer { receiver.stop() }
    try await Task.sleep(for: .milliseconds(250))

    let sender = Task.detached { () -> Result<Void, Error> in
        do {
            let connection = try await connectToReceiver(port: port)
            defer { connection.cancel() }
            let reader = TestLineReader()
            let meta = FileMeta(
                transferId: transferID,
                fileName: source.lastPathComponent,
                fileSize: Int64(payload.count),
                sha256: try sha256Hex(for: source),
                totalChunks: 1
            )
            try await sendLine(meta, connection: connection)
            let decisionLine = try await reader.readLine(from: connection)
            let decision = try JSONDecoder().decode(ReceiveDecision.self, from: Data(decisionLine.utf8))
            guard decision.accepted else { throw HMTransError.rejected("测试接收被拒绝") }
            try await sendData(payload, connection: connection)

            var resultLine = try await reader.readLine(from: connection)
            if dropFirstResult {
                let firstResult = try JSONDecoder().decode(TransferResult.self, from: Data(resultLine.utf8))
                guard firstResult.type == "transfer_success", firstResult.transferId == transferID else {
                    throw HMTransError.protocolError("未收到匹配的首个回执")
                }
                resultLine = try await reader.readLine(from: connection)
            }
            let result = try JSONDecoder().decode(TransferResult.self, from: Data(resultLine.utf8))
            guard result.type == "transfer_success", result.transferId == transferID else {
                throw HMTransError.protocolError("未收到匹配的重发回执")
            }
            if acknowledge {
                let acknowledgement = Data("{\"type\":\"transfer_ack\",\"transferId\":\"\(transferID)\"}\n".utf8)
                try await sendData(acknowledgement, connection: connection)
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }
    try await sender.value.get()

    for _ in 0..<100 where received.load() == nil {
        try await Task.sleep(for: .milliseconds(20))
    }
    let receivedURL = try #require(received.load()?.url)
    #expect(try Data(contentsOf: receivedURL) == payload)
}

@Test("发送端确认最终回执后结束连接")
func senderAcknowledgesFinalResult() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("HMTransAckSenderTest-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let payload = Data("sender-acknowledgement".utf8)
    let source = root.appendingPathComponent("payload.bin")
    try payload.write(to: source)
    let transferID = "sender-ack-\(UUID().uuidString)"
    let listener = try NWListener(using: .tcp, on: .any)
    let accepted = AcceptedConnectionBox()
    let listenerReady = ListenerReadyBox()
    let serverQueue = DispatchQueue(label: "HMTransTests.AckServer")
    listener.newConnectionHandler = { connection in
        connection.start(queue: serverQueue)
        accepted.accept(connection)
    }
    listener.stateUpdateHandler = { (state: NWListener.State) in
        if case .ready = state { listenerReady.markReady() }
    }
    listener.start(queue: serverQueue)
    let server = Task.detached { () -> Result<Void, Error> in
        do {
            let connection = try await accepted.wait()
            defer { connection.cancel() }
            let reader = TestLineReader()
            let metaLine = try await reader.readLine(from: connection)
            let meta = try JSONDecoder().decode(FileMeta.self, from: Data(metaLine.utf8))
            try await sendLine(ReceiveDecision(accepted: true, reason: nil), connection: connection)
            _ = try await reader.readBytes(Int(meta.fileSize), from: connection)
            try await sendLine(TransferResult(type: "transfer_success", transferId: meta.transferId, sha256: meta.sha256, reason: nil), connection: connection)
            let ackLine = try await reader.readLine(from: connection)
            let envelope = try JSONDecoder().decode(MessageEnvelope.self, from: Data(ackLine.utf8))
            guard envelope.type == "transfer_ack", ackLine.contains(meta.transferId) else {
                throw HMTransError.protocolError("发送端未确认最终回执")
            }
            return .success(())
        } catch {
            return .failure(error)
        }
    }
    defer {
        listener.cancel()
        server.cancel()
    }
    for _ in 0..<100 where !listenerReady.isReady {
        try await Task.sleep(for: .milliseconds(10))
    }
    let port = try #require(listener.port?.rawValue)

    try sendFile(fileURL: source, host: "127.0.0.1", port: port, transferId: transferID)
    try await server.value.get()
}
