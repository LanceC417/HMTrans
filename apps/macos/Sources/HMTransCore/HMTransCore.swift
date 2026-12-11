import CryptoKit
import Foundation
import Network
import OSLog

public let defaultPort: UInt16 = 51888
public let defaultChunkSize = 1_048_576
public let discoveryPort: UInt16 = 51889
public let hmTransProtocolVersion = "0.2.0"
/// 发送端等待接收方「是否接收」决定的时限。接收方可能弹出系统确认框（最长 600 秒），
/// 控制消息默认 30 秒会让发送端先超时；这里与接收方弹窗时限对齐并留出网络余量。
public let hmTransReceiveDecisionTimeout: TimeInterval = 620

private let coreLog = Logger(subsystem: "com.linksc.hmtrans", category: "transfer")

public func defaultReceiveDirectory() -> String {
    NSString(string: "~/Downloads/HMTrans").expandingTildeInPath
}

public func requestPairing(
    host: String,
    port: UInt16 = defaultPort,
    requesterDeviceId: String,
    requesterName: String,
    requesterPlatform: String,
    requesterSystemVersion: String,
    requesterIP: String,
    requesterPort: UInt16,
    code: String,
    requesterFingerprint: String,
    targetDeviceId: String,
    targetFingerprint: String,
    networkTimeout: TimeInterval = 30
) throws -> PairingOutcome {
    let initiator = try PairingInitiatorState(
        requesterDeviceId: requesterDeviceId,
        requesterName: requesterName,
        requesterPlatform: requesterPlatform,
        requesterSystemVersion: requesterSystemVersion,
        requesterIP: requesterIP,
        requesterPort: requesterPort,
        requesterFingerprint: requesterFingerprint,
        targetDeviceId: targetDeviceId,
        targetFingerprint: targetFingerprint,
        code: code
    )
    let connection = try BlockingNetworkConnection.connect(
        host: host,
        port: port,
        operationTimeout: networkTimeout
    )
    defer { connection.cancel() }
    try sendJSONLine(initiator.request, connection: connection)
    // 接收方现在必须由用户显式确认后才发挑战；用户思考时间可能接近配对码窗口（180 秒），
    // 不能沿用控制消息默认的 30 秒等待，否则发送端会在用户点「允许配对」前先超时。
    let challenge: PairingChallenge = try readJSONLine(connection: connection, totalTimeout: 190)
    let (confirmation, sharedSecret) = try initiator.answer(challenge)
    try sendJSONLine(confirmation, connection: connection)
    let response: PairingResponse = try readJSONLine(connection: connection)
    guard response.accepted, response.securityVersion == hmTransSecurityVersion else {
        return PairingOutcome(response: response, sharedSecret: nil)
    }
    return PairingOutcome(response: response, sharedSecret: sharedSecret)
}

/// 通知在线对端撤销配对。调用方应无论通知结果如何都立即清理本机信任。
public func requestUnpair(
    host: String,
    port: UInt16 = defaultPort,
    requesterDeviceId: String,
    requesterFingerprint: String,
    targetDeviceId: String,
    sharedSecret: String
) throws -> UnpairResponse {
    let requestID = UUID().uuidString.lowercased()
    let issuedAt = Int64(Date().timeIntervalSince1970 * 1_000)
    var request = UnpairRequest(
        requesterDeviceId: requesterDeviceId,
        requesterFingerprint: requesterFingerprint,
        targetDeviceId: targetDeviceId,
        requestId: requestID,
        issuedAt: issuedAt,
        signature: ""
    )
    let signature = try hmTransAuthenticationCode(
        sharedSecret: sharedSecret,
        purpose: "unpair-control-auth-v1",
        canonicalText: request.canonicalAuthenticationText
    )
    request = UnpairRequest(
        requesterDeviceId: requesterDeviceId,
        requesterFingerprint: requesterFingerprint,
        targetDeviceId: targetDeviceId,
        requestId: requestID,
        issuedAt: issuedAt,
        signature: signature
    )
    let connection = try BlockingNetworkConnection.connect(host: host, port: port)
    defer { connection.cancel() }
    try sendJSONLine(request, connection: connection)
    return try readJSONLine(connection: connection)
}

/// 连接保活探测：向对端接收服务发一条 link_ping 并等待 link_pong。
///
/// 只有拿到对端应用层回执才算「对端真的在线」——纯 TCP 端口可连只能证明网络可达，
/// 不能证明对端接收服务还活着（端口可能被别的进程占用，或应用已退出但套接字未回收）。
public func linkPing(
    host: String,
    port: UInt16 = defaultPort,
    requesterDeviceId: String,
    targetDeviceId: String,
    timeout: TimeInterval = 1.5
) -> Bool {
    let requestId = UUID().uuidString.lowercased()
    let request = LinkPing(
        requesterDeviceId: requesterDeviceId,
        targetDeviceId: targetDeviceId,
        requestId: requestId,
        issuedAt: Int64(Date().timeIntervalSince1970 * 1_000)
    )
    guard let connection = try? BlockingNetworkConnection.connect(
        host: host,
        port: port,
        operationTimeout: timeout
    ) else { return false }
    defer { connection.cancel() }
    do {
        try sendJSONLine(request, connection: connection)
        let pong: LinkPong = try readJSONLine(connection: connection, totalTimeout: timeout)
        return pong.type == "link_pong"
            && pong.requestId == requestId
            && pong.responderDeviceId == targetDeviceId
    } catch {
        return false
    }
}

/// 通过兼容 HMTrans v0.2 的 TCP 线协议发送一个可续传文件载荷。
public func sendFile(
    fileURL: URL,
    host: String,
    port: UInt16 = defaultPort,
    transferId: String = UUID().uuidString,
    senderDeviceId: String? = nil,
    senderName: String? = nil,
    senderPlatform: String? = nil,
    sourceKind: String = "file",
    payloadKind: String = "file",
    sourceName: String? = nil,
    sourceSize: Int64? = nil,
    sourceFileCount: Int? = nil,
    senderFingerprint: String? = nil,
    sharedSecret: String? = nil,
    networkTimeout: TimeInterval = 30,
    control: TransferControl? = nil,
    receiveDecisionTimeout: TimeInterval = hmTransReceiveDecisionTimeout,
    onWaitingForReceiver: (() -> Void)? = nil,
    onProgress: ProgressHandler? = nil
) throws {
    try control?.waitIfNeeded()
    let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    guard let fileSizeNumber = attributes[.size] as? NSNumber else {
        throw HMTransError.system("无法读取文件大小：\(fileURL.path)")
    }

    let fileSize = fileSizeNumber.int64Value
    let sha256 = try sha256Hex(for: fileURL, control: control)
    let totalChunks = Int((fileSize + Int64(defaultChunkSize) - 1) / Int64(defaultChunkSize))
    let unsignedMeta = FileMeta(
        transferId: transferId,
        senderDeviceId: senderDeviceId,
        senderName: senderName,
        senderPlatform: senderPlatform,
        // 文件夹载荷的 fileURL 是内部 zip，必须在协议层就带真实文件夹名，
        // 否则接收端历史记录会显示成 zip 包。
        fileName: sourceName ?? fileURL.lastPathComponent,
        fileSize: fileSize,
        sha256: sha256,
        totalChunks: totalChunks,
        resumeSupported: true,
        sourceKind: sourceKind,
        payloadKind: payloadKind,
        sourceName: sourceName ?? fileURL.lastPathComponent,
        sourceSize: sourceSize ?? fileSize,
        sourceFileCount: sourceFileCount ?? 1,
        senderFingerprint: senderFingerprint
    )
    let meta = if let sharedSecret {
        try authenticatedFileMeta(unsignedMeta, sharedSecret: sharedSecret)
    } else {
        unsignedMeta
    }

    let connection = try BlockingNetworkConnection.connect(
        host: host,
        port: port,
        operationTimeout: networkTimeout
    )
    control?.installCancellationHandler { connection.cancel() }
    defer { connection.cancel() }

    try control?.waitIfNeeded()
    try sendJSONLine(meta, connection: connection)
    onWaitingForReceiver?()

    // 接收方可能要等用户点「接收」，不能沿用控制消息默认的 30 秒。
    let decision: ReceiveDecision = try readJSONLine(
        connection: connection,
        totalTimeout: receiveDecisionTimeout
    )
    guard decision.accepted else {
        throw HMTransError.rejected("接收方拒绝：\(decision.reason ?? "无原因")")
    }

    let resumeOffset = decision.resumeOffset ?? 0
    guard resumeOffset >= 0, resumeOffset <= fileSize else {
        throw HMTransError.protocolError("接收方返回了无效断点：\(resumeOffset)/\(fileSize)")
    }
    onProgress?(resumeOffset, fileSize)

    try streamFile(
        fileURL,
        connection: connection,
        fileSize: fileSize,
        startingOffset: resumeOffset,
        control: control,
        onProgress: onProgress
    )

    try control?.waitIfNeeded()
    let result: TransferResult = try readJSONLine(connection: connection)
    guard result.transferId == transferId else {
        throw HMTransError.protocolError("接收方回执任务不匹配：\(result.transferId)")
    }
    guard result.type == "transfer_success" else {
        throw HMTransError.protocolError("接收方报告失败：\(result.reason ?? "unknown")")
    }
    try? sendJSONLine(TransferAck(transferId: transferId), connection: connection)
}

