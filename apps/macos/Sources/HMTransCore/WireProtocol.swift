import Foundation

public enum HMTransError: Error, CustomStringConvertible, LocalizedError {
    case usage(String)
    case system(String)
    case protocolError(String)
    case rejected(String)
    case cancelled

    public var description: String {
        switch self {
        case .usage(let message), .system(let message), .protocolError(let message), .rejected(let message):
            return message
        case .cancelled:
            return "传输已取消"
        }
    }

    public var errorDescription: String? { description }
}

/// 界面命令与文件传输循环共享的线程安全用户控制器。
public final class TransferControl: @unchecked Sendable {
    private let condition = NSCondition()
    private var paused = false
    private var cancelled = false
    private var cancellationHandler: (@Sendable () -> Void)?

    public init() {}

    public var isPaused: Bool {
        condition.lock(); defer { condition.unlock() }
        return paused
    }

    public var isCancelled: Bool {
        condition.lock(); defer { condition.unlock() }
        return cancelled
    }

    public func pause() {
        condition.lock(); if !cancelled { paused = true }; condition.unlock()
    }

    public func resume() {
        condition.lock(); paused = false; condition.broadcast(); condition.unlock()
    }

    public func cancel() {
        let handler: (@Sendable () -> Void)?
        condition.lock()
        cancelled = true; paused = false; handler = cancellationHandler
        condition.broadcast(); condition.unlock()
        handler?()
    }

    func installCancellationHandler(_ handler: @escaping @Sendable () -> Void) {
        condition.lock()
        cancellationHandler = handler
        let cancelImmediately = cancelled
        condition.unlock()
        if cancelImmediately { handler() }
    }

    func waitIfNeeded() throws {
        condition.lock()
        while paused && !cancelled { condition.wait() }
        let shouldCancel = cancelled
        condition.unlock()
        if shouldCancel { throw HMTransError.cancelled }
    }
}

/// 已部署的 0.2 线协议元数据。JSON 使用换行分隔，只有接收端返回 ReceiveDecision 后才发送文件字节。
public struct FileMeta: Codable, Sendable {
    public let type: String
    public let app: String
    public let version: String
    public let transferId: String
    public let senderDeviceId: String?
    public let senderName: String?
    public let senderPlatform: String?
    public let fileName: String
    public let fileSize: Int64
    public let sha256: String
    public let chunkSize: Int
    public let totalChunks: Int
    public let resumeSupported: Bool?
    public let sourceKind: String?
    public let payloadKind: String?
    public let sourceName: String?
    public let sourceSize: Int64?
    public let sourceFileCount: Int?
    public let senderFingerprint: String?
    public let authenticationVersion: Int?
    public let authenticationId: String?
    public let issuedAt: Int64?
    public let signature: String?
    /// 目录树清单的字节数与条目数。仅 payloadKind == "tree" 时出现。
    /// 故意不纳入 canonicalAuthenticationText：旧版本计算认证文本时不包含这两个字段，
    /// 一旦加入就会让新版本发往旧版本的普通文件传输签名校验失败。
    public let manifestSize: Int64?
    public let entryCount: Int?
    /// 目录树协议版本：1 = 清单内带哈希（tree-v1），2 = 结构清单 + 哈希尾帧（tree-v2）。
    /// 与 manifestSize/entryCount 一样不参与认证文本，避免破坏旧版本互验。
    public let treeVersion: Int?
    /// 发送端请求内容级去重（仅当接收端广播了 tree-dedup-v1 能力）。
    /// 与 treeVersion 一样不参与认证文本；去重只影响「跳过发送」，不影响内容校验。
    public let dedupe: Bool?

