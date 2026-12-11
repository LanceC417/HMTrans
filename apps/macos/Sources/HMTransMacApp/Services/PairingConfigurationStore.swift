import Foundation
import HMTransCore

struct LocalPairingIdentity: Sendable {
    let deviceID: String
    let fingerprint: String
}

/**
 将本机身份与配对关系保存在应用数据目录中。

 覆盖安装和正常升级不会改变该文件，因此已配对设备可以自动重连；清除
 `~/Library/Application Support/HMTrans` 后再次启动会生成全新的身份。
 */
enum PairingConfigurationStore {
    private struct Configuration: Codable {
        var schemaVersion: Int
        var deviceID: String
        var fingerprint: String
        var trustedDeviceIDs: Set<String>
        var trustedFingerprints: [String: String]
        var sharedSecrets: [String: String]?
        var securityVersions: [String: Int]?
    }

    /** 可变缓存只在同一个锁内访问；封装后避免把共享可变状态暴露为全局变量。 */
    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var cached: Configuration?
        /// 默认走系统钥匙串；测试可注入内存实现，绝不触碰真实钥匙串。
        var secretStore: any PairingSecretStore = KeychainPairingSecretStore()
    }

    private static let storage = Storage()
    private static let legacyTrustedIDsKey = "trustedDeviceIds.v3.deviceSnapshot"
    private static let legacyFingerprintsKey = "trustedDeviceFingerprints.v1"

    static func localIdentity() -> LocalPairingIdentity {
        storage.lock.withLock {
            let configuration = loadLocked()
            return LocalPairingIdentity(
                deviceID: configuration.deviceID,
                fingerprint: configuration.fingerprint
            )
        }
    }

    static func contains(_ deviceID: String?) -> Bool {
        guard let deviceID, !deviceID.isEmpty else { return false }
        return storage.lock.withLock {
            let configuration = loadLocked()
            return configuration.trustedDeviceIDs.contains(deviceID)
                && configuration.securityVersions?[deviceID] == hmTransSecurityVersion
                && storedSecretLocked(configuration, deviceID: deviceID) != nil
        }
    }

    /// 仅用于测试：注入内存密钥存储并清空缓存，避免测试读写真实钥匙串/配置。
    static func useSecretStoreForTesting(_ store: any PairingSecretStore) {
        storage.lock.withLock {
            storage.secretStore = store
            storage.cached = nil
        }
    }

    static func insert(
        _ deviceID: String?, fingerprint: String?, sharedSecret: String? = nil,
        securityVersion: Int = hmTransSecurityVersion
    ) {
        guard let deviceID, !deviceID.isEmpty else { return }
        storage.lock.withLock {
            var configuration = loadLocked()
            configuration.schemaVersion = 2
            configuration.trustedDeviceIDs.insert(deviceID)
            if let fingerprint, !fingerprint.isEmpty {
                configuration.trustedFingerprints[deviceID] = fingerprint
            }
            if let sharedSecret, sharedSecret.count == 64 {
                let normalized = sharedSecret.lowercased()
                var versions = configuration.securityVersions ?? [:]
                versions[deviceID] = securityVersion
                configuration.securityVersions = versions
                // 优先写入钥匙串；只有在钥匙串不可用时才回退到受限权限的 JSON。
                if storage.secretStore.store(secret: normalized, for: deviceID) {
                    configuration.sharedSecrets?.removeValue(forKey: deviceID)
                    if configuration.sharedSecrets?.isEmpty == true {
                        configuration.sharedSecrets = nil
                    }
                } else {
                    var secrets = configuration.sharedSecrets ?? [:]
                    secrets[deviceID] = normalized
                    configuration.sharedSecrets = secrets
                }
            }
            saveLocked(configuration)
        }
    }

    static func sharedSecret(for deviceID: String?) -> String? {
        guard let deviceID, !deviceID.isEmpty else { return nil }
        return storage.lock.withLock {
            let configuration = loadLocked()
            guard configuration.securityVersions?[deviceID] == hmTransSecurityVersion else { return nil }
            return storedSecretLocked(configuration, deviceID: deviceID)
        }
    }

    static func verifiedFingerprint(for deviceID: String) -> String? {
        storage.lock.withLock {
            let configuration = loadLocked()
            guard configuration.trustedDeviceIDs.contains(deviceID),
                  configuration.securityVersions?[deviceID] == hmTransSecurityVersion,
                  storedSecretLocked(configuration, deviceID: deviceID) != nil else { return nil }
            return configuration.trustedFingerprints[deviceID]
        }
    }

    static func matches(_ deviceID: String?, fingerprint: String?) -> Bool {
        guard let deviceID, !deviceID.isEmpty,
              let fingerprint, !fingerprint.isEmpty
        else { return false }
        return storage.lock.withLock {
            let configuration = loadLocked()
            return configuration.trustedDeviceIDs.contains(deviceID)
                && configuration.trustedFingerprints[deviceID] == fingerprint
                && configuration.securityVersions?[deviceID] == hmTransSecurityVersion
                && storedSecretLocked(configuration, deviceID: deviceID) != nil
        }
    }

    static func remove(_ deviceID: String?) {
        guard let deviceID, !deviceID.isEmpty else { return }
        storage.lock.withLock {
            var configuration = loadLocked()
            configuration.trustedDeviceIDs.remove(deviceID)
            configuration.trustedFingerprints.removeValue(forKey: deviceID)
            configuration.sharedSecrets?.removeValue(forKey: deviceID)
            configuration.securityVersions?.removeValue(forKey: deviceID)
            _ = storage.secretStore.removeSecret(for: deviceID)
            saveLocked(configuration)
        }
    }

    private static func loadLocked() -> Configuration {
        if let cached = storage.cached { return cached }
        if let data = try? Data(contentsOf: configurationURL),
           var decoded = try? JSONDecoder().decode(Configuration.self, from: data),
           !decoded.deviceID.isEmpty,
           !decoded.fingerprint.isEmpty {
            setPrivatePermissions(configurationURL, isDirectory: false)
            // 旧版本把长期密钥明文写在 JSON 里：加载时迁移到钥匙串。
            // 迁移失败的条目继续留在 0600 文件中，绝不因迁移而丢失合法配对。
            if let secrets = decoded.sharedSecrets, !secrets.isEmpty {
                let remaining = migratePairingSecrets(secrets, to: storage.secretStore)
                if remaining != secrets {
                    decoded.sharedSecrets = remaining.isEmpty ? nil : remaining
                    _ = saveLocked(decoded)
                    return decoded
                }
            }
            storage.cached = decoded
            return decoded
        }

        let defaults = UserDefaults.standard
        let legacyDeviceID = defaults.string(forKey: "deviceId")
        let legacyFingerprint = defaults.string(forKey: "identityFingerprint")
        let trustedIDs = Set(defaults.stringArray(forKey: legacyTrustedIDsKey) ?? [])
        let trustedFingerprints = defaults.dictionary(forKey: legacyFingerprintsKey) as? [String: String] ?? [:]
        let configuration = Configuration(
            schemaVersion: 1,
            deviceID: nonEmpty(legacyDeviceID) ?? "mac-\(UUID().uuidString)",
            fingerprint: nonEmpty(legacyFingerprint)
                ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            trustedDeviceIDs: trustedIDs,
            trustedFingerprints: trustedFingerprints,
            sharedSecrets: nil,
            securityVersions: nil
        )
        if saveLocked(configuration) {
            removeLegacyValues()
        }
        return configuration
    }

    /// 读取长期密钥：钥匙串优先，其次才是迁移未完成的受限 JSON。
    private static func storedSecretLocked(_ configuration: Configuration, deviceID: String) -> String? {
        if let keychainSecret = storage.secretStore.secret(for: deviceID), keychainSecret.count == 64 {
            return keychainSecret.lowercased()
        }
        if let fileSecret = configuration.sharedSecrets?[deviceID], fileSecret.count == 64 {
            return fileSecret.lowercased()
        }
        return nil
    }

    private static func setPrivatePermissions(_ url: URL, isDirectory: Bool) {
        try? FileManager.default.setAttributes(
            [.posixPermissions: isDirectory ? 0o700 : 0o600],
            ofItemAtPath: url.path
        )
    }

    @discardableResult
    private static func saveLocked(_ configuration: Configuration) -> Bool {
        do {
            let directory = configurationURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            setPrivatePermissions(directory, isDirectory: true)
            let data = try JSONEncoder().encode(configuration)
            try data.write(to: configurationURL, options: [.atomic])
            setPrivatePermissions(configurationURL, isDirectory: false)
            storage.cached = configuration
            return true
        } catch {
            // 写入失败时仍保留进程内状态，同时将原因写入系统日志，避免静默丢失配对。
            storage.cached = configuration
            NSLog("HMTrans pairing configuration write failed: %@", error.localizedDescription)
            return false
        }
    }

    private static func removeLegacyValues() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "deviceId")
        defaults.removeObject(forKey: "identityFingerprint")
        defaults.removeObject(forKey: legacyTrustedIDsKey)
        defaults.removeObject(forKey: legacyFingerprintsKey)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static var configurationURL: URL {
        let root = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return root
            .appendingPathComponent("HMTrans/Config", isDirectory: true)
            .appendingPathComponent("pairing.json", isDirectory: false)
    }
}