/// 接收单个文件，并在首个连接完成后返回。
public func receiveOneFile(
    port: UInt16 = defaultPort,
    outputDirectory: String = defaultReceiveDirectory(),
    shouldAccept: ReceiveDecisionHandler,
    onProgress: ReceiveProgressHandler? = nil
) throws -> ReceivedFile? {
    try FileManager.default.createDirectory(
        atPath: outputDirectory,
        withIntermediateDirectories: true
    )

    guard let nwPort = NWEndpoint.Port(rawValue: port) else {
        throw HMTransError.usage("无效端口：\(port)")
    }

    let parameters = NWParameters.tcp
    parameters.allowLocalEndpointReuse = true
    let listener = try NWListener(using: parameters, on: nwPort)
    let queue = DispatchQueue(label: "HMTrans.ReceiveOne.Listener", qos: .userInitiated)
    let semaphore = DispatchSemaphore(value: 0)
    let box = ListenerBox()

    listener.newConnectionHandler = { connection in
        box.accept(connection)
        semaphore.signal()
    }
    listener.stateUpdateHandler = { state in
        if case .failed(let error) = state {
            box.fail(error)
            semaphore.signal()
        }
    }
    listener.start(queue: queue)
    defer { listener.cancel() }

    semaphore.wait()
    if let error = box.error {
        throw HMTransError.system("监听失败：\(error.localizedDescription)")
    }
    guard let connection = box.connection else {
        throw HMTransError.system("没有可用连接")
    }

    let blocking = try BlockingNetworkConnection(existing: connection)
    defer { blocking.cancel() }
    let firstLine = try blocking.readLine(totalTimeout: 10)
    return try receiveFromConnection(
        connection: blocking,
        outputDirectory: outputDirectory,
        firstLine: firstLine,
        shouldAccept: shouldAccept,
        onProgress: onProgress,
        treeEntrySecret: nil
    )
}

