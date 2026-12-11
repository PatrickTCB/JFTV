import Foundation
import Observation
import OSLog

private let storeLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "app.coffey.JFTV",
    category: "ManagedPlaylistStore"
)

/// One configuration as it travels through sync: the configuration itself
/// (`nil` once deleted — a tombstone, so an offline edit can't resurrect a
/// playlist deleted on another device) and when it last changed. Between
/// devices the newest write wins; there is no field-level merge.
struct SyncedConfigRecord: Codable, Sendable {
    /// `serverID|userID|playlistID` — the record's identity even when the
    /// configuration is gone.
    let key: String
    var config: ManagedPlaylistConfig?
    var modifiedAt: Date
}

/// The canonical record of which playlists are managed (ADR-0001), synced
/// across the user's devices through their iCloud (ADR-0004).
///
/// One JSON file in Application Support holds every record on this device —
/// an offline cache, read once at launch and rewritten on every mutation.
/// Each record is keyed by server id, user id, and playlist id, so the same
/// playlist id on another server — or managed by another user of the same
/// server — is a different record. With a ``ConfigSyncing`` space attached,
/// launch merges the cache with iCloud per record (newest write wins), and
/// external changes apply as they arrive. A damaged file reads as empty
/// rather than blocking the app.
///
/// Thread-safe rather than main-actor-bound so tests (and any future
/// background refresh) can use it directly; in the app every mutation
/// comes from the main actor.
@Observable
final class ManagedPlaylistStore: @unchecked Sendable {
    let directoryURL: URL
    private let sync: ConfigSyncing?

    /// The single JSON file all records live in.
    var fileURL: URL { directoryURL.appendingPathComponent("managed-playlists.json") }

    /// Sync keys are namespaced so the store never touches unrelated keys
    /// in the same iCloud space.
    private static let syncKeyPrefix = "config."
    private static func syncKey(_ key: String) -> String { syncKeyPrefix + key }

    /// Deleted records are kept long enough for any offline device to come
    /// back and see the deletion, then pruned to stay within the key-value
    /// store's key budget.
    private static let tombstoneLifetime: TimeInterval = 90 * 24 * 60 * 60

    private let lock = NSLock()
    private var records: [String: SyncedConfigRecord] = [:]

    /// Bumps on every change to the records — local writes, launch merges,
    /// and arrivals from other devices alike. Views that join the records
    /// with server data (the home screen) key a reload off this, since a
    /// method call inside a model is not something SwiftUI can observe.
    private(set) var revision = 0

    /// Opens the store, reading whatever is on disk and — with `sync` —
    /// merging it with the user's iCloud. `directoryURL` is injectable for
    /// tests; in the app it defaults to `Application Support/JFTV`. `sync`
    /// is nil for offline context (tests, the fallback store).
    init(directoryURL: URL? = nil, sync: ConfigSyncing? = nil) throws {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            self.directoryURL = base.appendingPathComponent("JFTV", isDirectory: true)
        }
        self.sync = sync
        try FileManager.default.createDirectory(at: self.directoryURL, withIntermediateDirectories: true)

