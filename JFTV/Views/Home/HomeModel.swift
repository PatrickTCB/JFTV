import Foundation
import Get
import JellyfinAPI
import Observation

/// One playlist row on the home screen. Managed rows carry what the
/// configuration says (Set count, Item Limit) for their caption, and
/// unmanaged rows carry whether they have the jftv tag — the gate for
/// offering Adopt (ADR-0003).
struct PlaylistSummary: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let artworkURL: URL?
    let isManaged: Bool
    /// Carries the `jftv` tag but has no configuration on this device:
    /// adoptable.
    let isAdoptable: Bool
    /// Managed only: how many Sets the configuration holds.
    let setCount: Int?
    /// Managed only: the Item Limit.
    let itemLimit: Int?

    var managedCaption: String? {
        guard isManaged else { return nil }
        var parts: [String] = []
        if let setCount {
            parts.append("\(setCount) \(setCount == 1 ? "set" : "sets")")
        }
        if let itemLimit {
            parts.append("up to \(itemLimit) \(itemLimit == 1 ? "item" : "items")")
        }
        guard !parts.isEmpty else { return "Managed by JFTV" }
        return parts.joined(separator: " · ")
    }
}

/// Loads the home screen's sections and runs the global Refresh.
///
/// The Managed section is the device's configurations (ADR-0001) joined
/// with the server's playlists for artwork and current names; the
/// Playlists section is every server playlist that isn't managed here.
@MainActor
@Observable
final class HomeModel {
    private(set) var managed: [PlaylistSummary] = []
    private(set) var unmanaged: [PlaylistSummary] = []
    private(set) var isLoading = false
    private(set) var loadErrorMessage: String?

    /// Global-refresh state: how many managed playlists have been
    /// refreshed of how many, and the failures collected along the way.
    private(set) var refreshCompleted = 0
    private(set) var refreshTotal = 0
    private(set) var refreshFailures: [String] = []

    var isRefreshingAll: Bool { refreshTotal > 0 }

    /// Whether the home screen has any playlists to show at all.
    var hasAnyPlaylists: Bool { !managed.isEmpty || !unmanaged.isEmpty }

    /// Pulls the latest info from the Jellyfin server — playlists, and the
    /// join with the device's configurations. Never runs a Refresh.
    func reload(session: SessionStore, store: ManagedPlaylistStore) async {
        guard let client = session.client, let user = session.currentUser else { return }
        isLoading = true
        defer { isLoading = false }
        let playlists: [BaseItemDto]
        do {
            playlists = try await client.getPlaylists()
        } catch {
            guard !error.isCancellation else { return }
            loadErrorMessage = error.userFacingMessage
            return
        }
        loadErrorMessage = nil

        let configs = store.configs(serverID: user.serverId, userID: user.id)
        let configByID = Dictionary(uniqueKeysWithValues: configs.map { ($0.playlistID, $0) })
        let serverByID = Dictionary(uniqueKeysWithValues: playlists.compactMap { item in
            item.id.map { ($0, item) }
        })

        // Managed rows: every configuration, joined to its server playlist
        // when there is one. A configuration whose playlist was deleted
        // elsewhere still shows — with its cached name — until the user
        // deletes it here too.
        var managedRows: [PlaylistSummary] = []
        for config in configs {
            let serverItem = serverByID[config.playlistID]
            let name = serverItem?.name ?? config.name
            if let serverItem, let serverName = serverItem.name, serverName != config.name {
                // The row always shows the server's name, but the cached
                // one is what refresh errors and the detail title fall back
                // to, so keep it current here — the only moment both the
                // server's name and the stored config are in hand. The
                // configuration stays canonical for its Sets and Item
                // Limit (ADR-0001); the name is display cache only.
                var renamed = config
                renamed.name = serverName
                store.save(renamed)
            }
            managedRows.append(
                PlaylistSummary(
                    id: config.playlistID,
                    name: name.isEmpty ? "Playlist" : name,
                    artworkURL: serverItem.flatMap { client.artworkURL(for: $0, size: 400) },
                    isManaged: true,
                    isAdoptable: false,
                    setCount: config.sets.count,
                    itemLimit: config.itemLimit
                )
            )
        }
        managed = managedRows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        // Unmanaged rows: server playlists with no configuration here.
        unmanaged = playlists.compactMap { item in
            guard let id = item.id, configByID[id] == nil else { return nil }
            let hasTag = (item.tags ?? []).contains(ManagedPlaylistTag.name)
            return PlaylistSummary(
                id: id,
                name: item.name ?? "Playlist",
                artworkURL: client.artworkURL(for: item, size: 400),
                isManaged: false,
                isAdoptable: hasTag,
                setCount: nil,
                itemLimit: nil
            )
        }
    }