    public init(
        type: String = "file_meta", app: String = "HMTrans", version: String = hmTransProtocolVersion,
        transferId: String, senderDeviceId: String? = nil, senderName: String? = nil,
        senderPlatform: String? = nil, fileName: String, fileSize: Int64, sha256: String,
        chunkSize: Int = defaultChunkSize, totalChunks: Int, resumeSupported: Bool? = true,
        sourceKind: String? = "file", payloadKind: String? = "file", sourceName: String? = nil,
        sourceSize: Int64? = nil, sourceFileCount: Int? = nil, senderFingerprint: String? = nil,
        authenticationVersion: Int? = nil, authenticationId: String? = nil,
        issuedAt: Int64? = nil, signature: String? = nil,
        manifestSize: Int64? = nil, entryCount: Int? = nil, treeVersion: Int? = nil,
        dedupe: Bool? = nil
    ) {
        self.type = type; self.app = app; self.version = version; self.transferId = transferId
        self.senderDeviceId = senderDeviceId; self.senderName = senderName; self.senderPlatform = senderPlatform
        self.fileName = fileName; self.fileSize = fileSize; self.sha256 = sha256
        self.chunkSize = chunkSize; self.totalChunks = totalChunks; self.resumeSupported = resumeSupported
        self.sourceKind = sourceKind; self.payloadKind = payloadKind; self.sourceName = sourceName
        self.sourceSize = sourceSize; self.sourceFileCount = sourceFileCount
        self.senderFingerprint = senderFingerprint
        self.authenticationVersion = authenticationVersion; self.authenticationId = authenticationId
        self.issuedAt = issuedAt; self.signature = signature
        self.manifestSize = manifestSize; self.entryCount = entryCount; self.treeVersion = treeVersion
        self.dedupe = dedupe
    }

    public var canonicalAuthenticationText: String {
        canonicalFields([
            type, app, version, transferId, senderDeviceId ?? "", senderFingerprint ?? "",
            senderName ?? "", senderPlatform ?? "", fileName, String(fileSize), sha256,
            String(chunkSize), String(totalChunks), String(resumeSupported ?? false),
            sourceKind ?? "", payloadKind ?? "", sourceName ?? "", String(sourceSize ?? -1),
            String(sourceFileCount ?? -1), String(authenticationVersion ?? 0),
            authenticationId ?? "", String(issuedAt ?? 0)
        ])
    }
}

public struct ReceiveDecision: Codable, Sendable {
    public let type: String
    public let accepted: Bool
    public let reason: String?
    public let resumeOffset: Int64?

    public init(type: String = "receive_decision", accepted: Bool, reason: String?, resumeOffset: Int64? = nil) {
        self.type = type; self.accepted = accepted; self.reason = reason; self.resumeOffset = resumeOffset
    }
}

public struct PairingRequest: Codable, Sendable {
    public let type: String
    public let app: String
    public let version: String
    public let requesterDeviceId: String
    public let requesterName: String
    public let requesterPlatform: String
    public let requesterSystemVersion: String
    public let requesterIP: String
    public let requesterPort: UInt16
    public let requesterFingerprint: String
    public let targetDeviceId: String
    public let targetFingerprint: String
    public let requestId: String
    /// X.509 SubjectPublicKeyInfo DER 的 Base64；只包含本次握手的 X25519 临时公钥。
    public let requesterPublicKey: String
    public let securityVersion: Int

    public init(
        type: String = "pairing_request", app: String = "HMTrans", version: String = hmTransProtocolVersion,
        requesterDeviceId: String, requesterName: String, requesterPlatform: String,
        requesterSystemVersion: String, requesterIP: String, requesterPort: UInt16,
        requesterFingerprint: String, targetDeviceId: String, targetFingerprint: String,
        requestId: String, requesterPublicKey: String, securityVersion: Int = hmTransSecurityVersion
    ) {
        self.type = type; self.app = app; self.version = version; self.requesterDeviceId = requesterDeviceId
        self.requesterName = requesterName; self.requesterPlatform = requesterPlatform
        self.requesterSystemVersion = requesterSystemVersion; self.requesterIP = requesterIP
        self.requesterPort = requesterPort; self.requesterFingerprint = requesterFingerprint
        self.targetDeviceId = targetDeviceId; self.targetFingerprint = targetFingerprint
        self.requestId = requestId; self.requesterPublicKey = requesterPublicKey
        self.securityVersion = securityVersion
    }

    func authenticationTranscript(responderPublicKey: String) -> String {
        [
            "HMTrans-pairing-v1", requestId, requesterDeviceId, requesterFingerprint,
            targetDeviceId, targetFingerprint, requesterPublicKey, responderPublicKey
        ].joined(separator: "|")
    }
}

public struct PairingChallenge: Codable, Sendable {
    public let type: String
    public let accepted: Bool
    public let requestId: String
    public let responderPublicKey: String
    public let proof: String
    public let securityVersion: Int
    public let reason: String?
    /// 挑战签发与过期时刻（毫秒）。旧版本不发送这两个字段，因此保持可选以兼容旧对端；
    /// 新版本收到过期挑战必须在派生密钥前拒绝，避免无限重放的短期挑战。
    public let issuedAt: Int64?
    public let expiresAt: Int64?

