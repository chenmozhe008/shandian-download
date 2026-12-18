import CryptoKit
import Foundation
import IOKit
import Security

/// Only references belong in preferences. The test runner never opens a real user's vault.
protocol SubtitleSecretVault {
    func put(_ value: String, account: String) throws
    func read(_ account: String) throws -> String
    func remove(_ account: String) throws
    func hasSilentSecret(_ account: String) -> Bool
}

extension SubtitleSecretVault {
    func hasSilentSecret(_ account: String) -> Bool { false }
}

/// 自签名应用每次更新后，macOS 登录钥匙串的「始终允许」会因二进制哈希变化失效并重复弹窗。
/// 本机私有加密文件（AES-GCM + 0600 权限）不依赖系统钥匙串弹窗；首次读取旧钥匙串密钥后会自动迁移进来。
private struct DeviceSubtitleVault: SubtitleSecretVault {
    enum Failure: Error { case inaccessible }
    private static let lock = NSLock()
    private static var fileURL: URL { EngineConfig.supportDir.appendingPathComponent("subtitle-secrets.bin") }

    private static func encryptionKey() -> SymmetricKey {
        let uuid: String = {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
            guard service != 0 else { return "" }
            defer { IOObjectRelease(service) }
            return (IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String) ?? ""
        }()
        let seed = "io.github.chenmozhe008.shandian.subtitles.v1|\(uuid)|\(NSUserName())"
        return SymmetricKey(data: SHA256.hash(data: Data(seed.utf8)))
    }

    private static func loadLocalMap() -> [String: String] {
        guard let raw = try? Data(contentsOf: fileURL), !raw.isEmpty,
              let box = try? AES.GCM.SealedBox(combined: raw),
              let plain = try? AES.GCM.open(box, using: encryptionKey()),
              let map = try? JSONDecoder().decode([String: String].self, from: plain) else { return [:] }
        return map
    }

    private static func saveLocalMap(_ map: [String: String]) throws {
        if map.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        let plain = try JSONEncoder().encode(map)
        let sealed = try AES.GCM.seal(plain, using: encryptionKey())
        guard let combined = sealed.combined else { throw Failure.inaccessible }
        try PrivateFile.write(combined, to: fileURL)
    }

    private func legacyQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "io.github.chenmozhe008.shandian.subtitles",
         kSecAttrAccount as String: account]
    }

    func hasSilentSecret(_ account: String) -> Bool {
        Self.lock.withLock {
            if let v = Self.loadLocalMap()[account], !v.isEmpty { return true }
            return false
        }
    }

    func put(_ value: String, account: String) throws {
        try Self.lock.withLock {
            var map = Self.loadLocalMap()
            map[account] = value
            try Self.saveLocalMap(map)
        }
    }

    func read(_ account: String) throws -> String {
        if let local = Self.lock.withLock({ Self.loadLocalMap()[account] }), !local.isEmpty {
            return local
        }
        // 兼容旧版存在系统钥匙串里的密钥：读出一次后自动迁移到本机加密文件，以后重装不再弹窗。
        var item = legacyQuery(account)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty else {
            throw Failure.inaccessible
        }
        try? put(value, account: account)
        return value
    }

    func remove(_ account: String) throws {
        try Self.lock.withLock {
            var map = Self.loadLocalMap()
            map.removeValue(forKey: account)
            try Self.saveLocalMap(map)
        }
        let status = SecItemDelete(legacyQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.inaccessible }
    }
}

final class SubtitleCredentialStore: @unchecked Sendable {
    static let live: SubtitleCredentialStore? = {
        guard Bundle.main.bundleURL.pathExtension == "app",
              Bundle.main.bundleIdentifier == "io.github.chenmozhe008.shandian",
              NSClassFromString("XCTestCase") == nil else { return nil }
        return SubtitleCredentialStore(defaults: .standard, vault: DeviceSubtitleVault())
    }()
    static let key = "subtitlePolishConfig"
    // While earlier builds still have plaintext, only write sanitized settings to a separate slot.
    static let preferencesKey = key + ".preferences"
    private enum Failure: Error { case mismatch, corrupt, writeFailed }
    enum Source { case typed(String), saved }
    private struct Access {
        let token = UUID()
        let endpoint: String
        let secret: String
    }
    private let defaults: UserDefaults
    private let vault: any SubtitleSecretVault
    private let metadata = NSLock()
    private let credentials = NSLock()
    // Never encode an Access. The queue holds an opaque token, not a key or a capability to open Keychain.
    private var sessions = [String: Access]()
    private var skipped = Set<String>()
    private var failed = Set<String>()
    private var corrupt = false

    init(defaults: UserDefaults, vault: any SubtitleSecretVault) {
        self.defaults = defaults
        self.vault = vault
    }

