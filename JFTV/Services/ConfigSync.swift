import Foundation
import OSLog

private let syncLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "app.coffey.JFTV",
    category: "ConfigSync"
)

/// The sync surface ``ManagedPlaylistStore`` needs: a key-value space that
/// follows the user's iCloud account. ``UbiquitousConfigSync`` in the app;
/// tests inject an in-memory fake so merging can be exercised offline.
protocol ConfigSyncing: Sendable {
    func data(forKey key: String) -> Data?
    /// Stores data, or removes the key when `nil`.
    func setData(_ data: Data?, forKey key: String)
    /// Every key in the space as this device currently sees it.
    func allKeys() -> [String]
    /// Nudges the system to sync; coalesced by the system, never blocks.
    /// False only means "not right now" — the system syncs when it can.
    @discardableResult
    func synchronize() -> Bool
    /// Calls `handler` with the keys that changed on another device.
    func startObserving(_ handler: @escaping @Sendable ([String]) -> Void)
}

/// ``ConfigSyncing`` backed by NSUbiquitousKeyValueStore. The store's limits
/// (1 MB total, 1024 keys) are far beyond what playlist configurations need;
/// sync itself is opportunistic — changes travel when iCloud next syncs,
/// usually within seconds.
final class UbiquitousConfigSync: ConfigSyncing, @unchecked Sendable {
    // NSUbiquitousKeyValueStore is documented thread-safe.
    private let store = NSUbiquitousKeyValueStore.default

    func data(forKey key: String) -> Data? {
        store.data(forKey: key)
    }

    func setData(_ data: Data?, forKey key: String) {
        if let data {
            store.set(data, forKey: key)
        } else {
            store.removeObject(forKey: key)
        }
    }

    func allKeys() -> [String] {
        Array(store.dictionaryRepresentation.keys)
    }

    func synchronize() -> Bool {
        store.synchronize()
    }

    func startObserving(_ handler: @escaping @Sendable ([String]) -> Void) {
        // One observer for the app's lifetime; the store is a singleton.
        NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store,
            queue: .main
        ) { notification in
            let keys = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
            let reason = notification.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int ?? -1
            syncLogger.info("[DEBUG-kvs7] external change reason=\(reason, privacy: .public) keys=\(keys, privacy: .public)")
            handler(keys)
        }
    }
}