    /// The global Refresh: every managed playlist of this account, one
    /// after another, with progress for the home banner and failures
    /// collected for one alert at the end.
    func refreshAll(session: SessionStore, store: ManagedPlaylistStore) async {
        guard let client = session.client, let user = session.currentUser else { return }
        let configs = store.configs(serverID: user.serverId, userID: user.id)
        guard !configs.isEmpty else { return }

        let refresher = PlaylistRefresher(client: client)
        refreshTotal = configs.count
        refreshCompleted = 0
        refreshFailures = []
        defer {
            refreshTotal = 0
            refreshCompleted = 0
        }

        for config in configs {
            do {
                _ = try await refresher.refresh(config: config)
            } catch {
                guard !error.isCancellation else { return }
                refreshFailures.append(Self.failureLine(for: config, error: error))
            }
            refreshCompleted += 1
        }
        await reload(session: session, store: store)
    }

    /// Refreshes one managed playlist — the context-menu action.
    func refreshOne(_ playlistID: String, session: SessionStore, store: ManagedPlaylistStore) async {
        guard let client = session.client, let user = session.currentUser,
              let config = store.config(forPlaylistID: playlistID, serverID: user.serverId, userID: user.id)
        else { return }
        do {
            _ = try await PlaylistRefresher(client: client).refresh(config: config)
        } catch {
            guard !error.isCancellation else { return }
            refreshFailures = [Self.failureLine(for: config, error: error)]
            return
        }
        await reload(session: session, store: store)
    }

    /// One failure line for the alert: the playlist's name (its id only if
    /// it somehow has none) and what went wrong.
    private static func failureLine(for config: ManagedPlaylistConfig, error: Error) -> String {
        let name = config.name.isEmpty ? config.playlistID : config.name
        return "“\(name)”: \(error.userFacingMessage)"
    }

    /// Adopts a tagged playlist: creates its configuration with the default
    /// Item Limit and no Sets yet (ADR-0003 guarantees the tag). The reload
    /// is fired off detached so the context-menu action returns at once —
    /// the store save is synchronous, so the row's managed state is already
    /// settled and the reload only re-joins artwork and names.
    func adopt(_ playlist: PlaylistSummary, session: SessionStore, store: ManagedPlaylistStore) {
        guard let user = session.currentUser else { return }
        store.save(
            ManagedPlaylistConfig(
                playlistID: playlist.id,
                serverID: user.serverId,
                userID: user.id,
                name: playlist.name
            )
        )
        Task { await reload(session: session, store: store) }
    }

    /// Deletes a playlist from the server, and its configuration from this
    /// device when it has one (ADR-0002: Delete is also the only way to
    /// stop managing).
    func delete(_ playlist: PlaylistSummary, session: SessionStore, store: ManagedPlaylistStore) async {
        guard let client = session.client, let user = session.currentUser else { return }
        do {
            try await client.deleteItem(itemID: playlist.id)
        } catch APIError.unacceptableStatusCode(404) {
            // Already gone from the server; the local record still goes.
        } catch {
            guard !error.isCancellation else { return }
            refreshFailures = ["“\(playlist.name)”: \(error.userFacingMessage)"]
            return
        }
        store.remove(playlistID: playlist.id, serverID: user.serverId, userID: user.id)
        await reload(session: session, store: store)
    }

    func dismissFailures() {
        refreshFailures = []
    }
}
