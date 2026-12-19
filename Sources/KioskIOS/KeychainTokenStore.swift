#if os(iOS) && canImport(UIKit)
import Foundation
import Security
#if canImport(KioskCore)
import KioskCore
#endif

/// Native iOS Keychain implementation of ``SecureTokenStore``.
///
/// Enforces:
/// - `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (non-migratable, available after first unlock).
/// - `kSecAttrSynchronizable = kCFBooleanFalse` (zero iCloud Keychain synchronization).
/// - Dedicated `kSecAttrService` namespace with isolated account keys for active OAuth tokens
///   and the single-slot `pendingRevocationToken`, so ``deleteTokens()`` preserves any queued
///   offline revocation token while ``wipeAuthNamespace()`` purges the entire namespace.
@available(iOS 16.0, *)
public final class KeychainTokenStore: SecureTokenStore, @unchecked Sendable {
    public static let defaultService = "com.internal.kioskhost.auth"
    public static let activeTokensAccount = "kiosk.oauth.tokens.active"
    public static let pendingRevocationAccount = "kiosk.oauth.revocation.pending"

    public let service: String
    public let accessGroup: String?

    private let lock = NSLock()

    public init(
        service: String = KeychainTokenStore.defaultService,
        accessGroup: String? = nil
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func saveTokens(_ tokens: OAuthTokens) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(tokens)
        } catch {
            throw KioskStorageError.encodingFailed(reason: error.localizedDescription)
        }
        try upsert(data: data, account: Self.activeTokensAccount)
    }

    public func loadTokens() throws -> OAuthTokens? {
        guard let data = try readData(account: Self.activeTokensAccount) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(OAuthTokens.self, from: data)
        } catch {
            throw KioskStorageError.decodingFailed(reason: error.localizedDescription)
        }
    }

    /// Deletes active OAuth tokens while preserving any queued `pendingRevocationToken`.
    public func deleteTokens() throws {
        try deleteItem(account: Self.activeTokensAccount)
    }

    /// Persists at most one pending revocation refresh token, replacing any previously queued value.
    public func savePendingRevocationToken(_ refreshToken: String) throws {
        guard let data = refreshToken.data(using: .utf8) else {
            throw KioskStorageError.encodingFailed(reason: "Unable to UTF-8 encode pending revocation token.")
        }
        try upsert(data: data, account: Self.pendingRevocationAccount)
    }

    public func loadPendingRevocationToken() throws -> String? {
        guard let data = try readData(account: Self.pendingRevocationAccount) else {
            return nil
        }
        guard let token = String(data: data, encoding: .utf8) else {
            throw KioskStorageError.decodingFailed(reason: "Unable to UTF-8 decode pending revocation token.")
        }
        return token
    }

    public func deletePendingRevocationToken() throws {
        try deleteItem(account: Self.pendingRevocationAccount)
    }

    public func snapshotAuthNamespaceKeys() throws -> Set<String> {
        lock.lock()
        defer { lock.unlock() }

        var query = baseNamespaceQuery()
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = kCFBooleanTrue

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess else {
            throw KioskStorageError.keychainOperationFailed(
                status: status,
                operation: "snapshotAuthNamespaceKeys"
            )
        }

        var accounts = Set<String>()
        if let items = result as? [[String: Any]] {
            for item in items {
                if let account = item[kSecAttrAccount as String] as? String {
                    accounts.insert(account)
                }
            }
        } else if let item = result as? [String: Any],
                  let account = item[kSecAttrAccount as String] as? String {
            accounts.insert(account)
        }
        return accounts
    }

    public func wipeAuthNamespace() throws {
        lock.lock()
        defer { lock.unlock() }

        let query = baseNamespaceQuery()
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KioskStorageError.keychainOperationFailed(
                status: status,
                operation: "wipeAuthNamespace"
            )
        }
    }

    // MARK: - Private Keychain Helpers

    private func baseNamespaceQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func itemQuery(account: String) -> [String: Any] {
        var query = baseNamespaceQuery()
        query[kSecAttrAccount as String] = account
        return query
    }

    private func upsert(data: Data, account: String) throws {
        lock.lock()
        defer { lock.unlock() }

        var addQuery = itemQuery(account: account)
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return
        }

        if addStatus == errSecDuplicateItem {
            let searchQuery = itemQuery(account: account)
            let updateAttributes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(searchQuery as CFDictionary, updateAttributes as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw KioskStorageError.keychainOperationFailed(
                    status: updateStatus,
                    operation: "SecItemUpdate(\(account))"
                )
            }
            return
        }

        throw KioskStorageError.keychainOperationFailed(
            status: addStatus,
            operation: "SecItemAdd(\(account))"
        )
    }

    private func readData(account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }

        var query = itemQuery(account: account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = kCFBooleanTrue

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KioskStorageError.keychainOperationFailed(
                status: status,
                operation: "SecItemCopyMatching(\(account))"
            )
        }
        guard let data = result as? Data else {
            throw KioskStorageError.decodingFailed(
                reason: "Keychain item for \(account) did not contain Data."
            )
        }
        return data
    }

    private func deleteItem(account: String) throws {
        lock.lock()
        defer { lock.unlock() }

        let query = itemQuery(account: account)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KioskStorageError.keychainOperationFailed(
                status: status,
                operation: "SecItemDelete(\(account))"
            )
        }
    }
}
#endif