    private func decoded(_ key: String) throws -> SubtitlePolishConfig {
        guard let bytes = defaults.data(forKey: key) else { throw Failure.corrupt }
        return try JSONDecoder().decode(SubtitlePolishConfig.self, from: bytes)
    }

    private func stored() throws -> SubtitlePolishConfig {
        guard defaults.object(forKey: Self.key) != nil else { return .init() }
        var original = try decoded(Self.key)
        // Existing custom keys can only be used with the address that was selected when saved.
        if original.customKeyEndpoint == nil, original.provider == .custom,
           original.apiKeys["custom"] != nil || original.secureKeyRefs?["custom"] != nil {
            original.customKeyEndpoint = original.serviceEndpoint
        }
        guard original.containsLegacyKeys, defaults.object(forKey: Self.preferencesKey) != nil else { return original }
        var current = try decoded(Self.preferencesKey)
        current.apiKey = original.apiKey
        current.apiKeys = original.apiKeys
        current.secureKeyRefs = original.secureKeyRefs
        current.customKeyEndpoint = original.customKeyEndpoint
        return current
    }

    // Launch, menus, badges and enqueuing read metadata only. No probes or migrations.
    // 已迁移到本机加密文件的密钥不触发系统钥匙串弹窗，重启或更新后可静默恢复会话。
    func load() -> SubtitlePolishConfig {
        metadata.withLock {
            do {
                var value = try stored()
                value.legacyProviders = Set(value.apiKeys.compactMap { $0.value.isEmpty ? nil : $0.key })
                value.apiKey = ""
                value.apiKeys = [:]
                let id = value.provider.rawValue
                if value.aiEnabled, value.provider.needsAPIKey,
                   let endpoint = value.serviceEndpoint,
                   sessions[id] == nil,
                   !skipped.contains(value.consentScope),
                   (value.provider != .custom || value.customKeyEndpoint == endpoint),
                   let ref = try? reference(in: value, id: id),
                   vault.hasSilentSecret(ref),
                   let secret = try? vault.read(ref), !secret.isEmpty {
                    sessions[id] = Access(endpoint: endpoint, secret: secret)
                }
                value.sessionTokens = sessions.mapValues(\.token)
                if sessions["custom"]?.endpoint != value.serviceEndpoint { value.sessionTokens["custom"] = nil }
                value.sessionEndpoint = value.serviceEndpoint
                corrupt = false
                return value
            } catch {
                corrupt = true
                return .init()
            }
        }
    }

    private func commit(_ value: SubtitlePolishConfig, to key: String) throws {
        let bytes = try JSONEncoder().encode(value)
        let before = defaults.data(forKey: key)
        defaults.set(bytes, forKey: key)
        guard defaults.data(forKey: key) == bytes else {
            if let before { defaults.set(before, forKey: key) } else { defaults.removeObject(forKey: key) }
            throw Failure.writeFailed
        }
    }

    // A stale settings snapshot never replaces credentials. Ignore caller-supplied keys and refs.
    func save(_ desired: SubtitlePolishConfig) -> Bool {
        metadata.withLock {
            do {
                let old = try stored()
                var value = desired
                value.apiKey = ""
                value.apiKeys = [:]
                value.secureKeyRefs = old.containsLegacyKeys ? nil : old.secureKeyRefs
                value.customKeyEndpoint = old.containsLegacyKeys ? nil : old.customKeyEndpoint
                if value.provider == .custom, value.serviceEndpoint == nil { value.baseURL = "" }
                try commit(value, to: old.containsLegacyKeys ? Self.preferencesKey : Self.key)
                if old.aiEnabled && !value.aiEnabled { sessions.removeAll() }
                if old.provider == .custom, value.provider == .custom, old.serviceEndpoint != value.serviceEndpoint {
                    sessions["custom"] = nil
                }
                return true
            } catch {
                corrupt = true
                return false
            }
        }
    }

    private func reference(in value: SubtitlePolishConfig, id: String) throws -> String? {
        guard let ref = value.secureKeyRefs?[id] else { return nil }
        guard ref.hasPrefix(id + "."), UUID(uuidString: String(ref.dropFirst(id.count + 1))) != nil,
              value.secureKeyRefs?.values.filter({ $0 == ref }).count == 1 else { throw Failure.corrupt }
        return ref
    }

    func hasWarning(for config: SubtitlePolishConfig) -> Bool {
        metadata.withLock { corrupt || failed.contains(config.consentScope) }
    }

    /// Claims the prompt for a foreground user action only. Declining is remembered in RAM.
    func offerOnce(_ config: SubtitlePolishConfig, manual: Bool = false) -> Bool {
        guard config.canRequestKey && !config.isConfiguredForAI else { return false }
        return metadata.withLock { skipped.insert(config.consentScope).inserted || manual }
    }