public final class PersistentFileReceiver: @unchecked Sendable {
    private static let maximumOpenConnections = 16
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "HMTrans.PersistentReceiver", qos: .userInitiated)
    private let connectionQueue = DispatchQueue(
        label: "HMTrans.PersistentReceiver.Connections",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private var listener: NWListener?
    private var running = false
    private var openConnectionCount = 0
    private var acceptedConnections: [ObjectIdentifier: NWConnection] = [:]
    private var activeTransfers: [String: BlockingNetworkConnection] = [:]
    private var pausedTransferIDs: Set<String> = []
    private var cancelledTransferIDs: Set<String> = []
    /// 本机设备 ID，用于应答 link_ping 与校验对端身份。
    private var selfDeviceID: String = ""
    /// 收到对端 link_ping 时回调对端设备 ID。
    private var linkPingObserver: ((String) -> Void)?
    private var linkWatchSecret: (@Sendable (String) -> String?)?
    private var linkWatchPresence: (@Sendable (String, Bool) -> Void)?
    private var linkWatchConnections: [String: NWConnection] = [:]
    private var lastLinkWatchIssuedAt: [String: Int64] = [:]
    /// 按 file_meta 找出对端配对密钥，用于校验 tree-v2 的逐条目哈希尾帧。
    private var treeEntrySecretProvider: (@Sendable (FileMeta) -> String?)?
    /// 已交付内容索引：tree-dedup-v1 用它判断哪些条目可以跳过传输。
    private var treeCatalog: TreeContentCatalog = .shared
    /// 配对请求频控：按 requesterDeviceId 限 5 次/分钟，防止六位码暴力尝试阻塞服务。
    private var pairingAttempts: [String: [Date]] = [:]
    /// 配对确认失败记录：证明错误也消耗尝试预算，达到阈值后短期封禁该来源。
    private var pairingFailures: [String: [Date]] = [:]
    /// 达到失败阈值后的封禁截止时间；封禁期内直接拒绝，不再进行密钥派生。
    private var pairingBlockedUntil: [String: Date] = [:]

    public init() {}

    /// 启动接收服务前写入本机设备 ID；未写入时保活探测一律不应答。
    public func setSelfDeviceID(_ deviceID: String) {
        lock.lock()
        selfDeviceID = deviceID
        lock.unlock()
    }

    /// 入站 link_ping 是比本机主动探测更强的在线证据：对端能连上监听端口，
    /// 说明它可达且 TCP 栈正常。上层必须据此刷新在线状态，否则单向探测超时
    /// 会让本机在「已连接 / 未连接」之间反复翻转，而对端一直显示已连接。
    public func setLinkPingObserver(_ observer: ((String) -> Void)?) {
        lock.lock()
        linkPingObserver = observer
        lock.unlock()
    }

    public func setLinkWatchAuthentication(_ provider: @escaping @Sendable (String) -> String?,
                                           onPresence: @escaping @Sendable (String, Bool) -> Void) {
        lock.withLock {
            linkWatchSecret = provider
            linkWatchPresence = onPresence
        }
    }

    /// 上层用已配对设备的共享密钥校验 tree-v2 哈希尾帧；未提供时跳过尾帧签名校验（与 file_meta 未签名时的信任级别一致）。
    public func setTreeEntrySecretProvider(_ provider: (@Sendable (FileMeta) -> String?)?) {
        lock.lock()
        treeEntrySecretProvider = provider
        lock.unlock()
    }

    /// 记录一次配对确认失败；达到窗口阈值后短期封禁该来源，封禁期内不再派生密钥。
    private func recordPairingFailure(_ requesterDeviceID: String) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        var failures = (pairingFailures[requesterDeviceID] ?? [])
            .filter { now.timeIntervalSince($0) < PairingThrottle.failureWindow }
        failures.append(now)
        if failures.count >= PairingThrottle.maxFailuresPerWindow {
            pairingFailures.removeValue(forKey: requesterDeviceID)
            pairingBlockedUntil[requesterDeviceID] = now.addingTimeInterval(PairingThrottle.blockDuration)
        } else {
            pairingFailures[requesterDeviceID] = failures
        }
        trimPairingMap(&pairingFailures, recency: { $0.last ?? .distantPast })
        trimPairingMap(&pairingBlockedUntil, recency: { $0 })
    }

    private func clearPairingThrottle(_ requesterDeviceID: String) {
        lock.lock()
        pairingAttempts.removeValue(forKey: requesterDeviceID)
        pairingFailures.removeValue(forKey: requesterDeviceID)
        pairingBlockedUntil.removeValue(forKey: requesterDeviceID)
        lock.unlock()
    }

    /// 测试或宿主可注入独立的内容索引，避免用例污染真实用户目录。
    public func setTreeCatalog(_ catalog: TreeContentCatalog) {
        lock.lock()
        treeCatalog = catalog
        lock.unlock()
    }

    public func start(
        port: UInt16 = defaultPort,
        outputDirectory: String = defaultReceiveDirectory(),
        onPairingRequest: PairingRequestHandler? = nil,
        onUnpairRequest: UnpairRequestHandler? = nil,
        shouldAccept: @escaping ReceiveDecisionHandler,
        onProgress: ReceiveProgressHandler? = nil,
        onConnectionResult: @escaping ReceiveCompletionHandler
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw HMTransError.usage("无效端口：\(port)")
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: nwPort)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            self.lock.lock()
            let canAccept = self.openConnectionCount < Self.maximumOpenConnections
            if canAccept {
                self.openConnectionCount += 1
                self.acceptedConnections[ObjectIdentifier(connection)] = connection
            }
            self.lock.unlock()
            guard canAccept else {
                coreLog.warning("Rejected TCP connection because the receiver is at capacity")
                connection.cancel()
                return
            }
            handle(
                connection: connection,
                outputDirectory: outputDirectory,
                onPairingRequest: onPairingRequest,
                onUnpairRequest: onUnpairRequest,
                shouldAccept: shouldAccept,
                onProgress: onProgress,
                onConnectionResult: onConnectionResult
            )
        }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                coreLog.error("Persistent receiver listener failed: \(error.localizedDescription, privacy: .public)")
                onConnectionResult(.failure(HMTransError.system("监听失败：\(error.localizedDescription)")))
            }
        }
        listener.start(queue: queue)
        self.listener = listener
        running = true
    }

    public func stop() {
        lock.lock()
        let current = listener
        let accepted = Array(acceptedConnections.values)
        let active = Array(activeTransfers.values)
        let watchPeers = Array(linkWatchConnections.keys)
        let presence = linkWatchPresence
        listener = nil
        acceptedConnections.removeAll()
        linkWatchConnections.removeAll()
        activeTransfers.removeAll()
        openConnectionCount = 0
        running = false
        lock.unlock()

        current?.cancel()
        accepted.forEach { $0.cancel() }
        active.forEach { $0.cancel() }
        watchPeers.forEach { presence?($0, false) }
    }

    public var isIdle: Bool {
        lock.lock()
        defer { lock.unlock() }
        return openConnectionCount == linkWatchConnections.count && activeTransfers.isEmpty
    }

    /// 暂停接收只关闭数据连接；私有分片会保留，恢复后发送端可协商已保存偏移量。
    public func pauseTransfer(_ transferID: String) {
        lock.lock()
        pausedTransferIDs.insert(transferID)
        let connection = activeTransfers[transferID]
        lock.unlock()
        connection?.cancel()
    }

    public func resumeTransfer(_ transferID: String) {
        lock.lock()
        pausedTransferIDs.remove(transferID)
        cancelledTransferIDs.remove(transferID)
        lock.unlock()
    }

    public func cancelTransfer(_ transferID: String, deletePartial: Bool = false) {
        lock.lock()
        cancelledTransferIDs.insert(transferID)
        pausedTransferIDs.remove(transferID)
        let connection = activeTransfers[transferID]
        lock.unlock()
        connection?.cancel()
        if deletePartial {
            removeStagingFiles(transferID: transferID)
        }
    }

    private func handleLinkWatch(firstLine: String, blocking: BlockingNetworkConnection,
                                 connection: NWConnection) throws {
        var frame = try JSONDecoder().decode(LinkWatchFrame.self, from: Data(firstLine.utf8))
        let (localID, getSecret, presence) = lock.withLock { (selfDeviceID, linkWatchSecret, linkWatchPresence) }
        let peerID = frame.requesterDeviceId
        guard frame.type == "link_watch", frame.targetDeviceId == localID, !localID.isEmpty,
              let getSecret, let secret = getSecret(peerID), frame.isAuthentic(using: secret) else { return }
        let registration: (Bool, NWConnection?) = lock.withLock {
            let currentTime = Int64(Date().timeIntervalSince1970 * 1_000)
            lastLinkWatchIssuedAt = lastLinkWatchIssuedAt.filter { currentTime - $0.value <= 15_000 }
            guard running, acceptedConnections[ObjectIdentifier(connection)] != nil,
                  frame.issuedAt > (lastLinkWatchIssuedAt[peerID] ?? -1),
                  linkWatchConnections.count < 8 || linkWatchConnections[peerID] != nil else { return (false, nil) }
            lastLinkWatchIssuedAt[peerID] = frame.issuedAt
            return (true, linkWatchConnections.updateValue(connection, forKey: peerID))
        }
        guard registration.0 else { return }
        registration.1?.cancel()
        defer {
            let wasCurrent = lock.withLock {
                guard linkWatchConnections[peerID] === connection else { return false }
                linkWatchConnections.removeValue(forKey: peerID)
                return true
            }
            if wasCurrent { presence?(peerID, false) }
        }
        var lastIssuedAt: Int64 = -1
        while frame.type == "link_watch", frame.targetDeviceId == localID, frame.requesterDeviceId == peerID,
              frame.issuedAt > lastIssuedAt, getSecret(peerID) == secret, frame.isAuthentic(using: secret) {
            let accepted = lock.withLock {
                guard linkWatchConnections[peerID] === connection,
                      frame.issuedAt >= (lastLinkWatchIssuedAt[peerID] ?? -1) else { return false }
                lastLinkWatchIssuedAt[peerID] = frame.issuedAt
                return true
            }
            if !accepted { break }
            lastIssuedAt = frame.issuedAt
            let ack = try LinkWatchFrame(type: "link_watch_ack", requesterDeviceId: peerID, targetDeviceId: localID,
                     requestId: frame.requestId, issuedAt: frame.issuedAt, sharedSecret: secret)
            try sendJSONLine(ack, connection: blocking)
            presence?(peerID, true)
            let next = try blocking.readLine(maxBytes: 4096, totalTimeout: 5)
            frame = try JSONDecoder().decode(LinkWatchFrame.self, from: Data(next.utf8))
        }
    }

    private func handle(
        connection: NWConnection,
        outputDirectory: String,
        onPairingRequest: PairingRequestHandler?,
        onUnpairRequest: UnpairRequestHandler?,
        shouldAccept: @escaping ReceiveDecisionHandler,
        onProgress: ReceiveProgressHandler?,
        onConnectionResult: @escaping ReceiveCompletionHandler
    ) {
        connectionQueue.async {
            var currentTransferID: String?
            defer {
                self.lock.lock()
                if self.acceptedConnections.removeValue(forKey: ObjectIdentifier(connection)) != nil {
                    self.openConnectionCount = max(0, self.openConnectionCount - 1)
                }
                self.lock.unlock()
            }
            do {
                let blocking = try BlockingNetworkConnection(existing: connection)
                defer { blocking.cancel() }
                // 首条控制消息必须在固定总时限内完整到达，不能让慢速逐字节连接
                // 通过反复刷新单次读取超时长期占用接收槽位。
                let firstLine = try blocking.readLine(totalTimeout: 10)
                let envelope = try JSONDecoder().decode(
                    IncomingEnvelope.self,
                    from: Data(firstLine.utf8)
                )
                if envelope.type == "link_watch" {
                    try? self.handleLinkWatch(firstLine: firstLine, blocking: blocking, connection: connection)
                    return
                }
                if envelope.type == "link_ping" {
                    // 保活探测不携带任何业务数据，必须立即回执并释放连接，
                    // 不能进入文件接收状态机，也不能占用接收连接配额。
                    let ping = try JSONDecoder().decode(LinkPing.self, from: Data(firstLine.utf8))
                    self.lock.lock()
                    let selfDeviceID = self.selfDeviceID
                    self.lock.unlock()
                    let compatible = ping.app == "HMTrans"
                        && ping.version == hmTransProtocolVersion
                        && !selfDeviceID.isEmpty
                        && ping.targetDeviceId == selfDeviceID
                        && !ping.requestId.isEmpty
                    if compatible {
                        try sendJSONLine(
                            LinkPong(
                                responderDeviceId: selfDeviceID,
                                targetDeviceId: ping.requesterDeviceId,
                                requestId: ping.requestId,
                                issuedAt: Int64(Date().timeIntervalSince1970 * 1_000)
                            ),
                            connection: blocking
                        )
                        self.lock.lock()
                        let observer = self.linkPingObserver
                        self.lock.unlock()
                        observer?(ping.requesterDeviceId)
                    }
                    return
                }
                if envelope.type == "pairing_request" {
                    let request = try JSONDecoder().decode(PairingRequest.self, from: Data(firstLine.utf8))
                    let compatibleBase = request.app == "HMTrans"
                        && request.version == hmTransProtocolVersion
                        && !request.requesterDeviceId.isEmpty
                        && !request.requesterFingerprint.isEmpty
                        && !request.targetDeviceId.isEmpty
                        && !request.targetFingerprint.isEmpty
                        && request.securityVersion == hmTransSecurityVersion
                    let compatible = compatibleBase
                        && request.requestId.count >= 1 && request.requestId.count <= 128
                        && !request.requestId.contains("\u{0000}")
                    self.lock.lock()
                    let boundSelfId = self.selfDeviceID
                    self.lock.unlock()
                    let targetBound = boundSelfId.isEmpty || request.targetDeviceId == boundSelfId
                    let bindingCompatible = compatible && targetBound
                    var pairingBlocked = false
                    if bindingCompatible {
                        self.lock.lock()
                        let now = Date()
                        let attemptCutoff = now.addingTimeInterval(-PairingThrottle.attemptWindow)
                        let failureCutoff = now.addingTimeInterval(-PairingThrottle.failureWindow)
                        self.pairingAttempts = self.pairingAttempts
                            .mapValues { $0.filter { $0 > attemptCutoff } }
                            .filter { !$0.value.isEmpty }
                        self.pairingFailures = self.pairingFailures
                            .mapValues { $0.filter { $0 > failureCutoff } }
                            .filter { !$0.value.isEmpty }
                        self.pairingBlockedUntil = self.pairingBlockedUntil.filter { $0.value > now }
                        if let until = self.pairingBlockedUntil[request.requesterDeviceId], until > now {
                            pairingBlocked = true
                        } else {
                            var attempts = self.pairingAttempts[request.requesterDeviceId] ?? []
                            if attempts.count >= PairingThrottle.maxAttemptsPerWindow {
                                pairingBlocked = true
                                self.pairingBlockedUntil[request.requesterDeviceId] = now.addingTimeInterval(PairingThrottle.blockDuration)
                            } else {
                                attempts.append(now)
                                self.pairingAttempts[request.requesterDeviceId] = attempts
                            }
                        }
                        trimPairingMap(&self.pairingAttempts, recency: { $0.last ?? .distantPast })
                        trimPairingMap(&self.pairingFailures, recency: { $0.last ?? .distantPast })
                        trimPairingMap(&self.pairingBlockedUntil, recency: { $0 })
                        self.lock.unlock()
                    }
                    if pairingBlocked {
                        try sendJSONLine(PairingChallenge(
                            accepted: false,
                            requestId: request.requestId,
                            reason: "rate_limited"
                        ), connection: blocking)
                        return
                    }
                    guard bindingCompatible else {
                        try sendJSONLine(PairingChallenge(
                            accepted: false,
                            requestId: request.requestId,
                            reason: "protocol_incompatible"
                        ), connection: blocking)
                        return
                    }
                    guard let decision = onPairingRequest?(request) else {
                        try sendJSONLine(PairingChallenge(
                            accepted: false,
                            requestId: request.requestId,
                            reason: "pairing_code_expired"
                        ), connection: blocking)
                        return
                    }
                    let authorization: PairingAuthorization
                    switch decision {
                    case .reject(let reason):
                        // 拒绝/取消/超时都必须明确回绝，且不消耗密钥派生。
                        try sendJSONLine(PairingChallenge(
                            accepted: false,
                            requestId: request.requestId,
                            reason: sanitizedReason(reason, fallback: "pairing_rejected")
                        ), connection: blocking)
                        return
                    case .authorize(let value):
                        authorization = value
                    }
                    let responder: PairingResponderState
                    do {
                        responder = try PairingResponderState(request: request, code: authorization.code)
                    } catch {
                        self.recordPairingFailure(request.requesterDeviceId)
                        try sendJSONLine(PairingChallenge(
                            accepted: false,
                            requestId: request.requestId,
                            reason: "invalid_pairing_handshake"
                        ), connection: blocking)
                        return
                    }
                    try sendJSONLine(responder.challenge, connection: blocking)
                    let confirmation: PairingConfirmation = try readJSONLine(connection: blocking)
                    var accepted = responder.accepts(confirmation)
                    var failureReason = "invalid_pairing_code"
                    if accepted && responder.challenge.isExpired() {
                        // 挑战只在短窗口内有效：即使证明正确，超时也不再建立新信任。
                        accepted = false
                        failureReason = "pairing_timeout"
                    }
                    if accepted {
                        authorization.establish(sharedSecret: responder.masterSecret)
                        self.clearPairingThrottle(request.requesterDeviceId)
                    } else {
                        self.recordPairingFailure(request.requesterDeviceId)
                    }
                    try sendJSONLine(PairingResponse(
                        accepted: accepted,
                        reason: accepted ? nil : failureReason
                    ), connection: blocking)
                    return
                }
                if envelope.type == "unpair_request" {
                    let request = try JSONDecoder().decode(UnpairRequest.self, from: Data(firstLine.utf8))
                    let compatible = request.app == "HMTrans"
                        && request.version == hmTransProtocolVersion
                        && !request.requesterDeviceId.isEmpty
                        && !request.requesterFingerprint.isEmpty
                        && !request.targetDeviceId.isEmpty
                    let accepted = compatible && (onUnpairRequest?(request) ?? false)
                    try sendJSONLine(
                        UnpairResponse(
                            accepted: accepted,
                            reason: accepted ? nil : compatible ? "identity_mismatch" : "protocol_incompatible"
                        ),
                        connection: blocking
                    )
                    return
                }
                let meta = try JSONDecoder().decode(FileMeta.self, from: Data(firstLine.utf8))
                currentTransferID = meta.transferId
                self.lock.lock()
                let isPaused = self.pausedTransferIDs.contains(meta.transferId)
                let isCancelled = self.cancelledTransferIDs.contains(meta.transferId)
                if !isPaused && !isCancelled {
                    self.activeTransfers[meta.transferId] = blocking
                }
                self.lock.unlock()
                if isPaused || isCancelled {
                    try sendJSONLine(
                        ReceiveDecision(
                            accepted: false,
                            reason: isPaused ? "receiver_paused" : "receiver_cancelled"
                        ),
                        connection: blocking
                    )
                    return
                }
                defer {
                    self.lock.lock()
                    self.activeTransfers.removeValue(forKey: meta.transferId)
                    self.lock.unlock()
                }
                self.lock.lock()
                let secretProvider = self.treeEntrySecretProvider
                let catalog = self.treeCatalog
                self.lock.unlock()
                let treeEntrySecret = secretProvider?(meta)
                let received = try receiveFromConnection(
                    connection: blocking,
                    outputDirectory: outputDirectory,
                    firstLine: firstLine,
                    shouldAccept: shouldAccept,
                    onProgress: onProgress,
                    treeEntrySecret: treeEntrySecret,
                    treeCatalog: catalog
                )
                onConnectionResult(.success(received))
            } catch {
                coreLog.error("Receive connection failed: \(String(describing: error), privacy: .public)")
                if let currentTransferID {
                    onConnectionResult(.failure(ReceiveConnectionError(
                        transferID: currentTransferID,
                        underlyingDescription: error.localizedDescription
                    )))
                } else {
                    onConnectionResult(.failure(error))
                }
            }
        }
    }
}

