import Foundation
import ChatOSLegacyKeychain
import LocalAuthentication
import Security

public enum KeychainLegacyItemPolicy: Sendable {
    case all
    case none
    case accountPrefix(String)

    fileprivate func allows(_ account: String) -> Bool {
        switch self {
        case .all: true
        case .none: false
        case let .accountPrefix(prefix): account.hasPrefix(prefix)
        }
    }
}

private struct KeychainVault: Codable, Sendable {
    static let currentVersion = 1

    var version = currentVersion
    var entries: [String: Data] = [:]
}

private final class KeychainVaultCache: @unchecked Sendable {
    let lock = NSLock()
    var vaults: [String: KeychainVault] = [:]

    func withLock<T>(_ operation: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try operation()
    }
}

public struct KeychainSecretStore: Sendable {
    public static let chatOSVaultService = "com.chatos.swift-client.secure-vault-v2"
    static let legacyChatOSVaultService = "com.chatos.swift-client.secure-vault"

    private static let vaultAccount = "credential-vault-v1"
    private static let maximumEntryBytes = 64 * 1_024
    private static let maximumVaultBytes = 2 * 1_024 * 1_024
    private static let maximumVaultEntries = 4_096
    private static let authenticationUIQueryKey = "u_AuthUI"
    private static let authenticationUIFailValue = "u_AuthUIF"
    private static let genericPasswordItemClass = SecItemClass(rawValue: 0x67656e70)!
    private static let serviceAttributeTag: UInt32 = 0x73766365
    private static let accountAttributeTag: UInt32 = 0x61636374
    private static let cache = KeychainVaultCache()

    private let service: String
    private let vaultService: String
    private let fallbackVaultService: String?
    private let legacyItemPolicy: KeychainLegacyItemPolicy

    public init(
        service: String,
        vaultService: String? = nil,
        legacyItemPolicy: KeychainLegacyItemPolicy = .all
    ) {
        self.service = service
        self.vaultService = vaultService ?? service
        self.fallbackVaultService = self.vaultService == Self.chatOSVaultService
            ? Self.legacyChatOSVaultService
            : nil
        self.legacyItemPolicy = legacyItemPolicy
    }

    public func load(account: String, migrateLegacy: Bool = true) throws -> Data? {
        try Self.cache.withLock {
            var vault = try loadVaultLocked()
            let key = try vaultKey(account: account)
            if let stored = vault.entries[key] { return stored }
            guard migrateLegacy,
                  legacyItemPolicy.allows(account),
                  let legacy = try loadLegacy(account: account) else { return nil }
            guard legacy.count <= Self.maximumEntryBytes else {
                throw KeychainSecretStoreError(status: errSecDataTooLarge)
            }
            vault.entries[key] = legacy
            try saveVaultLocked(vault)
            return legacy
        }
    }

    public func save(_ data: Data, account: String) throws {
        guard data.count <= Self.maximumEntryBytes else {
            throw KeychainSecretStoreError(status: errSecDataTooLarge)
        }
        try Self.cache.withLock {
            var vault = try loadVaultLocked()
            vault.entries[try vaultKey(account: account)] = data
            try saveVaultLocked(vault)
        }
    }