    func skip(_ config: SubtitlePolishConfig) {
        metadata.withLock {
            let id = config.provider.rawValue
            if sessions[id]?.token == config.sessionToken { sessions[id] = nil }
            skipped.insert(config.consentScope)
            failed.remove(config.consentScope)
        }
    }

    /// Background work may only use the exact session it was submitted under.
    func sessionKey(_ config: SubtitlePolishConfig) -> String? {
        metadata.withLock {
            guard let session = sessions[config.provider.rawValue],
                  session.token == config.sessionToken, session.endpoint == config.serviceEndpoint else { return nil }
            return session.secret
        }
    }

    /// The only entry to stored credentials is a foreground button with a visible destination.
    func use(_ config: SubtitlePolishConfig, source: Source, remember: Bool = false) -> Bool {
        guard config.provider.needsAPIKey, let endpoint = config.serviceEndpoint else { return false }
        let id = config.provider.rawValue
        return credentials.withLock {
            do {
                let value = try metadata.withLock { try stored() }
                guard value.provider == config.provider, value.serviceEndpoint == endpoint, value.aiEnabled else {
                    throw Failure.mismatch
                }
                let secret: String
                switch source {
                case .typed(let entered):
                    secret = entered.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !secret.isEmpty, !secret.contains(where: \.isNewline) else { throw Failure.mismatch }
                    if remember {
                        guard config.provider != .custom || !config.hasStoredKey || config.canUseSavedKey else { throw Failure.mismatch }
                        try replaceLocked(config, with: secret, prior: reference(in: value, id: id))
                    }
                case .saved:
                    guard config.provider != .custom || value.customKeyEndpoint == endpoint else { throw Failure.mismatch }
                    if let ref = try reference(in: value, id: id) {
                        secret = try vault.read(ref)
                    } else {
                        // Never assign an unscoped key to any service.
                        guard let legacy = value.apiKeys[id], !legacy.isEmpty else { throw Failure.mismatch }
                        secret = legacy
                        if remember { try replaceLocked(config, with: legacy, prior: nil) }
                    }
                }
                guard !secret.isEmpty else { throw Failure.mismatch }
                try metadata.withLock {
                    let live = try stored()
                    guard live.provider == config.provider, live.serviceEndpoint == endpoint, live.aiEnabled else {
                        throw Failure.mismatch
                    }
                    sessions[id] = Access(endpoint: endpoint, secret: secret)
                    skipped.remove(config.consentScope)
                    failed.remove(config.consentScope)
                }
                return true
            } catch {
                metadata.withLock {
                    if sessions[id]?.token == config.sessionToken { sessions[id] = nil }
                    skipped.insert(config.consentScope)
                    failed.insert(config.consentScope)
                }
                return false
            }
        }
    }

    func forget(_ config: SubtitlePolishConfig) -> Bool {
        guard config.provider.needsAPIKey, config.canUseSavedKey else { return false }
        return credentials.withLock {
            do {
                let value = try metadata.withLock { try stored() }
                guard value.provider == config.provider, value.serviceEndpoint == config.serviceEndpoint else { throw Failure.mismatch }
                try replaceLocked(config, with: nil, prior: reference(in: value, id: config.provider.rawValue))
                metadata.withLock {
                    sessions[config.provider.rawValue] = nil
                    skipped.insert(config.consentScope)
                    failed.remove(config.consentScope)
                }
                return true
            } catch { return false }
        }
    }

    /// Stage and verify just this service. Never drop an old secret on denied access.
    private func replaceLocked(_ config: SubtitlePolishConfig, with secret: String?, prior: String?) throws {
        let id = config.provider.rawValue
        var staged: String?
        do {
            if let secret {
                let ref = id + "." + UUID().uuidString
                try vault.put(secret, account: ref)
                staged = ref
                guard try vault.read(ref) == secret else { throw Failure.mismatch }
            }
            try metadata.withLock {
                var next = try stored()
                guard next.provider == config.provider, next.serviceEndpoint == config.serviceEndpoint,
                      try reference(in: next, id: id) == prior else { throw Failure.mismatch }
                var refs = next.secureKeyRefs ?? [:]
                refs[id] = staged
                next.secureKeyRefs = refs.isEmpty ? nil : refs
                if config.provider == .custom { next.customKeyEndpoint = secret == nil ? nil : config.serviceEndpoint }
                next.apiKeys[id] = nil
                let before = defaults.data(forKey: Self.key)
                try commit(next, to: Self.key)
                do {
                    if let prior { try vault.remove(prior) }
                } catch {
                    if let before { defaults.set(before, forKey: Self.key) }
                    throw error
                }
                if !next.containsLegacyKeys { defaults.removeObject(forKey: Self.preferencesKey) }
            }
        } catch {
            if let staged { try? vault.remove(staged) }
            throw error
        }
    }
}

private extension SubtitlePolishConfig {
    var containsLegacyKeys: Bool { !apiKey.isEmpty || !apiKeys.isEmpty }
}
