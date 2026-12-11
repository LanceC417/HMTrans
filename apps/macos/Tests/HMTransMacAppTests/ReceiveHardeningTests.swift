import Foundation
import HMTransCore
import Testing
@testable import HMTransMacApp

private let emptyFileSHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

private func makeHardeningMeta(
    fileName: String = "synthetic.bin",
    fileSize: Int64 = 1024,
    sha256: String = String(repeating: "a", count: 64),
    chunkSize: Int = 1_048_576,
    totalChunks: Int = 1,
    payloadKind: String = "file",
    senderId: String = "synthetic-device-" + UUID().uuidString,
    fingerprint: String = String(repeating: "b", count: 32)
) -> FileMeta {
    FileMeta(
        transferId: UUID().uuidString.lowercased(),
        senderDeviceId: senderId,
        senderName: "SyntheticDevice",
        senderPlatform: "macOS synthetic",
        fileName: fileName,
        fileSize: fileSize,
        sha256: sha256,
        chunkSize: chunkSize,
        totalChunks: totalChunks,
        resumeSupported: true,
        sourceKind: "file",
        payloadKind: payloadKind,
        sourceName: fileName,
        sourceSize: fileSize,
        sourceFileCount: 1,
        senderFingerprint: fingerprint,
        authenticationVersion: hmTransSecurityVersion,
        authenticationId: UUID().uuidString.lowercased(),
        issuedAt: Int64(Date().timeIntervalSince1970 * 1_000),
        signature: String(repeating: "c", count: 64)
    )
}

private func isHardeningRejected(_ authorization: ReceiveAuthorization) -> Bool {
    if case .reject = authorization { return true }
    return false
}

private func rejectionReason(_ authorization: ReceiveAuthorization) -> String? {
    if case .reject(let reason) = authorization { return reason }
    return nil
}

private final class FailingPairingSecretStore: PairingSecretStore, @unchecked Sendable {
    func secret(for deviceID: String) -> String? { nil }
    func store(secret: String, for deviceID: String) -> Bool { false }
    func removeSecret(for deviceID: String) -> Bool { false }
}

@Test("0 字节文件在合法签名与已配对设备下可被接收")
func zeroByteFileIsAcceptedWhenTrusted() throws {
    let secret = String(repeating: "d", count: 64)
    let deviceId = "synthetic-zero-" + UUID().uuidString
    let fingerprint = String(repeating: "e", count: 32)
    TrustedDevicesStore.insert(
        deviceId, fingerprint: fingerprint, sharedSecret: secret, securityVersion: hmTransSecurityVersion
    )
    defer { TrustedDevicesStore.remove(deviceId) }

    let unsigned = makeHardeningMeta(
        fileName: "empty.txt",
        fileSize: 0,
        sha256: emptyFileSHA256,
        chunkSize: 1_048_576,
        totalChunks: 0,
        senderId: deviceId,
        fingerprint: fingerprint
    )
    let signed = try authenticatedFileMeta(unsigned, sharedSecret: secret)
    if case .accept = confirmIncomingFile(signed) {
        // 通过：旧实现把 totalChunks > 0 当作硬条件，会直接拒绝 0 字节文件。
    } else {
        Issue.record("0 字节合法载荷应被接收，实际被拒绝")
    }
}

@Test("普通文件超过 50 GiB 时给出准确上限与大小，目录树载荷单独按 512 GiB 限制")
func fileSizeLimitsAreReportedAccurately() {
    let overSingle = makeHardeningMeta(
        fileSize: hmTransMaxSingleFileBytes + 1,
        totalChunks: 10_000_000
    )
    let reason = rejectionReason(confirmIncomingFile(overSingle)) ?? ""
    #expect(reason.contains("file_too_large"))
    #expect(reason.contains("limit=\(hmTransMaxSingleFileBytes)"))
    #expect(reason.contains("size=\(hmTransMaxSingleFileBytes + 1)"))

    let exactlySingle = makeHardeningMeta(
        fileSize: hmTransMaxSingleFileBytes,
        totalChunks: 10_000_000
    )
    #expect(!(rejectionReason(confirmIncomingFile(exactlySingle)) ?? "").contains("file_too_large"))

    let overTree = makeHardeningMeta(
        fileSize: maxTreeTotalBytes + 1,
        totalChunks: 10_000_000,
        payloadKind: "tree"
    )
    let treeReason = rejectionReason(confirmIncomingFile(overTree)) ?? ""
    #expect(treeReason.contains("file_too_large"))
    #expect(treeReason.contains("limit=\(maxTreeTotalBytes)"))
}

@Test("未配对设备发送的文件明确返回 sender_not_trusted")
func untrustedSenderIsRejectedWithReason() {
    let meta = makeHardeningMeta(
        fileName: "untrusted.txt",
        senderId: "untrusted-" + UUID().uuidString,
        fingerprint: String(repeating: "f", count: 32)
    )
    #expect(rejectionReason(confirmIncomingFile(meta)) == "sender_not_trusted")
}

@Test("弹窗超时为 0 时按拒绝/超时处理，不会默认放行")
@MainActor
func promptsWithZeroTimeoutFailClosed() {
    let meta = makeHardeningMeta()
    #expect(promptForIncomingFile(meta, timeout: 0) == .timedOut)

    let request = PairingRequest(
        requesterDeviceId: "synthetic-requester",
        requesterName: "Synthetic Requester",
        requesterPlatform: "HarmonyOS",
        requesterSystemVersion: "5.0",
        requesterIP: "127.0.0.1",
        requesterPort: 51_888,
        requesterFingerprint: String(repeating: "a", count: 32),
        targetDeviceId: "synthetic-target",
        targetFingerprint: String(repeating: "b", count: 32),
        requestId: UUID().uuidString.lowercased(),
        requesterPublicKey: ""
    )
    #expect(promptForPairingConfirmation(request, timeout: 0) == .timedOut)
}

@Test("旧明文配对密钥迁移到钥匙串，失败时保留明文保证旧配对不丢")
func pairingSecretMigrationKeepsLegacyPairings() {
    let store = InMemoryPairingSecretStore()
    let fullSecret = String(repeating: "a", count: 64)
    let secrets = [
        "device-migrated": fullSecret,
        "device-invalid": "short-secret"
    ]
    let remaining = migratePairingSecrets(secrets, to: store)
    #expect(store.secret(for: "device-migrated")?.lowercased() == fullSecret.lowercased())
    #expect(remaining["device-migrated"] == nil)
    #expect(remaining["device-invalid"] == "short-secret")

    let failing = FailingPairingSecretStore()
    let remainingOnFailure = migratePairingSecrets(secrets, to: failing)
    #expect(remainingOnFailure["device-migrated"] == fullSecret)
    #expect(remainingOnFailure["device-invalid"] == "short-secret")
}

@Test("迁移时钥匙串已有相同密钥视为成功，不重复写入也不丢失")
func pairingSecretMigrationIsIdempotent() {
    let existing = String(repeating: "c", count: 64)
    let store = InMemoryPairingSecretStore(secrets: ["device-existing": existing])
    let remaining = migratePairingSecrets(["device-existing": existing], to: store)
    #expect(remaining.isEmpty)
    #expect(store.secret(for: "device-existing") == existing)
}