private func removeStagingFiles(transferID: String) {
    guard let root = try? FileManager.default.url(
        for: .applicationSupportDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true
    ) else { return }
    let safeID = transferID.replacingOccurrences(
        of: "[^A-Za-z0-9._-]",
        with: "_",
        options: .regularExpression
    )
    let staging = root.appendingPathComponent("HMTrans/Staging", isDirectory: true)
    try? FileManager.default.removeItem(at: staging.appendingPathComponent(safeID).appendingPathExtension("part"))
    try? FileManager.default.removeItem(at: staging.appendingPathComponent("\(safeID).part.blocks.jsonl"))
    try? FileManager.default.removeItem(at: staging.appendingPathComponent(safeID).appendingPathExtension("meta.json"))
    // 目录树暂存：重建中的目录树、清单与续传进度。
    try? FileManager.default.removeItem(
        at: staging.appendingPathComponent("\(safeID)-tree", isDirectory: true)
    )
    try? FileManager.default.removeItem(
        at: staging.appendingPathComponent("\(safeID)-tree.manifest.json")
    )
    try? FileManager.default.removeItem(
        at: staging.appendingPathComponent("\(safeID)-tree.progress.json")
    )
}

private struct IncomingEnvelope: Decodable {
    let type: String
}

/// 配对尝试的本地边界。数值是产品约束而非可调性能参数：
/// 60 秒内最多 5 次新请求、300 秒内最多 5 次确认失败，超出后封禁 300 秒。
private enum PairingThrottle {
    static let attemptWindow: TimeInterval = 60
    static let maxAttemptsPerWindow = 5
    static let failureWindow: TimeInterval = 300
    static let maxFailuresPerWindow = 5
    static let blockDuration: TimeInterval = 300
}

