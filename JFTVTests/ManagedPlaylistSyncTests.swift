import Testing
import Foundation
@testable import JFTV

/// An in-memory ``ConfigSyncing`` space: writes notify observers at once,
/// standing in for changes landing from another device.
private final class FakeConfigSync: ConfigSyncing, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var handlers: [@Sendable ([String]) -> Void] = []

    func data(forKey key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    func setData(_ data: Data?, forKey key: String) {
        lock.lock()
        if let data {
            storage[key] = data
        } else {
            storage.removeValue(forKey: key)
        }
        let handlers = self.handlers
        lock.unlock()
        // Notify outside the lock, as the real notification center would.
        for handler in handlers { handler([key]) }
    }

    func allKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(storage.keys)
    }

    func synchronize() -> Bool { true }

    func startObserving(_ handler: @escaping @Sendable ([String]) -> Void) {
        lock.lock()
        handlers.append(handler)
        lock.unlock()
    }

    /// Seeds a record as if another device had written it.
    func seed(_ record: SyncedConfigRecord) throws {
        setData(try JSONEncoder().encode(record), forKey: "config." + record.key)
    }

    func record(forKey key: String) throws -> SyncedConfigRecord? {
        guard let data = data(forKey: "config." + key) else { return nil }
        return try JSONDecoder().decode(SyncedConfigRecord.self, from: data)
    }
}

@Suite("Managed playlist iCloud sync")
struct ManagedPlaylistSyncTests {
    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeConfig(_ playlistID: String, itemLimit: Int = 10) -> ManagedPlaylistConfig {
        ManagedPlaylistConfig(playlistID: playlistID, serverID: "srv", userID: "u1", itemLimit: itemLimit)
    }

    private func writeLocalRecords(_ records: [SyncedConfigRecord], to dir: URL) throws {
        let data = try JSONEncoder().encode(records)
        try data.write(to: dir.appendingPathComponent("managed-playlists.json"))
    }

    @Test("A fresh device picks up configurations from iCloud")
    func freshDeviceMerges() throws {
        let sync = FakeConfigSync()
        let deviceA = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        deviceA.save(makeConfig("p1", itemLimit: 7))

        let deviceB = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        #expect(deviceB.config(forPlaylistID: "p1", serverID: "srv", userID: "u1")?.itemLimit == 7)
    }

    @Test("Offline writes are pushed to iCloud on the next synced launch")
    func offlineWritesPush() throws {
        let dir = try makeDirectory()
        let offline = try ManagedPlaylistStore(directoryURL: dir)
        offline.save(makeConfig("p1"))

        let sync = FakeConfigSync()
        _ = try ManagedPlaylistStore(directoryURL: dir, sync: sync)
        #expect(try sync.record(forKey: "srv|u1|p1")?.config?.playlistID == "p1")
    }

    @Test("The newest write wins between the local cache and iCloud")
    func newestWriteWins() throws {
        let now = Date()
        let key = "srv|u1|p1"

        // Remote newer: the local cache adopts it.
        let sync = FakeConfigSync()
        try sync.seed(SyncedConfigRecord(key: key, config: makeConfig("p1", itemLimit: 5), modifiedAt: now))
        let dir = try makeDirectory()
        try writeLocalRecords(
            [SyncedConfigRecord(key: key, config: makeConfig("p1", itemLimit: 9), modifiedAt: now.addingTimeInterval(-100))],
            to: dir
        )
        let store = try ManagedPlaylistStore(directoryURL: dir, sync: sync)
        #expect(store.config(forPlaylistID: "p1", serverID: "srv", userID: "u1")?.itemLimit == 5)

        // Local newer: it stands, and is pushed up.
        let sync2 = FakeConfigSync()
        try sync2.seed(SyncedConfigRecord(key: key, config: makeConfig("p1", itemLimit: 5), modifiedAt: now.addingTimeInterval(-100)))
        let dir2 = try makeDirectory()
        try writeLocalRecords([SyncedConfigRecord(key: key, config: makeConfig("p1", itemLimit: 9), modifiedAt: now)], to: dir2)
        let store2 = try ManagedPlaylistStore(directoryURL: dir2, sync: sync2)
        #expect(store2.config(forPlaylistID: "p1", serverID: "srv", userID: "u1")?.itemLimit == 9)
        #expect(try sync2.record(forKey: key)?.config?.itemLimit == 9)
    }