    public init(
        type: String = "pairing_challenge", accepted: Bool, requestId: String,
        responderPublicKey: String = "", proof: String = "",
        securityVersion: Int = hmTransSecurityVersion, reason: String? = nil,
        issuedAt: Int64? = nil, expiresAt: Int64? = nil
    ) {
        self.type = type; self.accepted = accepted; self.requestId = requestId
        self.responderPublicKey = responderPublicKey; self.proof = proof
        self.securityVersion = securityVersion; self.reason = reason
        self.issuedAt = issuedAt; self.expiresAt = expiresAt
    }

    /// 在无法确认签发时间时按兼容旧端处理：只有两端都声明 TTL 后才强制过期。
    public func isExpired(now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return Int64(now.timeIntervalSince1970 * 1_000) > expiresAt
    }
}

public struct PairingConfirmation: Codable, Sendable {
    public let type: String
    public let requestId: String
    public let proof: String

    public init(type: String = "pairing_confirmation", requestId: String, proof: String) {
        self.type = type; self.requestId = requestId; self.proof = proof
    }
}

public struct PairingResponse: Codable, Sendable {
    public let type: String
    public let accepted: Bool
    public let reason: String?
    public let securityVersion: Int

    public init(
        type: String = "pairing_response", accepted: Bool, reason: String? = nil,
        securityVersion: Int = hmTransSecurityVersion
    ) {
        self.type = type; self.accepted = accepted; self.reason = reason
        self.securityVersion = securityVersion
    }
}

/// 已配对设备发送的主动解除配对控制帧。接收端必须先校验稳定设备 ID 和身份指纹。
public struct UnpairRequest: Codable, Sendable {
    public let type: String
    public let app: String
    public let version: String
    public let requesterDeviceId: String
    public let requesterFingerprint: String
    public let targetDeviceId: String
    public let requestId: String
    public let issuedAt: Int64
    public let signature: String

    public init(
        type: String = "unpair_request", app: String = "HMTrans", version: String = hmTransProtocolVersion,
        requesterDeviceId: String, requesterFingerprint: String, targetDeviceId: String,
        requestId: String, issuedAt: Int64, signature: String
    ) {
        self.type = type
        self.app = app
        self.version = version
        self.requesterDeviceId = requesterDeviceId
        self.requesterFingerprint = requesterFingerprint
        self.targetDeviceId = targetDeviceId
        self.requestId = requestId
        self.issuedAt = issuedAt
        self.signature = signature
    }

    public var canonicalAuthenticationText: String {
        canonicalFields([
            type, app, version, requesterDeviceId, requesterFingerprint,
            targetDeviceId, requestId, String(issuedAt)
        ])
    }
}

/// Authenticated heartbeat on a persistent peer TCP connection.
public let hmTransLinkWatchCapability = "link-watch-v1"

public struct LinkWatchFrame: Codable, Sendable {
    public let type: String
    public let requesterDeviceId: String
    public let targetDeviceId: String
    public let requestId: String
    public let issuedAt: Int64
    public let signature: String

    public init(type: String, requesterDeviceId: String, targetDeviceId: String, requestId: String,
                issuedAt: Int64, sharedSecret: String) throws {
        self.type = type
        self.requesterDeviceId = requesterDeviceId
        self.targetDeviceId = targetDeviceId
        self.requestId = requestId
        self.issuedAt = issuedAt
        self.signature = try hmTransAuthenticationCode(
            sharedSecret: sharedSecret, purpose: hmTransLinkWatchCapability,
            canonicalText: Self.canonical(type, requesterDeviceId, targetDeviceId, requestId, issuedAt)
        )
    }

    public func isAuthentic(using secret: String) -> Bool {
        guard !requesterDeviceId.isEmpty, requesterDeviceId.utf8.count <= 128,
              !targetDeviceId.isEmpty, targetDeviceId.utf8.count <= 128,
              !requestId.isEmpty, requestId.utf8.count <= 80, signature.count == 64,
              abs(Double(issuedAt) - Date().timeIntervalSince1970 * 1000) <= 15_000,
              let expected = try? hmTransAuthenticationCode(
                sharedSecret: secret, purpose: hmTransLinkWatchCapability,
                canonicalText: Self.canonical(type, requesterDeviceId, targetDeviceId, requestId, issuedAt)
              ) else { return false }
        return hmTransSecureHexEquals(signature, expected)
    }

    private static func canonical(_ type: String, _ requester: String, _ target: String,
                                  _ id: String, _ issuedAt: Int64) -> String {
        canonicalFields([type, requester, target, id, String(issuedAt)])
    }
}