/// 把内部原因码规范化为可上线传输的短文本：去控制字符、截断、空值回退。
func sanitizedReason(_ reason: String, fallback: String) -> String {
    let filtered = reason.unicodeScalars.filter { scalar in
        scalar.value >= 0x20 && scalar.value != 0x7F
    }
    var text = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty { text = fallback }
    if text.utf8.count > 256 {
        text = String(text.prefix(80)) + "…"
    }
    return text
}

/// 频控表有界：超过容量时淘汰最久未活动的键，避免伪造设备 ID 造成内存增长。
private func trimPairingMap<V>(_ map: inout [String: V], limit: Int = 1024, recency: (V) -> Date) {
    while map.count > limit {
        guard let oldest = map.min(by: { recency($0.value) < recency($1.value) })?.key else { break }
        map.removeValue(forKey: oldest)
    }
}

private final class ListenerBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var connection: NWConnection?
    private(set) var error: Error?

    func accept(_ newConnection: NWConnection) {
        lock.lock()
        defer { lock.unlock() }
        if connection == nil {
            connection = newConnection
        } else {
            newConnection.cancel()
        }
    }

    func fail(_ newError: Error) {
        lock.lock()
        error = newError
        lock.unlock()
    }
}

final class BlockingNetworkConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let operationTimeout: TimeInterval
    private var inbox = Data()

    static func connect(
        host: String,
        port: UInt16,
        operationTimeout: TimeInterval = 30
    ) throws -> BlockingNetworkConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw HMTransError.usage("无效端口：\(port)")
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        return try BlockingNetworkConnection(
            existing: connection,
            role: "发送端",
            operationTimeout: operationTimeout
        )
    }

    init(
        existing connection: NWConnection,
        role: String = "接收端",
        operationTimeout: TimeInterval = 30
    ) throws {
        self.connection = connection
        self.queue = DispatchQueue(label: "HMTrans.NWConnection.\(UUID().uuidString)", qos: .userInitiated)
        self.operationTimeout = max(0.1, operationTimeout)
        try startAndWait(role: role)
    }

    func cancel() {
        connection.cancel()
    }

    func send(_ data: Data) throws {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<Void>()
        connection.send(content: data, completion: .contentProcessed { error in
            if let error {
                box.set(.failure(HMTransError.system("send 失败：\(error.localizedDescription)")))
            } else {
                box.set(.success(()))
            }
            semaphore.signal()
        })
        guard semaphore.wait(timeout: .now() + operationTimeout) == .success else {
            connection.cancel()
            throw HMTransError.system("发送超时，对方设备可能已离线")
        }
        try box.value.get()
    }

    func readLine(maxBytes: Int = 64 * 1024, totalTimeout: TimeInterval? = nil) throws -> String {
        let expiresAt = Date().addingTimeInterval(max(0.1, totalTimeout ?? operationTimeout))
        while inbox.count < maxBytes {
            if let newline = inbox.firstIndex(of: 0x0A) {
                let lineData = inbox[..<newline]
                inbox.removeSubrange(..<inbox.index(after: newline))
                return String(decoding: lineData, as: UTF8.self)
            }
            let remaining = expiresAt.timeIntervalSinceNow
            guard remaining > 0 else {
                connection.cancel()
                throw HMTransError.system("控制消息接收超时")
            }
            inbox.append(try readSome(maximumLength: 4096, timeout: remaining))
        }
        throw HMTransError.protocolError("控制消息超过 \(maxBytes) bytes")
    }

    func waitForAcknowledgement(
        transferId: String,
        timeout: TimeInterval = 15,
        retransmit: () throws -> Void
    ) {
        let semaphore = DispatchSemaphore(value: 0)
        var inbox = Data()
        let deadline = Date().addingTimeInterval(timeout)
        var nextRetransmission = Date().addingTimeInterval(0.5)
        var box = receiveAcknowledgementChunk(semaphore: semaphore)

        while Date() < deadline {
            if let newline = inbox.firstIndex(of: 0x0A) {
                let lineData = inbox[..<newline]
                inbox.removeSubrange(..<inbox.index(after: newline))
                if let acknowledgement = try? JSONDecoder().decode(TransferAck.self, from: Data(lineData)),
                   acknowledgement.type == "transfer_ack", acknowledgement.transferId == transferId {
                    return
                }
                guard inbox.count <= 64 * 1_024 else { return }
                box = receiveAcknowledgementChunk(semaphore: semaphore)
                continue
            }

            let waitInterval = min(0.5, max(0.001, deadline.timeIntervalSinceNow))
            if semaphore.wait(timeout: .now() + waitInterval) == .success {
                do {
                    inbox.append(try box.value.get())
                } catch {
                    return
                }
                guard inbox.count <= 64 * 1_024 else { return }
                box = receiveAcknowledgementChunk(semaphore: semaphore)
            } else if Date() >= nextRetransmission {
                do {
                    try retransmit()
                } catch {
                    return
                }
                nextRetransmission = Date().addingTimeInterval(0.5)
            }
        }
    }

    private func receiveAcknowledgementChunk(semaphore: DispatchSemaphore) -> ResultBox<Data> {
        let box = ResultBox<Data>()
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
            if let error {
                box.set(.failure(HMTransError.system("recv 失败：\(error.localizedDescription)")))
            } else if let data, !data.isEmpty {
                box.set(.success(data))
            } else if isComplete {
                box.set(.failure(HMTransError.protocolError("连接已关闭")))
            } else {
                box.set(.failure(HMTransError.protocolError("读取到空数据")))
            }
            semaphore.signal()
        }
        return box
    }

    /// 精确读取指定字节数，用于读取目录树清单这类「先声明长度」的载荷。
    func readExactBytes(count: Int) throws -> Data {
        guard count >= 0 else {
            throw HMTransError.protocolError("读取长度非法：\(count)")
        }
        var result = Data()
        result.reserveCapacity(count)
        if !inbox.isEmpty {
            let take = min(inbox.count, count)
            result.append(inbox.prefix(take))
            inbox.removeSubrange(..<inbox.index(inbox.startIndex, offsetBy: take))
        }
        while result.count < count {
            let requested = min(defaultChunkSize, count - result.count)
            result.append(try readSome(maximumLength: requested))
        }
        return result
    }

    func readPayload(
        to tempURL: URL,
        fileSize: Int64,
        startingOffset: Int64 = 0,
        chunkSize: Int = defaultChunkSize,
        onData: ((Data) -> Void)? = nil,
        onProgress: ProgressHandler?
    ) throws {
        if startingOffset == 0 {
            try? FileManager.default.removeItem(at: tempURL)
            guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
                throw HMTransError.system("无法创建临时接收文件：\(tempURL.lastPathComponent)")
            }
        }
        let handle = try FileHandle(forWritingTo: tempURL)
        defer { try? handle.close() }

        if startingOffset > 0 {
            try handle.seek(toOffset: UInt64(startingOffset))
        }

        var remaining = fileSize - startingOffset
        var received = startingOffset
        onProgress?(received, fileSize)

        if !inbox.isEmpty, remaining > 0 {
            let count = min(inbox.count, Int(remaining))
            let chunk = Data(inbox.prefix(count))
            try handle.write(contentsOf: chunk)
            onData?(chunk)
            inbox.removeSubrange(..<inbox.index(inbox.startIndex, offsetBy: count))
            remaining -= Int64(count)
            received += Int64(count)
            onProgress?(received, fileSize)
        }

        while remaining > 0 {
            let requested = min(max(1, chunkSize), Int(remaining))
            let data = try readSome(maximumLength: requested)
            try handle.write(contentsOf: data)
            onData?(data)
            remaining -= Int64(data.count)
            received += Int64(data.count)
            onProgress?(received, fileSize)
        }
    }

    /// 读取指定字节数的载荷，同时增量计算 SHA-256 并返回十六进制摘要。
    /// tree-v2 接收端不需要在落盘后再读一遍文件，40 GB 级目录可省掉一次全量磁盘读取。
    func readPayloadHashing(
        to tempURL: URL,
        fileSize: Int64,
        startingOffset: Int64 = 0,
        chunkSize: Int = defaultChunkSize,
        onProgress: ProgressHandler?
    ) throws -> String {
        if startingOffset == 0 {
            try? FileManager.default.removeItem(at: tempURL)
            guard FileManager.default.createFile(atPath: tempURL.path, contents: nil) else {
                throw HMTransError.system("无法创建临时接收文件：\(tempURL.lastPathComponent)")
            }
        }
        let handle = try FileHandle(forWritingTo: tempURL)
        defer { try? handle.close() }
        if startingOffset > 0 {
            try handle.seek(toOffset: UInt64(startingOffset))
        }

        var hasher = SHA256()
        var remaining = fileSize - startingOffset
        var received = startingOffset
        onProgress?(received, fileSize)

        if !inbox.isEmpty, remaining > 0 {
            let count = min(inbox.count, Int(remaining))
            let chunk = Data(inbox.prefix(count))
            try handle.write(contentsOf: chunk)
            hasher.update(data: chunk)
            inbox.removeSubrange(..<inbox.index(inbox.startIndex, offsetBy: count))
            remaining -= Int64(count)
            received += Int64(count)
            onProgress?(received, fileSize)
        }

        while remaining > 0 {
            let requested = min(max(1, chunkSize), Int(remaining))
            let data = try readSome(maximumLength: requested)
            try handle.write(contentsOf: data)
            hasher.update(data: data)
            remaining -= Int64(data.count)
            received += Int64(data.count)
            onProgress?(received, fileSize)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func startAndWait(role: String) throws {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<Void>()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                box.set(.success(()))
                semaphore.signal()
            case .failed(let error):
                box.set(.failure(HMTransError.system("连接失败：\(error.localizedDescription)")))
                semaphore.signal()
            case .cancelled:
                box.set(.failure(HMTransError.system("连接已取消")))
                semaphore.signal()
            default:
                break
            }
        }
        connection.start(queue: queue)
        // 调用方可为探测或测试使用更短超时；正式连接的 TCP 握手上限仍为十秒。
        let connectTimeout = min(10, operationTimeout)
        guard semaphore.wait(timeout: .now() + connectTimeout) == .success else {
            connection.cancel()
            throw HMTransError.system("\(role)连接超时")
        }
        try box.value.get()
    }

    private func readSome(maximumLength: Int, timeout: TimeInterval? = nil) throws -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<Data>()
        connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, isComplete, error in
            if let error {
                box.set(.failure(HMTransError.system("recv 失败：\(error.localizedDescription)")))
            } else if let data, !data.isEmpty {
                box.set(.success(data))
            } else if isComplete {
                box.set(.failure(HMTransError.protocolError("连接已关闭")))
            } else {
                box.set(.failure(HMTransError.protocolError("读取到空数据")))
            }
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + max(0.1, timeout ?? operationTimeout)) == .success else {
            connection.cancel()
            throw HMTransError.system("接收超时，对方设备可能已离线")
        }
        return try box.value.get()
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?

    var value: Result<T, Error> {
        lock.lock()
        defer { lock.unlock() }
        return result ?? .failure(HMTransError.system("异步操作未返回结果"))
    }

    func set(_ newValue: Result<T, Error>) {
        lock.lock()
        if result == nil {
            result = newValue
        }
        lock.unlock()
    }
}

