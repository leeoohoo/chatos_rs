import Foundation
import ChatOSLegacyKeychain
import LocalAuthentication
import Security
import Testing
@testable import ChatOSCore

@Suite("Keychain Secret Store")
struct KeychainSecretStoreTests {
    @Test("keychain queries request non-interactive authentication")
    func requestsNonInteractiveAuthentication() {
        let query = KeychainSecretStore.nonInteractiveSelector(
            service: "com.chatos.tests.noninteractive",
            account: "credential"
        )

        #expect(query["u_AuthUI"] as? String == "u_AuthUIF")
        #expect(
            (query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed
                == true
        )
    }

    @Test("locked keychains fail before reading secret data")
    func rejectsLockedKeychain() {
        #expect(KeychainSecretStore.keychainAccessError(
            status: SecKeychainStatus(kSecReadPermStatus),
            requiresWriteAccess: false
        ) == errSecInteractionNotAllowed)
        #expect(KeychainSecretStore.keychainAccessError(
            status: SecKeychainStatus(kSecUnlockStateStatus | kSecReadPermStatus),
            requiresWriteAccess: false
        ) == nil)
        #expect(KeychainSecretStore.keychainAccessError(
            status: SecKeychainStatus(kSecUnlockStateStatus | kSecReadPermStatus),
            requiresWriteAccess: true
        ) == errSecReadOnly)
    }

    @Test("an isolated file keychain accepts the explicit application ACL")
    func createsVaultInTemporaryKeychain() throws {
        // Temporary keychains outside ~/Library/Keychains do not exercise the
        // login keychain's extra per-build partition check.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-keychain-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keychainURL = directory.appendingPathComponent("test.keychain-db")
        let password = Array("test-password".utf8)
        var keychain: SecKeychain?
        let createStatus = password.withUnsafeBytes { buffer in
            chatos_sec_keychain_create(
                keychainURL.path,
                UInt32(buffer.count),
                buffer.baseAddress,
                false,
                nil,
                &keychain
            )
        }
        #expect(createStatus == errSecSuccess)
        guard let keychain else { return }
        defer {
            chatos_sec_keychain_delete(keychain)
            try? FileManager.default.removeItem(at: directory)
        }

        var item: SecKeychainItem?
        let status = KeychainSecretStore.addVaultItem(
            Data("vault".utf8),
            service: "com.chatos.tests.stable-vault",
            keychain: keychain
        ) { item = $0 }
        #expect(status == errSecSuccess)
        guard let item else { return }

        var access: SecAccess?
        #expect(chatos_sec_keychain_item_copy_access(item, &access) == errSecSuccess)
        guard let access else { return }
        var aclList: CFArray?
        #expect(chatos_sec_access_copy_acl_list(access, &aclList) == errSecSuccess)
        let authorizations = (aclList as? [SecACL] ?? []).flatMap {
            chatos_sec_acl_copy_authorizations($0) as? [String] ?? []
        }
        #expect(!authorizations.contains("ACLAuthorizationPartitionID"))
    }

    @Test("saves, updates, loads, and deletes a generic password")
    func roundTripsSecret() throws {
        let service = "com.chatos.tests.\(UUID().uuidString)"
        let store = KeychainSecretStore(service: service)
        let account = "credential"
        defer { try? store.delete(account: account) }

        #expect(try store.load(account: account) == nil)
        try store.save(Data("first".utf8), account: account)
        #expect(try store.load(account: account) == Data("first".utf8))
        try store.save(Data("second".utf8), account: account)
        #expect(try store.load(account: account) == Data("second".utf8))
        try store.delete(account: account)
        #expect(try store.load(account: account) == nil)
    }

    @Test("shares one vault item across credential services")
    func sharesOneVaultItem() throws {
        let id = UUID().uuidString
        let vaultService = "com.chatos.tests.vault.\(id)"
        let first = KeychainSecretStore(
            service: "com.chatos.tests.first.\(id)",
            vaultService: vaultService
        )
        let second = KeychainSecretStore(
            service: "com.chatos.tests.second.\(id)",
            vaultService: vaultService
        )
        defer {
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: vaultService,
            ] as CFDictionary)
        }

        try first.save(Data("first".utf8), account: "one")
        try second.save(Data("second".utf8), account: "two")

        #expect(try first.load(account: "one") == Data("first".utf8))
        #expect(try second.load(account: "two") == Data("second".utf8))
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: vaultService,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ] as CFDictionary, &result)
        #expect(status == errSecSuccess)
        #expect((result as? [[String: Any]])?.count == 1)
    }

    @Test("a dedicated model vault joins the login item once for all accounts")
    func consolidatesDedicatedVault() throws {
        let id = "com.chatos.tests.\(UUID().uuidString)"
        let service = "\(id).models"
        let previous = "\(service).vault"
        let shared = "\(id).shared"
        let login = KeychainSecretStore(service: "\(id).login", vaultService: shared)
        let old = KeychainSecretStore(service: service, vaultService: previous)
        let models = KeychainSecretStore(
            service: service, vaultService: shared, legacyItemPolicy: .none, migrateDedicatedVault: true
        )
        let current = KeychainSecretStore(service: service, vaultService: shared)
        defer {
            SecItemDelete(vaultQuery(previous) as CFDictionary)
            SecItemDelete(vaultQuery(shared) as CFDictionary)
        }
        try login.save(Data("login".utf8), account: "one")
        try old.save(Data("first".utf8), account: "one")
        try old.save(Data("second".utf8), account: "two")
        try old.save(Data("obsolete".utf8), account: "three")
        try current.save(Data("newer".utf8), account: "three")

        #expect(try models.load(account: "one") == Data("first".utf8))
        #expect(try current.load(account: "two") == Data("second".utf8))
        #expect(try models.load(account: "three") == Data("newer".utf8))
        #expect(try login.load(account: "one") == Data("login".utf8))
        #expect(SecItemCopyMatching(vaultQuery(previous) as CFDictionary, nil) == errSecItemNotFound)
        #expect(SecItemCopyMatching(vaultQuery(shared) as CFDictionary, nil) == errSecSuccess)

        // A stale item left behind by interrupted cleanup cannot resurrect a deleted key.
        try old.save(Data("stale".utf8), account: "two")
        try models.delete(account: "two")
        #expect(try models.load(account: "two") == nil)
        #expect(try current.load(account: "one") == Data("first".utf8))
    }

    @Test("a failed import leaves the source recoverable and does not overwrite login data")
    func retriesDedicatedVaultMigration() throws {
        let service = "com.chatos.tests.\(UUID().uuidString)"
        let previous = "\(service).vault"
        let shared = "\(service).shared"
        let login = KeychainSecretStore(service: "login", vaultService: shared)
        let models = KeychainSecretStore(
            service: service, vaultService: shared, legacyItemPolicy: .none, migrateDedicatedVault: true
        )
        defer {
            SecItemDelete(vaultQuery(previous) as CFDictionary)
            SecItemDelete(vaultQuery(shared) as CFDictionary)
        }
        try login.save(Data("login".utf8), account: "one")
        let invalid = vaultQuery(previous).merging([kSecValueData as String: Data("invalid".utf8)]) { _, v in v }
        #expect(SecItemAdd(invalid as CFDictionary, nil) == errSecSuccess)
        #expect(throws: KeychainSecretStoreError.self) { try models.delete(account: "one") }
        #expect(SecItemCopyMatching(vaultQuery(previous) as CFDictionary, nil) == errSecSuccess)
        #expect(try login.load(account: "one") == Data("login".utf8))

        #expect(SecItemDelete(vaultQuery(previous) as CFDictionary) == errSecSuccess)
        let old = KeychainSecretStore(service: service, vaultService: previous)
        try old.save(Data("keep".utf8), account: "two")
        try old.save(Data("remove".utf8), account: "one")
        try models.delete(account: "one")
        #expect(try models.load(account: "one") == nil)
        #expect(try models.load(account: "two") == Data("keep".utf8))
        #expect(SecItemCopyMatching(vaultQuery(previous) as CFDictionary, nil) == errSecItemNotFound)
    }

    private func vaultQuery(_ service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "credential-vault-v1",
        ]
    }

    @Test("legacy policy can defer old credential reads")
    func defersLegacyReads() throws {
        let id = UUID().uuidString
        let service = "com.chatos.tests.legacy.\(id)"
        let vaultService = "com.chatos.tests.vault.\(id)"
        let account = "credential"
        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        defer {
            SecItemDelete(legacyQuery as CFDictionary)
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: vaultService,
            ] as CFDictionary)
        }
        #expect(SecItemAdd(legacyQuery.merging([
            kSecValueData as String: Data("legacy".utf8),
        ]) { _, value in value } as CFDictionary, nil) == errSecSuccess)

        let deferred = KeychainSecretStore(
            service: service,
            vaultService: vaultService,
            legacyItemPolicy: .none
        )
        #expect(try deferred.load(account: account) == nil)

        let migrating = KeychainSecretStore(
            service: service,
            vaultService: vaultService,
            legacyItemPolicy: .all
        )
        #expect(try migrating.load(account: account) == Data("legacy".utf8))
    }

    @Test("restores a legacy item over an incorrect vault replacement")
    func restoresLegacyItemOverReplacement() throws {
        let id = UUID().uuidString
        let service = "com.chatos.tests.restore-legacy.\(id)"
        let vaultService = "com.chatos.tests.vault.\(id)"
        let account = "device-signing-key-v1"
        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let store = KeychainSecretStore(
            service: service,
            vaultService: vaultService,
            legacyItemPolicy: .all
        )
        defer {
            SecItemDelete(legacyQuery as CFDictionary)
            SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: vaultService,
            ] as CFDictionary)
        }

        try store.save(Data("replacement".utf8), account: account)
        #expect(SecItemAdd(legacyQuery.merging([
            kSecValueData as String: Data("original".utf8),
        ]) { _, value in value } as CFDictionary, nil) == errSecSuccess)

        #expect(try store.restoreLegacyItem(account: account) == Data("original".utf8))
        #expect(try store.load(account: account) == Data("original".utf8))
        #expect(SecItemCopyMatching(legacyQuery as CFDictionary, nil) == errSecItemNotFound)
    }
}