        records = Self.loadLocalRecords(fileURL: fileURL)
        if let sync {
            mergeWithSync(sync)
            sync.startObserving { [weak self] keys in
                self?.applyExternalChanges(keys)
            }
        }
    }

    // MARK: - Reading

    /// The configuration for one account's playlist, or `nil` when it is
    /// not managed here.
    func config(forPlaylistID playlistID: String, serverID: String, userID: String) -> ManagedPlaylistConfig? {
        lock.lock()
        defer { lock.unlock() }
        return records[Self.key(playlistID: playlistID, serverID: serverID, userID: userID)]?.config
    }

    /// Every configuration belonging to one account, ordered by playlist id.
    func configs(serverID: String, userID: String) -> [ManagedPlaylistConfig] {
        lock.lock()
        let all = records.values.compactMap(\.config)
        lock.unlock()
        return all
            .filter { $0.serverID == serverID && $0.userID == userID }
            .sorted { $0.playlistID < $1.playlistID }
    }

    // MARK: - Mutating

    /// Inserts or replaces a configuration, persists the file, and pushes
    /// the record to iCloud.
    func save(_ config: ManagedPlaylistConfig) {
        let key = Self.key(playlistID: config.playlistID, serverID: config.serverID, userID: config.userID)
        commit(SyncedConfigRecord(key: key, config: config, modifiedAt: Date()))
    }

    /// Drops one configuration — what Delete does to the record. The
    /// deletion travels as a tombstone so other devices (and offline edits)
    /// can't resurrect it.
    func remove(playlistID: String, serverID: String, userID: String) {
        let key = Self.key(playlistID: playlistID, serverID: serverID, userID: userID)
        lock.lock()
        let isLive = records[key]?.config != nil
        lock.unlock()
        guard isLive else { return }
        commit(SyncedConfigRecord(key: key, config: nil, modifiedAt: Date()))
    }

    /// Drops every configuration of one account — what signing out with
    /// "Keep data" off does, on every device: a local-only wipe would be
    /// resurrected by sync.
    func removeAll(serverID: String, userID: String) {
        let prefix = "\(serverID)|\(userID)|"
        lock.lock()
        let doomed = records.values.filter { $0.config != nil && $0.key.hasPrefix(prefix) }
        lock.unlock()
        let now = Date()
        for record in doomed {
            commit(SyncedConfigRecord(key: record.key, config: nil, modifiedAt: now))
        }
    }

    // MARK: - Private

    private static func key(playlistID: String, serverID: String, userID: String) -> String {
        "\(serverID)|\(userID)|\(playlistID)"
    }

    /// Applies one record locally and pushes it to iCloud. The lock is never
    /// held across sync calls — an external-change notification may arrive
    /// on the same thread and take it.
    private func commit(_ record: SyncedConfigRecord) {
        lock.lock()
        records[record.key] = record
        revision += 1
        let snapshot = Array(records.values)
        lock.unlock()
        persist(snapshot)
        if let sync, let data = try? JSONEncoder().encode(record) {
            sync.setData(data, forKey: Self.syncKey(record.key))
            let synced = sync.synchronize()
            storeLogger.info("[DEBUG-kvs7] commit \(record.key, privacy: .public) deleted=\(record.config == nil, privacy: .public) synchronize=\(synced, privacy: .public)")
        }
    }

    /// Launch merge: per record, the newest write wins between the local
    /// cache and iCloud. Local winners are pushed up; old tombstones are
    /// pruned on both sides.
    private func mergeWithSync(_ sync: ConfigSyncing) {
        // Read the remote side before taking the lock — no sync call ever
        // runs under it.
        let decoder = JSONDecoder()
        var remoteByKey: [String: SyncedConfigRecord] = [:]
        for syncKey in sync.allKeys() where syncKey.hasPrefix(Self.syncKeyPrefix) {
            let key = String(syncKey.dropFirst(Self.syncKeyPrefix.count))
            if let data = sync.data(forKey: syncKey),
               let remote = try? decoder.decode(SyncedConfigRecord.self, from: data) {
                remoteByKey[key] = remote
            }
        }

        lock.lock()
        var push: [SyncedConfigRecord] = []
        var changed = false
        for (key, remote) in remoteByKey {
            if let local = records[key], local.modifiedAt >= remote.modifiedAt {
                if local.modifiedAt > remote.modifiedAt { push.append(local) }
            } else {
                records[key] = remote
                changed = true
            }
        }
        // Records iCloud has never seen (offline writes, or a fresh space).
        for (key, record) in records where remoteByKey[key] == nil {
            push.append(record)
        }
        var prune: [String] = []
        let now = Date()
        for (key, record) in records
        where record.config == nil && now.timeIntervalSince(record.modifiedAt) > Self.tombstoneLifetime {
            records.removeValue(forKey: key)
            prune.append(key)
            changed = true
        }
        if changed { revision += 1 }
        let snapshot = Array(records.values)
        lock.unlock()

        persist(snapshot)
        let encoder = JSONEncoder()
        for record in push {
            if let data = try? encoder.encode(record) {
                sync.setData(data, forKey: Self.syncKey(record.key))
            }
        }
        for key in prune {
            sync.setData(nil, forKey: Self.syncKey(key))
        }
        let synced = sync.synchronize()
        storeLogger.info("[DEBUG-kvs7] launch merge local=\(snapshot.count, privacy: .public) remote=\(remoteByKey.count, privacy: .public) pushed=\(push.count, privacy: .public) pruned=\(prune.count, privacy: .public) synchronize=\(synced, privacy: .public)")
    }

    /// Applies changes that landed from another device: per record, only a
    /// strictly newer write replaces what this device has.
    private func applyExternalChanges(_ changedKeys: [String]) {
        guard let sync else { return }
        let decoder = JSONDecoder()
        // Read the remote records before taking the lock — no sync call
        // ever runs under it.
        var incoming: [SyncedConfigRecord] = []
        for syncKey in changedKeys where syncKey.hasPrefix(Self.syncKeyPrefix) {
            if let data = sync.data(forKey: syncKey),
               let record = try? decoder.decode(SyncedConfigRecord.self, from: data) {
                incoming.append(record)
            }
        }
        guard !incoming.isEmpty else { return }

        lock.lock()
        var changed = false
        for record in incoming {
            if let local = records[record.key], local.modifiedAt >= record.modifiedAt { continue }
            records[record.key] = record
            changed = true
        }
        if changed { revision += 1 }
        let snapshot = Array(records.values)
        lock.unlock()
        storeLogger.info("[DEBUG-kvs7] external apply incoming=\(incoming.count, privacy: .public) changed=\(changed, privacy: .public)")
        if changed { persist(snapshot) }
    }

    /// Reads the local cache. The current format is a record array; a file
    /// of bare configurations (pre-sync) migrates with the file's own
    /// modification date as each record's write time. A damaged file reads
    /// as empty.
    private static func loadLocalRecords(fileURL: URL) -> [String: SyncedConfigRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [:] }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            if let records = try? decoder.decode([SyncedConfigRecord].self, from: data) {
                return Dictionary(uniqueKeysWithValues: records.map { ($0.key, $0) })
            }
            let legacy = try decoder.decode([ManagedPlaylistConfig].self, from: data)
            let modifiedAt = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.modificationDate] as? Date)
                ?? Date()
            let records = legacy.map { config in
                SyncedConfigRecord(
                    key: key(playlistID: config.playlistID, serverID: config.serverID, userID: config.userID),
                    config: config,
                    modifiedAt: modifiedAt
                )
            }
            return Dictionary(uniqueKeysWithValues: records.map { ($0.key, $0) })
        } catch {
            storeLogger.error("Managed playlist store was unreadable and starts empty: \(error.localizedDescription, privacy: .public)")
            return [:]
        }
    }

    private func persist(_ snapshot: [SyncedConfigRecord]) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snapshot.sorted { $0.key < $1.key })
            try data.write(to: fileURL, options: .atomic)
        } catch {
            storeLogger.error("Could not persist managed playlists: \(error.localizedDescription, privacy: .public)")
        }
    }
}