private func receiveFromConnection(
    connection: BlockingNetworkConnection,
    outputDirectory: String,
    firstLine: String,
    shouldAccept: ReceiveDecisionHandler,
    onProgress: ReceiveProgressHandler?,
    treeEntrySecret: String? = nil,
    treeCatalog: TreeContentCatalog = .shared
) throws -> ReceivedFile? {
    let meta = try JSONDecoder().decode(FileMeta.self, from: Data(firstLine.utf8))
    coreLog.info("RECV-META \(meta.transferId, privacy: .public) type=\(meta.payloadKind ?? "file", privacy: .public) size=\(meta.fileSize)")
    guard meta.type == "file_meta", meta.app == "HMTrans", meta.version == hmTransProtocolVersion else {
        throw HMTransError.protocolError("不支持的元数据消息")
    }
    guard isValidHMTransTransferId(meta.transferId) else {
        throw HMTransError.protocolError("元数据 transferId 非法")
    }
    guard isValidHMTransFileName(meta.fileName) else {
        throw HMTransError.protocolError("元数据 fileName 非法")
    }
    guard isValidHMTransSHA256(meta.sha256) else {
        throw HMTransError.protocolError("元数据 sha256 非法")
    }
    guard meta.fileSize >= 0 else {
        throw HMTransError.protocolError("元数据 fileSize 非法")
    }
    // 目录树载荷按整树总量限制，普通单文件按产品上限限制。超限必须显式回绝并
    // 带上真实大小与上限，不能只让发送端看到「连接已关闭」。
    let sizeLimit = meta.payloadKind == "tree" ? maxTreeTotalBytes : hmTransMaxSingleFileBytes
    if meta.fileSize > sizeLimit {
        let reason = "file_too_large:limit=\(sizeLimit),size=\(meta.fileSize)"
        try? sendJSONLine(
            ReceiveDecision(accepted: false, reason: reason),
            connection: connection
        )
        throw HMTransError.rejected("文件大小 \(formatBytes(meta.fileSize)) 超过接收上限 \(formatBytes(sizeLimit))")
    }
    guard meta.chunkSize >= 1, meta.chunkSize <= 16 * 1_024 * 1_024 else {
        throw HMTransError.protocolError("元数据 chunkSize 超限")
    }
    guard meta.totalChunks >= 0, meta.totalChunks <= 10_000_000 else {
        throw HMTransError.protocolError("元数据 totalChunks 超限")
    }
    let expectedChunks: Int = meta.fileSize == 0 ? 0 : Int((meta.fileSize + Int64(meta.chunkSize) - 1) / Int64(meta.chunkSize))
    guard meta.totalChunks == expectedChunks else {
        throw HMTransError.protocolError("元数据 totalChunks 与 fileSize/chunkSize 不一致")
    }
    if let manifestSize = meta.manifestSize {
        guard manifestSize >= 0, manifestSize <= 32 * 1_024 * 1_024 else {
            throw HMTransError.protocolError("元数据 manifestSize 超限")
        }
    }
    if let entryCount = meta.entryCount {
        guard entryCount >= 0, entryCount <= maxTreeEntryCount else {
            throw HMTransError.protocolError("元数据 entryCount 超限")
        }
    }
    if let treeVersion = meta.treeVersion {
        guard treeVersion == 1 || treeVersion == 2 else {
            throw HMTransError.protocolError("元数据 treeVersion 非法")
        }
    }
    if meta.payloadKind == "tree" {
        guard let manifestSize = meta.manifestSize, manifestSize > 0 else {
            throw HMTransError.protocolError("目录树元数据缺少 manifestSize")
        }
        guard let entryCount = meta.entryCount else {
            throw HMTransError.protocolError("目录树元数据缺少 entryCount")
        }
        _ = entryCount
    } else {
        if meta.manifestSize != nil || meta.entryCount != nil || meta.treeVersion != nil {
            throw HMTransError.protocolError("非目录树元数据不应携带目录树字段")
        }
    }
    if meta.authenticationVersion != nil || meta.authenticationId != nil || meta.issuedAt != nil || meta.signature != nil {
        guard meta.authenticationVersion == hmTransSecurityVersion,
              let authId = meta.authenticationId, !authId.isEmpty, authId.count <= 128,
              let issuedAt = meta.issuedAt,
              let sig = meta.signature, sig.count == 64, isValidHMTransSHA256(sig) else {
            throw HMTransError.protocolError("元数据认证字段非法")
        }
        _ = issuedAt
    }
    if let secret = treeEntrySecret, meta.authenticationVersion != nil {
        guard verifyFileMetaAuthentication(meta, sharedSecret: secret) else {
            throw HMTransError.protocolError("文件元数据认证失败")
        }
    }

    let authorization = shouldAccept(meta)
    var rejectionReason: String?
    if case .reject(let reason) = authorization {
        rejectionReason = sanitizedReason(reason, fallback: "user_rejected")
    }
    coreLog.info("RECV-DECISION \(meta.transferId, privacy: .public) accepted=\(rejectionReason == nil)")
    if let rejectionReason {
        try sendJSONLine(
            ReceiveDecision(accepted: false, reason: rejectionReason),
            connection: connection
        )
        return nil
    }

    try FileManager.default.createDirectory(
        atPath: outputDirectory,
        withIntermediateDirectories: true
    )
    let stagingRoot = (try FileManager.default.url(
        for: .applicationSupportDirectory,
        in: .userDomainMask,
        appropriateFor: nil,
        create: true
    ))
        .appendingPathComponent("HMTrans", isDirectory: true)
        .appendingPathComponent("Staging", isDirectory: true)
    try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

    // 目录树载荷走独立分支：不落单文件分片，而是按清单重建目录结构。
    if meta.payloadKind == "tree" {
        // 协商顺序与单文件一致：手机发送端收到接受回执后才会发清单，
        // 不先回这行双方会互相等待直到发送端超时。
        try sendJSONLine(
            ReceiveDecision(accepted: true, reason: nil, resumeOffset: 0),
            connection: connection
        )
        let publishedURL: URL
        do {
            publishedURL = try receiveDirectoryTree(
                connection: connection,
                meta: meta,
                stagingRoot: stagingRoot,
                outputDirectory: URL(fileURLWithPath: outputDirectory, isDirectory: true),
                onProgress: onProgress,
                entrySecret: treeEntrySecret,
                catalog: treeCatalog
            )
        } catch {
            // 断开前把失败回执发给发送端，否则手机侧只能看到「连接已关闭」。
            try? sendJSONLine(
                TransferResult(
                    type: "transfer_failed",
                    transferId: meta.transferId,
                    sha256: nil,
                    reason: "receive_exception:\(error.localizedDescription)"
                ),
                connection: connection
            )
            throw error
        }
        coreLog.info("RECV-TREE-RESULT-SENT \(meta.transferId, privacy: .public)")
        try sendJSONLine(
            TransferResult(
                type: "transfer_success",
                transferId: meta.transferId,
                sha256: meta.sha256,
                reason: nil
            ),
            connection: connection
        )
        connection.waitForAcknowledgement(transferId: meta.transferId) {
            try sendJSONLine(
                TransferResult(
                    type: "transfer_success",
                    transferId: meta.transferId,
                    sha256: meta.sha256,
                    reason: nil
                ),
                connection: connection
            )
        }
        coreLog.info("RECV-TREE-ACK-DONE \(meta.transferId, privacy: .public)")
        return ReceivedFile(meta: meta, url: publishedURL)
    }

    let destinationURL = uniqueDestinationURL(
        directory: URL(fileURLWithPath: outputDirectory),
        fileName: meta.fileName
    )
    let safeTransferID = meta.transferId.replacingOccurrences(
        of: "[^A-Za-z0-9._-]",
        with: "_",
        options: .regularExpression
    )
    let stagingName = safeTransferID.isEmpty ? UUID().uuidString : safeTransferID
    let tempURL = stagingRoot
        .appendingPathComponent(stagingName)
        .appendingPathExtension("part")
    let metadataURL = stagingRoot
        .appendingPathComponent(stagingName)
        .appendingPathExtension("meta.json")

    // 续传偏移不能只看 .part 文件大小：必须逐块复验已落盘前缀的内容。
    // 验证不可靠时一律从 0 重收，宁可重复传输也不发布被污染的文件。
    let sidecarURL = ReceiveResumeVerification.sidecarURL(partURL: tempURL)
    var resumeOffset: Int64 = 0
    var resumeVerified = false
    if meta.resumeSupported == true,
       FileManager.default.fileExists(atPath: tempURL.path),
       FileManager.default.fileExists(atPath: metadataURL.path),
       let savedData = try? Data(contentsOf: metadataURL),
       let savedMeta = try? JSONDecoder().decode(FileMeta.self, from: savedData),
       savedMeta.sha256 == meta.sha256,
       savedMeta.fileSize == meta.fileSize,
       savedMeta.fileName == meta.fileName,
       savedMeta.chunkSize == meta.chunkSize,
       let plan = ReceiveResumeVerification.verify(partURL: tempURL, sidecarURL: sidecarURL, meta: meta) {
        if plan.verifiedBlockCount > 0 {
            do {
                try ReceiveResumeVerification.truncate(
                    partURL: tempURL, sidecarURL: sidecarURL, meta: meta, plan: plan
                )
                resumeOffset = plan.verifiedOffset
                resumeVerified = true
            } catch {
                resumeOffset = 0
            }
        }
    }
    if !resumeVerified {
        ReceiveResumeVerification.reset(partURL: tempURL, sidecarURL: sidecarURL)
        try? FileManager.default.removeItem(at: metadataURL)
        resumeOffset = 0
    }

    // 保留少量安全空间，避免接收端承诺接收后因发布元数据或最终重命名失败。
    let remainingBytes = max(0, meta.fileSize - resumeOffset)
    let safetyMargin: Int64 = 64 * 1_024 * 1_024
    if let available = try? stagingRoot.resourceValues(
        forKeys: [.volumeAvailableCapacityForImportantUsageKey]
    ).volumeAvailableCapacityForImportantUsage,
       available < remainingBytes + safetyMargin {
        try sendJSONLine(
            ReceiveDecision(
                accepted: false,
                reason: "insufficient_space:required=\(remainingBytes + safetyMargin),available=\(available)"
            ),
            connection: connection
        )
        return nil
    }
    try JSONEncoder().encode(meta).write(to: metadataURL, options: .atomic)

    try sendJSONLine(
        ReceiveDecision(accepted: true, reason: nil, resumeOffset: resumeOffset),
        connection: connection
    )

    let recorder = try ReceiveResumeVerification.makeRecorder(
        sidecarURL: sidecarURL, meta: meta, startingOffset: resumeOffset
    )
    try connection.readPayload(
        to: tempURL,
        fileSize: meta.fileSize,
        startingOffset: resumeOffset,
        onData: { recorder.append($0) }
    ) { current, total in
        onProgress?(meta, current, total)
    }
    recorder.finish()

    let receivedHash = try sha256Hex(for: tempURL)
    if receivedHash == meta.sha256 {
        let publishedURL: URL
        do {
            publishedURL = try publishReceivedPayload(
                meta: meta,
                payloadURL: tempURL,
                defaultDestination: destinationURL,
                outputDirectory: URL(fileURLWithPath: outputDirectory, isDirectory: true),
                stagingRoot: stagingRoot
            )
        } catch {
            try? sendJSONLine(
                TransferResult(
                    type: "transfer_failed",
                    transferId: meta.transferId,
                    sha256: receivedHash,
                    reason: "publish_exception:\(error.localizedDescription)"
                ),
                connection: connection
            )
            throw error
        }
        try? FileManager.default.removeItem(at: metadataURL)
        try? FileManager.default.removeItem(at: sidecarURL)
        let result = TransferResult(
            type: "transfer_success",
            transferId: meta.transferId,
            sha256: receivedHash,
            reason: nil
        )
        coreLog.info("RECV-FILE-RESULT-SENT \(meta.transferId, privacy: .public)")
        try sendJSONLine(result, connection: connection)
        connection.waitForAcknowledgement(transferId: meta.transferId) {
            try sendJSONLine(result, connection: connection)
        }
        coreLog.info("RECV-FILE-ACK-DONE \(meta.transferId, privacy: .public)")
        return ReceivedFile(meta: meta, url: publishedURL)
    }

    try? FileManager.default.removeItem(at: tempURL)
    try? FileManager.default.removeItem(at: metadataURL)
    try? FileManager.default.removeItem(at: sidecarURL)
    try sendJSONLine(
        TransferResult(type: "transfer_failed", transferId: meta.transferId, sha256: receivedHash, reason: "hash_mismatch"),
        connection: connection
    )
    throw HMTransError.protocolError("SHA-256 不一致。期望 \(meta.sha256)，实际 \(receivedHash)")
}