    @Test("Changes from another device apply while the app runs")
    func externalChangesApplyLive() throws {
        let sync = FakeConfigSync()
        let deviceA = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        let deviceB = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)

        deviceA.save(makeConfig("p1", itemLimit: 7))
        #expect(deviceB.config(forPlaylistID: "p1", serverID: "srv", userID: "u1")?.itemLimit == 7)

        deviceA.save(makeConfig("p1", itemLimit: 12))
        #expect(deviceB.config(forPlaylistID: "p1", serverID: "srv", userID: "u1")?.itemLimit == 12)
    }

    @Test("A deletion travels, and an older offline edit can't resurrect it")
    func tombstonesTravel() throws {
        let sync = FakeConfigSync()
        let deviceA = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        let deviceB = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        deviceA.save(makeConfig("p1"))
        deviceA.remove(playlistID: "p1", serverID: "srv", userID: "u1")
        #expect(deviceB.config(forPlaylistID: "p1", serverID: "srv", userID: "u1") == nil)

        // A device coming back online with a pre-deletion local edit.
        let dir = try makeDirectory()
        try writeLocalRecords(
            [SyncedConfigRecord(key: "srv|u1|p1", config: makeConfig("p1"), modifiedAt: Date().addingTimeInterval(-100))],
            to: dir
        )
        let returning = try ManagedPlaylistStore(directoryURL: dir, sync: sync)
        #expect(returning.config(forPlaylistID: "p1", serverID: "srv", userID: "u1") == nil)
    }

    @Test("Wiping an account tombstones its configurations on every device")
    func wipeAccountTravels() throws {
        let sync = FakeConfigSync()
        let deviceA = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        let deviceB = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        deviceA.save(makeConfig("p1"))
        deviceA.save(makeConfig("p2"))
        deviceA.save(ManagedPlaylistConfig(playlistID: "p3", serverID: "srv", userID: "u2"))

        deviceA.removeAll(serverID: "srv", userID: "u1")

        #expect(deviceB.configs(serverID: "srv", userID: "u1").isEmpty)
        #expect(deviceB.configs(serverID: "srv", userID: "u2").map(\.playlistID) == ["p3"])
    }

    @Test("A pre-sync file of bare configurations migrates and syncs up")
    func legacyFileMigrates() throws {
        let dir = try makeDirectory()
        let legacy = [makeConfig("p1", itemLimit: 7)]
        try JSONEncoder().encode(legacy).write(to: dir.appendingPathComponent("managed-playlists.json"))

        let sync = FakeConfigSync()
        let store = try ManagedPlaylistStore(directoryURL: dir, sync: sync)
        #expect(store.config(forPlaylistID: "p1", serverID: "srv", userID: "u1")?.itemLimit == 7)
        #expect(try sync.record(forKey: "srv|u1|p1")?.config?.itemLimit == 7)
    }

    @Test("Tombstones older than 90 days are pruned on both sides")
    func oldTombstonesPrune() throws {
        let key = "srv|u1|p1"
        let old = Date().addingTimeInterval(-100 * 24 * 60 * 60)
        let sync = FakeConfigSync()
        try sync.seed(SyncedConfigRecord(key: key, config: nil, modifiedAt: old))
        let dir = try makeDirectory()
        try writeLocalRecords([SyncedConfigRecord(key: key, config: nil, modifiedAt: old)], to: dir)

        let store = try ManagedPlaylistStore(directoryURL: dir, sync: sync)
        #expect(store.config(forPlaylistID: "p1", serverID: "srv", userID: "u1") == nil)
        #expect(sync.allKeys().isEmpty)
    }

    @Test("An external arrival bumps the revision views reload on")
    func revisionBumpsOnExternalChange() throws {
        let sync = FakeConfigSync()
        let deviceA = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        let deviceB = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        let before = deviceB.revision

        deviceA.save(makeConfig("p1"))

        #expect(deviceB.config(forPlaylistID: "p1", serverID: "srv", userID: "u1") != nil)
        #expect(deviceB.revision > before)
    }

    @Test("Adopting remote records at launch bumps the revision")
    func revisionBumpsOnLaunchMerge() throws {
        let sync = FakeConfigSync()
        let deviceA = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        deviceA.save(makeConfig("p1"))

        let deviceB = try ManagedPlaylistStore(directoryURL: makeDirectory(), sync: sync)
        #expect(deviceB.revision > 0)
    }
}