public struct UnpairResponse: Codable, Sendable {
    public let type: String
    public let accepted: Bool
    public let reason: String?

    public init(type: String = "unpair_response", accepted: Bool, reason: String? = nil) {
        self.type = type
        self.accepted = accepted
        self.reason = reason
    }
}

public struct TransferResult: Codable, Sendable {
    public let type: String
    public let transferId: String
    public let sha256: String?
    public let reason: String?

    public init(type: String, transferId: String, sha256: String?, reason: String?) {
        self.type = type; self.transferId = transferId; self.sha256 = sha256; self.reason = reason
    }
}

public struct TransferAck: Codable, Sendable {
    public let type: String
    public let transferId: String

    public init(type: String = "transfer_ack", transferId: String) {
        self.type = type; self.transferId = transferId
    }
}

/// 连接保活探测帧。
///
/// 连接状态不能只依赖 UDP：广播与单播在手机 VPN、系统省电策略和弱网下都会间歇性丢失，
/// 而 TCP 才是传输真正使用的通道。用一条独立 TCP 探测确认「对端接收服务此刻可达」，
/// 才能让两端对连接状态得出同一个结论。
public struct LinkPing: Codable, Sendable {
    public let type: String
    public let app: String
    public let version: String
    public let requesterDeviceId: String
    public let targetDeviceId: String
    public let requestId: String
    public let issuedAt: Int64

    public init(
        type: String = "link_ping",
        app: String = "HMTrans",
        version: String = hmTransProtocolVersion,
        requesterDeviceId: String,
        targetDeviceId: String,
        requestId: String,
        issuedAt: Int64
    ) {
        self.type = type; self.app = app; self.version = version
        self.requesterDeviceId = requesterDeviceId; self.targetDeviceId = targetDeviceId
        self.requestId = requestId; self.issuedAt = issuedAt
    }
}

public struct LinkPong: Codable, Sendable {
    public let type: String
    public let app: String
    public let version: String
    public let responderDeviceId: String
    public let targetDeviceId: String
    public let requestId: String
    public let issuedAt: Int64

    public init(
        type: String = "link_pong",
        app: String = "HMTrans",
        version: String = hmTransProtocolVersion,
        responderDeviceId: String,
        targetDeviceId: String,
        requestId: String,
        issuedAt: Int64
    ) {
        self.type = type; self.app = app; self.version = version
        self.responderDeviceId = responderDeviceId; self.targetDeviceId = targetDeviceId
        self.requestId = requestId; self.issuedAt = issuedAt
    }
}

public struct ReceivedFile: Sendable {
    public let meta: FileMeta
    public let url: URL
}

/// 接收方对入站文件/目录的显式决定。拒绝时必须携带稳定的原因码，
/// 发送端才能区分「用户拒绝」「超时」「大小超限」「未信任设备」等情况。
public enum ReceiveAuthorization: Sendable {
    case accept
    case reject(reason: String)
}

/// 配对审核结果。接收方默认不建立信任，只有明确 allow 才继续握手。
public enum PairingRequestDecision: Sendable {
    case authorize(PairingAuthorization)
    case reject(reason: String)
}

/// 将接收连接错误绑定到线上任务 ID，避免并发接收时把错误归到另一台设备的任务。
public struct ReceiveConnectionError: LocalizedError, CustomStringConvertible, Sendable {
    public let transferID: String
    public let underlyingDescription: String

    public init(transferID: String, underlyingDescription: String) {
        self.transferID = transferID
        self.underlyingDescription = underlyingDescription
    }

    public var errorDescription: String? { underlyingDescription }
    public var description: String { underlyingDescription }
}

public typealias ProgressHandler = @Sendable (_ current: Int64, _ total: Int64) -> Void
public typealias ReceiveProgressHandler = @Sendable (_ meta: FileMeta, _ current: Int64, _ total: Int64) -> Void
public typealias ReceiveDecisionHandler = @Sendable (_ meta: FileMeta) -> ReceiveAuthorization
public typealias PairingRequestHandler = @Sendable (_ request: PairingRequest) -> PairingRequestDecision?
public typealias UnpairRequestHandler = @Sendable (_ request: UnpairRequest) -> Bool
public typealias ReceiveCompletionHandler = @Sendable (_ result: Result<ReceivedFile?, Error>) -> Void

private func canonicalFields(_ fields: [String]) -> String {
    fields.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
}
