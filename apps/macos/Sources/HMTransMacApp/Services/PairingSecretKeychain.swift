import Foundation
import Security

/// 长期配对密钥的存储抽象。Keychain 是默认实现；测试用内存实现注入，
/// 避免读写真实钥匙串。
protocol PairingSecretStore: Sendable {
    func secret(for deviceID: String) -> String?
    func store(secret: String, for deviceID: String) -> Bool
    func removeSecret(for deviceID: String) -> Bool
}

/// 把配对主密钥放进系统钥匙串，而不是明文 JSON。
/// 使用 AfterFirstUnlockThisDeviceOnly：仅本机可用、不随备份迁移到其他设备。
struct KeychainPairingSecretStore: PairingSecretStore {
    static let service = "com.hmtrans.pairing.secrets"

    func secret(for deviceID: String) -> String? {
        var query = baseQuery(deviceID: deviceID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func store(secret: String, for deviceID: String) -> Bool {
        guard let data = secret.data(using: .utf8) else { return false }
        let query = baseQuery(deviceID: deviceID)
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus != errSecItemNotFound {
            // 旧条目可能存在属性不兼容导致更新失败；先删除再重建，
            // 避免钥匙串里留下旧密钥覆盖新值。删除失败就交给调用方回退到限权文件。
            let deleteStatus = SecItemDelete(query as CFDictionary)
            guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else { return false }
        }
        var insert: [String: Any] = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        insert[kSecAttrSynchronizable as String] = false
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    func removeSecret(for deviceID: String) -> Bool {
        let status = SecItemDelete(baseQuery(deviceID: deviceID) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    private func baseQuery(deviceID: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: deviceID
        ]
    }
}

/// 测试与迁移失败回退用的内存实现。
final class InMemoryPairingSecretStore: PairingSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var secrets: [String: String]

    init(secrets: [String: String] = [:]) {
        self.secrets = secrets
    }

    func secret(for deviceID: String) -> String? {
        lock.withLock { secrets[deviceID] }
    }

    func store(secret: String, for deviceID: String) -> Bool {
        lock.withLock { secrets[deviceID] = secret }
        return true
    }

    func removeSecret(for deviceID: String) -> Bool {
        _ = lock.withLock { secrets.removeValue(forKey: deviceID) }
        return true
    }
}

/// 将旧版明文密钥迁移到钥匙串。
/// 返回迁移失败的条目，调用方继续保留在受限权限的 JSON 中，保证旧配对不丢。
func migratePairingSecrets(
    _ secrets: [String: String],
    to store: any PairingSecretStore
) -> [String: String] {
    var remaining: [String: String] = [:]
    for (deviceID, secret) in secrets {
        guard !deviceID.isEmpty, secret.count == 64 else {
            remaining[deviceID] = secret
            continue
        }
        let normalized = secret.lowercased()
        if let existing = store.secret(for: deviceID), existing.lowercased() == normalized {
            continue
        }
        if !store.store(secret: normalized, for: deviceID) {
            remaining[deviceID] = secret
        }
    }
    return remaining
}
