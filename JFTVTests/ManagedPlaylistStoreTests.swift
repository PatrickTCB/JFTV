import Testing
import Foundation
@testable import JFTV

@Suite("Managed playlist store")
struct ManagedPlaylistStoreTests {
    private func makeStore() throws -> ManagedPlaylistStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try ManagedPlaylistStore(directoryURL: dir)
    }

    @Test("A saved config reads back from a fresh store")
    func saveThenReload() throws {
        let store = try makeStore()
        var config = ManagedPlaylistConfig(playlistID: "p1", serverID: "srv", userID: "u1")
        config.sets = [SetReference(id: "show1", kind: .series)]
        config.itemLimit = 7
        store.save(config)

        let reloaded = try ManagedPlaylistStore(directoryURL: store.directoryURL)
        let read = reloaded.config(forPlaylistID: "p1", serverID: "srv", userID: "u1")
        #expect(read == config)
    }

    @Test("Configs are scoped to their account")
    func accountScoping() throws {
        let store = try makeStore()
        store.save(ManagedPlaylistConfig(playlistID: "p1", serverID: "srvA", userID: "u1"))
        store.save(ManagedPlaylistConfig(playlistID: "p1", serverID: "srvB", userID: "u1"))
        store.save(ManagedPlaylistConfig(playlistID: "p2", serverID: "srvA", userID: "u2"))

        #expect(store.config(forPlaylistID: "p1", serverID: "srvA", userID: "u1") != nil)
        #expect(store.config(forPlaylistID: "p1", serverID: "srvA", userID: "u2") == nil)
        #expect(store.configs(serverID: "srvA", userID: "u1").map(\.playlistID) == ["p1"])
        #expect(store.configs(serverID: "srvA", userID: "u2").map(\.playlistID) == ["p2"])
        #expect(store.configs(serverID: "srvB", userID: "u1").map(\.playlistID) == ["p1"])
    }

    @Test("Removing a config leaves the others standing")
    func removeOne() throws {
        let store = try makeStore()
        store.save(ManagedPlaylistConfig(playlistID: "p1", serverID: "srv", userID: "u1"))
        store.save(ManagedPlaylistConfig(playlistID: "p2", serverID: "srv", userID: "u1"))
        store.remove(playlistID: "p1", serverID: "srv", userID: "u1")

        #expect(store.config(forPlaylistID: "p1", serverID: "srv", userID: "u1") == nil)
        #expect(store.config(forPlaylistID: "p2", serverID: "srv", userID: "u1") != nil)

        let reloaded = try ManagedPlaylistStore(directoryURL: store.directoryURL)
        #expect(reloaded.config(forPlaylistID: "p1", serverID: "srv", userID: "u1") == nil)
    }

    @Test("Wiping an account leaves other accounts' configs")
    func wipeAccount() throws {
        let store = try makeStore()
        store.save(ManagedPlaylistConfig(playlistID: "p1", serverID: "srv", userID: "u1"))
        store.save(ManagedPlaylistConfig(playlistID: "p2", serverID: "srv", userID: "u1"))
        store.save(ManagedPlaylistConfig(playlistID: "p3", serverID: "srv", userID: "u2"))

        store.removeAll(serverID: "srv", userID: "u1")

        #expect(store.configs(serverID: "srv", userID: "u1").isEmpty)
        #expect(store.configs(serverID: "srv", userID: "u2").map(\.playlistID) == ["p3"])
    }

    @Test("Saving over an existing config replaces it")
    func saveReplaces() throws {
        let store = try makeStore()
        store.save(ManagedPlaylistConfig(playlistID: "p1", serverID: "srv", userID: "u1", itemLimit: 3))
        store.save(ManagedPlaylistConfig(playlistID: "p1", serverID: "srv", userID: "u1", itemLimit: 12))

        #expect(store.config(forPlaylistID: "p1", serverID: "srv", userID: "u1")?.itemLimit == 12)
        let reloaded = try ManagedPlaylistStore(directoryURL: store.directoryURL)
        #expect(reloaded.configs(serverID: "srv", userID: "u1").count == 1)
    }

    @Test("A damaged store file reads as empty instead of throwing")
    func damagedFileIsIgnored() throws {
        let store = try makeStore()
        try Data("not json".utf8).write(to: store.fileURL)
        let reloaded = try ManagedPlaylistStore(directoryURL: store.directoryURL)
        #expect(reloaded.configs(serverID: "srv", userID: "u1").isEmpty)
    }

    @Test("Remove Unwatched defaults on and reads back off when saved off")
    func removesUnwatchedRoundTrip() throws {
        let store = try makeStore()
        var config = ManagedPlaylistConfig(playlistID: "p1", serverID: "srv", userID: "u1")
        #expect(config.removesUnwatched == true)
        config.removesUnwatched = false
        store.save(config)

        let reloaded = try ManagedPlaylistStore(directoryURL: store.directoryURL)
        #expect(reloaded.config(forPlaylistID: "p1", serverID: "srv", userID: "u1")?.removesUnwatched == false)
    }

    @Test("A record written before Remove Unwatched existed reads as on")
    func legacyRecordDefaultsToOn() throws {
        let store = try makeStore()
        // A synced record whose config carries no removesUnwatched key —
        // what every device wrote before the setting existed.
        let legacy = """
        [{"key":"srv|u1|p1","modifiedAt":0,"config":{"playlistID":"p1","serverID":"srv","userID":"u1","name":"Old","sets":[],"itemLimit":5}}]
        """
        try Data(legacy.utf8).write(to: store.fileURL)
        let reloaded = try ManagedPlaylistStore(directoryURL: store.directoryURL)
        let config = reloaded.config(forPlaylistID: "p1", serverID: "srv", userID: "u1")
        #expect(config?.itemLimit == 5)
        #expect(config?.removesUnwatched == true)
    }
}