public func sha256Hex(for url: URL, control: TransferControl? = nil) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }

    var hasher = SHA256()
    while true {
        try control?.waitIfNeeded()
        let data = try handle.read(upToCount: defaultChunkSize) ?? Data()
        if data.isEmpty { break }
        hasher.update(data: data)
    }

    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

public func formatBytes(_ bytes: Int64) -> String {
    let units = ["B", "KB", "MB", "GB", "TB"]
    var value = Double(bytes)
    var index = 0
    while value >= 1024, index < units.count - 1 {
        value /= 1024
        index += 1
    }
    return "\(String(format: "%.2f", value)) \(units[index])"
}

func sendJSONLine<T: Encodable>(_ value: T, connection: BlockingNetworkConnection) throws {
    var data = try JSONEncoder().encode(value)
    data.append(0x0A)
    try connection.send(data)
}

func readJSONLine<T: Decodable>(connection: BlockingNetworkConnection) throws -> T {
    let line = try connection.readLine()
    guard let data = line.data(using: .utf8) else {
        throw HMTransError.protocolError("消息不是有效 UTF-8")
    }
    return try JSONDecoder().decode(T.self, from: data)
}

/// 带独立总时限的读取入口。保活探测不能沿用传输的默认超时，否则一次丢包就要等很久。
func readJSONLine<T: Decodable>(
    connection: BlockingNetworkConnection,
    totalTimeout: TimeInterval
) throws -> T {
    let line = try connection.readLine(totalTimeout: totalTimeout)
    guard let data = line.data(using: .utf8) else {
        throw HMTransError.protocolError("消息不是有效 UTF-8")
    }
    return try JSONDecoder().decode(T.self, from: data)
}

