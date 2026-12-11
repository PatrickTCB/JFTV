import Foundation
import JellyfinAPI
import Observation

/// One Set as the Sets tab renders it: the configuration's pointer, the
/// server's current name and artwork, and the Set's state — available,
/// exhausted (dimmed, checkmark), or missing (dimmed, questionmark).
struct SetRow: Identifiable, Hashable, Sendable {
    let reference: SetReference
    let name: String
    let artworkURL: URL?
    let status: SetPool.Status

    var id: String { reference.id }

    /// The kind in plain words, for the row's subtitle.
    var kindLabel: String { reference.kind.label }
}

/// One item row of the Items tab.
struct PlaylistItemRow: Identifiable, Hashable, Sendable {
    /// The playlist entry id — what removals and moves address.
    let id: String
    let itemID: String
    let name: String
    let subtitle: String?
    let artworkURL: URL?
    let isPlayed: Bool
}

/// The state of one playlist's detail screen: its Sets (managed only) and
/// its Items. Owns the refresh-in-progress flag for the toolbar spinner and
/// mutations of the configuration.
@MainActor
@Observable
final class PlaylistDetailModel {
    private(set) var setRows: [SetRow] = []
    private(set) var itemRows: [PlaylistItemRow] = []
    private(set) var isLoading = false
    private(set) var isRefreshing = false
    var errorMessage: String?

    /// The configuration of a managed playlist; `nil` for an unmanaged one.
    private(set) var config: ManagedPlaylistConfig?

    let playlistID: String
    var isManaged: Bool { config != nil }

    init(playlistID: String) {
        self.playlistID = playlistID
    }

    func load(session: SessionStore, store: ManagedPlaylistStore) async {
        guard let client = session.client, let user = session.currentUser else { return }
        config = store.config(forPlaylistID: playlistID, serverID: user.serverId, userID: user.id)
        isLoading = true
        defer { isLoading = false }
        await loadSets(client: client)
        await loadItems(client: client)
    }

    /// Resolves each Set to name, artwork, and state. A Set that fails to
    /// resolve at all (network, not 404) still shows — as missing, since
    /// the user must be able to see and remove it either way.
    private func loadSets(client: JellyfinService) async {
        guard let config else {
            setRows = []
            return
        }
        var rows: [SetRow] = []
        for reference in config.sets {
            do {
                let resolution = try await client.resolveSet(reference)
                let item = resolution.item
                rows.append(
                    SetRow(
                        reference: reference,
                        name: item?.name ?? reference.id,
                        artworkURL: item.flatMap { client.artworkURL(for: $0, size: 200) },
                        status: resolution.pool.status
                    )
                )
            } catch {
                rows.append(
                    SetRow(
                        reference: reference,
                        name: reference.id,
                        artworkURL: nil,
                        status: .missing
                    )
                )
            }
        }
        setRows = rows
    }

    private func loadItems(client: JellyfinService) async {
        do {
            let items = try await client.playlistItems(playlistID: playlistID)
            itemRows = items.compactMap { item in
                guard let itemID = item.id, let entryID = item.playlistItemID else { return nil }
                return PlaylistItemRow(
                    id: entryID,
                    itemID: itemID,
                    name: item.name ?? "Item",
                    subtitle: itemSubtitle(item),
                    artworkURL: client.artworkURL(for: item, size: 200),
                    isPlayed: item.userData?.isPlayed ?? false
                )
            }
        } catch {
            guard !error.isCancellation else { return }
            errorMessage = error.userFacingMessage
        }
    }

    /// "Series · S1E2" for an episode; the type name for anything else.
    private func itemSubtitle(_ item: BaseItemDto) -> String? {
        switch item.type {
        case .episode:
            var parts: [String] = []
            if let seriesName = item.seriesName { parts.append(seriesName) }
            if let season = item.parentIndexNumber, let episode = item.indexNumber {
                parts.append("S\(season)E\(episode)")
            }
            return parts.isEmpty ? "Episode" : parts.joined(separator: " · ")
        case .movie:
            return item.productionYear.map { "Movie · \($0)" } ?? "Movie"
        default:
            return item.type?.rawValue
        }
    }

    // MARK: - Configuration mutations

    func addSets(_ references: [SetReference], store: ManagedPlaylistStore) {
        guard var config else { return }
        let existing = Set(config.sets.map(\.id))
        config.sets.append(contentsOf: references.filter { !existing.contains($0.id) })
        store.save(config)
        self.config = config
    }

    func removeSet(_ reference: SetReference, store: ManagedPlaylistStore) {
        guard var config else { return }
        config.sets.removeAll { $0.id == reference.id }
        store.save(config)
        self.config = config
    }

    func setItemLimit(_ limit: Int, store: ManagedPlaylistStore) {
        guard var config else { return }
        config.itemLimit = max(ManagedPlaylistConfig.minimumItemLimit, limit)
        store.save(config)
        self.config = config
    }

    func setRemovesUnwatched(_ removesUnwatched: Bool, store: ManagedPlaylistStore) {
        guard var config else { return }
        config.removesUnwatched = removesUnwatched
        store.save(config)
        self.config = config
    }

    // MARK: - Actions

    /// Runs the Refresh on this playlist — the detail toolbar's button.
    func refresh(session: SessionStore, store: ManagedPlaylistStore) async {
        guard let client = session.client, let config else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            _ = try await PlaylistRefresher(client: client).refresh(config: config)
            errorMessage = nil
        } catch {
            guard !error.isCancellation else { return }
            let name = config.name.isEmpty ? config.playlistID : config.name
            errorMessage = "“\(name)” could not be refreshed: \(error.userFacingMessage)"
        }
        await loadItems(client: client)
    }

    /// Applies a drag-and-drop reorder locally, then pushes every move to
    /// the server (each move depends on the order the last one left).
    func moveItems(fromOffsets indices: IndexSet, toOffset newOffset: Int, session: SessionStore) async {
        itemRows.move(fromOffsets: indices, toOffset: newOffset)
        await commitReorder(session: session)
    }

    /// Pushes the rows' current order to the server, one move at a time.
    private func commitReorder(session: SessionStore) async {
        guard let client = session.client else { return }
        for (index, row) in itemRows.enumerated() {
            do {
                try await client.movePlaylistItem(playlistID: playlistID, entryID: row.id, newIndex: index)
            } catch {
                guard !error.isCancellation else { return }
                errorMessage = error.userFacingMessage
                break
            }
        }
    }

    /// "Not right now": removes one entry by hand. The next Refresh may
    /// draw it straight back while it is still unwatched.
    func removeItem(_ row: PlaylistItemRow, session: SessionStore) async {
        guard let client = session.client else { return }
        do {
            try await client.removeEntriesFromPlaylist(playlistID: playlistID, entryIDs: [row.id])
            itemRows.removeAll { $0.id == row.id }
        } catch {
            guard !error.isCancellation else { return }
            errorMessage = error.userFacingMessage
        }
    }

    func dismissError() {
        errorMessage = nil
    }
}
