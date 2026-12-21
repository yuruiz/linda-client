import Foundation
import Security

/// Stores the Open WebUI token in the Keychain, synced through iCloud Keychain
/// so the Mac and iPhone share one sign-in.
nonisolated enum Keychain {
    private static let service = "Linda.OpenWebUI"

    /// Saves `value`, updating the item in place when it exists (so a failed write never loses the old one).
    /// When `sync` is false, only the device-local Keychain item is matched or created, so a local credential
    /// (such as a rotating refresh token) can never overwrite or join an iCloud-synced item.
    /// Returns whether the value was stored.
    @discardableResult
    static func save(_ value: String, account: String, sync: Bool = true) -> Bool {
        let data = Data(value.utf8)
        if sync {
            let status = saveItem(data, account: account, synchronizable: true)
            if status == errSecSuccess {
                // Remove any stale local fallback item so `load(account:)` never shadows the synced value.
                delete(account: account, sync: false)
                return true
            }
            // Builds without the iCloud Keychain entitlement fall back to a local item.
            guard status == errSecMissingEntitlement || status == errSecUnimplemented else {
                print("Linda: Keychain save failed (\(status))")
                return false
            }
            return saveItem(data, account: account, synchronizable: false) == errSecSuccess
        }
        return saveItem(data, account: account, synchronizable: false) == errSecSuccess
    }

    private static func saveItem(_ data: Data, account: String, synchronizable: Bool) -> OSStatus {
        let syncAttr: CFBoolean = synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: syncAttr,
        ]
        let updated = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if updated == errSecSuccess { return updated }
        guard updated == errSecItemNotFound else {
            if !synchronizable { print("Linda: Keychain update failed (\(updated))") }
            return updated
        }
        #if os(macOS)
        let accessible = kSecAttrAccessibleAfterFirstUnlock
        #else
        // On iOS, keep device-local items (rotating refresh tokens) out of backups and Quick Start transfers.
        let accessible = synchronizable ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: syncAttr,
            kSecAttrAccessible as String: accessible,
            kSecValueData as String: data,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        if status != errSecSuccess, !synchronizable { print("Linda: Keychain save failed (\(status))") }
        return status
    }

    static func load(account: String, sync: Bool? = nil) -> String? {
        if let sync { return loadItem(account: account, synchronizable: sync) }
        return loadItem(account: account, synchronizable: true) ?? loadItem(account: account, synchronizable: false)
    }

    private static func loadItem(account: String, synchronizable: Bool) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Whether the item is one iCloud Keychain shares with the person's other devices.
    static func isSynced(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanTrue!,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func delete(account: String, sync: Bool? = nil) {
        let syncAttr: Any = sync.map { $0 ? kCFBooleanTrue! : kCFBooleanFalse! } ?? kSecAttrSynchronizableAny
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: syncAttr,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Deletes every item whose account starts with `prefix`, here and in iCloud Keychain.
    static func deleteAll(prefix: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let found = result as? [[String: Any]] else { return }
        let accounts = Set(found.compactMap { $0[kSecAttrAccount as String] as? String }.filter { $0.hasPrefix(prefix) })
        for account in accounts { delete(account: account) }
    }
}