/// 计算一段内存数据的 SHA-256，供目录树清单校验使用。
func sha256Hex(for data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func streamFile(
    _ fileURL: URL,
    connection: BlockingNetworkConnection,
    fileSize: Int64,
    startingOffset: Int64,
    control: TransferControl?,
    onProgress: ProgressHandler?
) throws {
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }

    if startingOffset > 0 {
        try handle.seek(toOffset: UInt64(startingOffset))
    }

    var sent = startingOffset
    while true {
        try control?.waitIfNeeded()
        let data = try handle.read(upToCount: defaultChunkSize) ?? Data()
        if data.isEmpty { break }
        try control?.waitIfNeeded()
        try connection.send(data)
        sent += Int64(data.count)
        onProgress?(sent, fileSize)
    }
}

// MARK: - 防御性校验辅助

func isValidHMTransTransferId(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 128 else { return false }
    guard value.utf8.count <= 128 else { return false }
    for scalar in value.unicodeScalars {
        if scalar.value < 0x20 || scalar.value == 0x7F { return false }
    }
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
    return value.unicodeScalars.allSatisfy { allowed.contains($0) }
}

func isValidHMTransFileName(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 255 else { return false }
    guard !value.contains("\u{0000}") else { return false }
    if value.contains("/") || value.contains("\\") { return false }
    if value == "." || value == ".." { return false }
    for scalar in value.unicodeScalars {
        if scalar.value < 0x20 || scalar.value == 0x7F { return false }
    }
    return true
}

func isValidHMTransSHA256(_ value: String) -> Bool {
    guard value.count == 64 else { return false }
    for char in value.unicodeScalars {
        let v = char.value
        let isHex = (v >= 48 && v <= 57) || (v >= 65 && v <= 70) || (v >= 97 && v <= 102)
        if !isHex { return false }
    }
    return true
}