    /// Restores a pre-vault item even when a replacement was already written to the vault.
    public func restoreLegacyItem(account: String) throws -> Data? {
        try Self.cache.withLock {
            guard legacyItemPolicy.allows(account),
                  let legacy = try loadLegacy(account: account) else { return nil }
            guard legacy.count <= Self.maximumEntryBytes else {
                throw KeychainSecretStoreError(status: errSecDataTooLarge)
            }
            var vault = try loadVaultLocked()
            vault.entries[try vaultKey(account: account)] = legacy
            try saveVaultLocked(vault)
            try Self.ensureDefaultKeychainAvailable(requiresWriteAccess: true)
            let status = SecItemDelete(nonInteractiveLegacyQuery(account: account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainSecretStoreError(status: status)
            }
            return legacy
        }
    }

    public func delete(account: String) throws {
        try Self.cache.withLock {
            try Self.ensureDefaultKeychainAvailable(requiresWriteAccess: true)
            var vault = try loadVaultLocked()
            if vault.entries.removeValue(forKey: try vaultKey(account: account)) != nil {
                try saveVaultLocked(vault)
            }
            guard legacyItemPolicy.allows(account) else { return }
            let status = SecItemDelete(nonInteractiveLegacyQuery(account: account) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw KeychainSecretStoreError(status: status)
            }
        }
    }

    private func loadVaultLocked() throws -> KeychainVault {
        if let cached = Self.cache.vaults[vaultService] { return cached }
        try Self.ensureDefaultKeychainAvailable(requiresWriteAccess: false)
        if let data = try loadVaultData(service: vaultService) {
            let vault = try decodeVault(data)
            Self.cache.vaults[vaultService] = vault
            return vault
        }
        if let fallbackVaultService,
           let data = try loadVaultData(service: fallbackVaultService) {
            let vault = try decodeVault(data)
            try saveVaultLocked(vault)
            return vault
        }
        let vault = KeychainVault()
        Self.cache.vaults[vaultService] = vault
        return vault
    }

    private func loadVaultData(service: String) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(Self.nonInteractiveSelector(
            service: service,
            account: Self.vaultAccount
        ).merging([
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]) { _, value in value } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainSecretStoreError(status: status)
        }
        return data
    }

    private func decodeVault(_ data: Data) throws -> KeychainVault {
        guard data.count <= Self.maximumVaultBytes,
              let vault = try? JSONDecoder().decode(KeychainVault.self, from: data),
              vault.version == KeychainVault.currentVersion,
              vault.entries.count <= Self.maximumVaultEntries,
              vault.entries.values.allSatisfy({ $0.count <= Self.maximumEntryBytes }) else {
            throw KeychainSecretStoreError(status: errSecDecode)
        }
        return vault
    }

    private func saveVaultLocked(_ vault: KeychainVault) throws {
        try Self.ensureDefaultKeychainAvailable(requiresWriteAccess: true)
        guard vault.entries.count <= Self.maximumVaultEntries,
              vault.entries.values.allSatisfy({ $0.count <= Self.maximumEntryBytes }),
              let data = try? JSONEncoder().encode(vault),
              data.count <= Self.maximumVaultBytes else {
            throw KeychainSecretStoreError(status: errSecDataTooLarge)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: vaultService,
            kSecAttrAccount as String: Self.vaultAccount,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(
            query.merging(Self.nonInteractiveAuthentication) { _, value in value } as CFDictionary,
            attributes as CFDictionary
        )
        if status == errSecItemNotFound {
            status = Self.addVaultItem(data, service: vaultService)
        }
        guard status == errSecSuccess else {
            throw KeychainSecretStoreError(status: status)
        }
        Self.cache.vaults[vaultService] = vault
    }

    private func loadLegacy(account: String) throws -> Data? {
        try Self.ensureDefaultKeychainAvailable(requiresWriteAccess: false)
        var result: CFTypeRef?
        let status = SecItemCopyMatching(
            nonInteractiveLegacyQuery(account: account).merging([
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]) { _, value in value } as CFDictionary,
            &result
        )
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainSecretStoreError(status: status)
        }
        return data
    }

    private func legacyQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private func nonInteractiveLegacyQuery(account: String) -> [String: Any] {
        legacyQuery(account: account).merging(Self.nonInteractiveAuthentication) { _, value in value }
    }

