import Foundation
import Security

enum KeychainError: LocalizedError, Equatable {
    case invalidData
    case status(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidData:
            return "The saved sign-in token could not be read."
        case .status(let status):
            let detail = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown Keychain error"
            return "Couldn’t access the system Keychain (\(status)): \(detail)."
        }
    }
}

/// Keychain storage for the sign-in details that follow the user through
/// iCloud Keychain: the Jellyfin access token (keyed by user id) and the
/// stored account record. Items are synchronizable — end-to-end encrypted
/// by the system — so a new device restores the session without a fresh
/// sign-in, and deleting one (Sign Out) removes it on every device.
///
/// Items written before iCloud sync were device-only; reading one upgrades
/// it to a synchronizable item in place, and writing or deleting always
/// clears any device-only leftover.
enum Keychain {
    /// Access tokens, keyed by Jellyfin user id.
    static let tokenService = "net.aseriesoftubes.JFTV.token"
    /// The stored account record (``SessionStore/StoredUser`` as JSON).
    static let userService = "net.aseriesoftubes.JFTV.user"

    private static func query(account: String, service: String, synchronizable: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable,
            // Required on macOS when using kSecAttrAccessible. Other Apple
            // platforms treat this as true and safely ignore the key.
            kSecUseDataProtectionKeychain as String: true,
        ]
    }

    static func set(_ value: String, account: String, service: String = tokenService) throws {
        let data = Data(value.utf8)
        let syncQuery = query(account: account, service: service, synchronizable: true)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // AfterFirstUnlock, not ThisDeviceOnly: the item must be allowed
            // to leave the device via iCloud Keychain.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        let updateStatus = SecItemUpdate(syncQuery as CFDictionary, attributes as CFDictionary)
        switch updateStatus {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            var item = syncQuery
            item.merge(attributes) { _, new in new }
            let addStatus = SecItemAdd(item as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.status(addStatus) }
        default:
            throw KeychainError.status(updateStatus)
        }
        // The synchronizable attribute can't be flipped by an update, so a
        // pre-sync item is a separate record; drop it once the new one stands.
        SecItemDelete(query(account: account, service: service, synchronizable: false) as CFDictionary)
    }

    static func get(account: String, service: String = tokenService) throws -> String? {
        if let value = try copy(query(account: account, service: service, synchronizable: true)) {
            return value
        }
        // A pre-sync device-only item: read it, then upgrade it in place.
        guard let legacy = try copy(query(account: account, service: service, synchronizable: false)) else {
            return nil
        }
        try set(legacy, account: account, service: service)
        return legacy
    }

    static func delete(account: String, service: String = tokenService) throws {
        try deleteItem(query(account: account, service: service, synchronizable: true))
        try deleteItem(query(account: account, service: service, synchronizable: false))
    }

    // MARK: - Private

    private static func copy(_ query: [String: Any]) throws -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data,
                  let value = String(data: data, encoding: .utf8)
            else { throw KeychainError.invalidData }
            return value
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.status(status)
        }
    }

    private static func deleteItem(_ query: [String: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.status(status)
        }
    }
}