    static func nonInteractiveSelector(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ].merging(nonInteractiveAuthentication) { _, value in value }
    }

    private static var nonInteractiveAuthentication: [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return [
            kSecUseAuthenticationContext as String: context,
            // Legacy login-keychain ACLs can ignore LAContext.interactionNotAllowed.
            authenticationUIQueryKey: authenticationUIFailValue,
        ]
    }

    static func keychainAccessError(
        status: SecKeychainStatus,
        requiresWriteAccess: Bool
    ) -> OSStatus? {
        guard status & SecKeychainStatus(kSecUnlockStateStatus) != 0 else {
            return errSecInteractionNotAllowed
        }
        let permission = requiresWriteAccess ? kSecWritePermStatus : kSecReadPermStatus
        guard status & SecKeychainStatus(permission) != 0 else { return errSecReadOnly }
        return nil
    }

    private static func ensureDefaultKeychainAvailable(requiresWriteAccess: Bool) throws {
        var keychain: SecKeychain?
        let copyStatus = chatos_sec_keychain_copy_default(&keychain)
        guard copyStatus == errSecSuccess, let keychain else {
            throw KeychainSecretStoreError(status: copyStatus)
        }
        var status: SecKeychainStatus = 0
        let statusResult = chatos_sec_keychain_get_status(keychain, &status)
        guard statusResult == errSecSuccess else {
            throw KeychainSecretStoreError(status: statusResult)
        }
        if let error = keychainAccessError(
            status: status,
            requiresWriteAccess: requiresWriteAccess
        ) {
            throw KeychainSecretStoreError(status: error)
        }
    }

    static func addVaultItem(
        _ data: Data,
        service: String,
        keychain: SecKeychain? = nil,
        createdItem: ((SecKeychainItem) -> Void)? = nil
    ) -> OSStatus {
        // SecItemAdd gives locally signed builds a changing cdhash ACL; an explicit
        // trusted-application ACL remains valid when the same application is rebuilt.
        var trustedApplication: SecTrustedApplication?
        var status = chatos_sec_trusted_application_create_from_path(nil, &trustedApplication)
        guard status == errSecSuccess, let trustedApplication else { return status }
        var access: SecAccess?
        status = chatos_sec_access_create(
            service as CFString,
            [trustedApplication] as CFArray,
            &access
        )
        guard status == errSecSuccess, let access else { return status }

        var serviceBytes = [UInt8](service.utf8)
        var accountBytes = [UInt8](vaultAccount.utf8)
        return serviceBytes.withUnsafeMutableBytes { serviceBuffer in
            accountBytes.withUnsafeMutableBytes { accountBuffer in
                var attributes = [
                    SecKeychainAttribute(
                        tag: serviceAttributeTag,
                        length: UInt32(serviceBuffer.count),
                        data: serviceBuffer.baseAddress
                    ),
                    SecKeychainAttribute(
                        tag: accountAttributeTag,
                        length: UInt32(accountBuffer.count),
                        data: accountBuffer.baseAddress
                    ),
                ]
                return attributes.withUnsafeMutableBufferPointer { attributeBuffer in
                    var attributeList = SecKeychainAttributeList(
                        count: UInt32(attributeBuffer.count),
                        attr: attributeBuffer.baseAddress
                    )
                    return data.withUnsafeBytes { dataBuffer in
                        var item: SecKeychainItem?
                        let createStatus = chatos_sec_keychain_item_create_from_content(
                            genericPasswordItemClass,
                            &attributeList,
                            UInt32(dataBuffer.count),
                            dataBuffer.baseAddress,
                            keychain,
                            access,
                            &item
                        )
                        if let item { createdItem?(item) }
                        return createStatus
                    }
                }
            }
        }
    }

    private func vaultKey(account: String) throws -> String {
        let key = "\(service)\u{0}\(account)"
        guard key.lengthOfBytes(using: .utf8) <= 2_048 else {
            throw KeychainSecretStoreError(status: errSecParam)
        }
        return key
    }
}

public struct KeychainSecretStoreError: LocalizedError, Sendable {
    public let status: OSStatus

    public var errorDescription: String? {
        if status == errSecInteractionNotAllowed {
            return "macOS 登录钥匙串当前已锁定。请先解锁“登录”钥匙串，然后返回 ChatOS 重试。"
        }
        return SecCopyErrorMessageString(status, nil) as String?
            ?? "Keychain operation failed (\(status))."
    }
}
