import Foundation
import Get
import JellyfinAPI
import OSLog

private let serviceLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "app.coffey.JFTV",
    category: "JellyfinService"
)

/// The playlist- and Set-management half of the Jellyfin API: creating and
/// tagging playlists, reading and rebuilding their items, resolving each
/// Set's candidate pool, and deleting playlists. All of it is the same
/// authenticated client the rest of the app uses; nothing here talks to any
/// other service.
extension JellyfinService {
    /// The optional fields a Set's candidate pool needs on top of the
    /// always-returned `PremiereDate`/`ProductionYear`/`IndexNumber` that
    /// Global Ordering reads. User data rides on `enableUserData`, not a field.
    private static let orderingFields: [JellyfinAPI.ItemFields] = [
        .dateLastMediaAdded,
        .sortName,
    ]

    /// Creates a video playlist owned by the signed-in user, tags it `jftv`
    /// so it is recognisable (ADR-0001), and returns its new id. The tag is
    /// written in a second call: `CreatePlaylistDto` carries no tags. A
    /// failed tag write is logged but not fatal — the playlist exists and
    /// the configuration is canonical, so management works either way; the
    /// tag only matters for recognition elsewhere.
    func createManagedPlaylist(name: String, tag: String = ManagedPlaylistTag.name) async throws -> String {
        let userId = try requireUserId()
        let result = try await apiClient.send(
            Paths.createPlaylist(
                CreatePlaylistDto(
                    ids: [],
                    mediaType: .video,
                    name: name,
                    userID: userId,
                    users: [PlaylistUserPermissions(canEdit: true, userID: userId)]
                )
            )
        ).value
        guard let playlistID = result.id else { throw JellyfinError.missingItemIdentifier }
        do {
            try await addTag(itemID: playlistID, tag: tag)
        } catch {
            serviceLogger.error("Could not tag new playlist \(playlistID, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        return playlistID
    }

    /// Adds `tag` to an item's tags, leaving its existing tags standing.
    func addTag(itemID: String, tag: String) async throws {
        let userId = try requireUserId()
        let item = try await apiClient.send(Paths.getItem(itemID: itemID, userID: userId)).value
        var dto = BaseItemDto(name: item.name ?? "")
        dto.id = item.id
        dto.type = item.type
        var tags = item.tags ?? []
        if !tags.contains(tag) { tags.append(tag) }
        dto.tags = tags
        try await apiClient.send(Paths.updateItem(itemID: itemID, dto)).value
    }

    /// Uploads a playlist's cover art as its Primary image
    /// (`POST /Items/{id}/Images/Primary`). The body is the raw image bytes,
    /// and the server reads their format from the request's `Content-Type` —
    /// which `configure` sets, overriding the `application/json` Get would
    /// otherwise default to. Works on any playlist the user may edit,
    /// managed or not; a server that refuses the write simply throws, and
    /// the caller reports it.
    func setPlaylistCoverArt(playlistID: String, jpegData: Data) async throws {
        try await apiClient.send(
            Paths.setItemImage(
                itemID: playlistID,
                imageType: JellyfinAPI.ImageType.primary.rawValue,
                jpegData
            )
        ) { urlRequest in
            urlRequest.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        }.value
    }

    /// A playlist's items with full DTOs (for artwork, names, played-state,
    /// entry ids) in their current order, paged.
    func playlistItems(playlistID: String) async throws -> [BaseItemDto] {
        let userId = try requireUserId()
        return try await paginate { startIndex, pageSize in
            let result = try await apiClient.send(
                Paths.getPlaylistItems(
                    playlistID: playlistID,
                    parameters: .init(
                        userID: userId,
                        startIndex: startIndex,
                        limit: pageSize,
                        fields: Self.orderingFields,
                        enableUserData: true
                    )
                )
            ).value
            return result.items ?? []
        }
    }

    /// A playlist's current items in order, each as a ``PlaylistEntry`` so
    /// the planner can see entry ids and played-state together. Entries
    /// missing either id are dropped — they can't be planned against.
    func playlistEntries(playlistID: String) async throws -> [PlaylistEntry] {
        try await playlistItems(playlistID: playlistID).compactMap { item in
            guard let itemID = item.id, let entryID = item.playlistItemID else { return nil }
            return PlaylistEntry(
                itemID: itemID,
                entryID: entryID,
                isPlayed: item.userData?.isPlayed ?? false
            )
        }
    }

    /// Appends media items to a playlist (by media id, not entry id).
    func addItemsToPlaylist(playlistID: String, itemIDs: [String]) async throws {
        guard !itemIDs.isEmpty else { return }
        let userId = try requireUserId()
        try await apiClient.send(
            Paths.addItemToPlaylist(
                playlistID: playlistID,
                parameters: .init(ids: itemIDs, userID: userId)
            )
        ).value
    }

    /// Removes playlist entries by their entry ids (`PlaylistItemId`).
    func removeEntriesFromPlaylist(playlistID: String, entryIDs: [String]) async throws {
        guard !entryIDs.isEmpty else { return }
        try await apiClient.send(
            Paths.removeItemFromPlaylist(playlistID: playlistID, entryIDs: entryIDs)
        ).value
    }

    /// Moves one playlist entry to a new position — what a drag-and-drop
    /// reorder and the Rebuild commit. `entryID` is the entry's
    /// `PlaylistItemId`, not the media item's id.
    func movePlaylistItem(playlistID: String, entryID: String, newIndex: Int) async throws {
        try await apiClient.send(
            Paths.moveItem(playlistID: playlistID, itemID: entryID, newIndex: newIndex)
        ).value
    }

    /// Deletes a playlist (or any item) from the server. For a Managed
    /// Playlist this is also the device's way to stop managing it; the local
    /// config is dropped separately by the caller.
    func deleteItem(itemID: String) async throws {
        try await apiClient.send(Paths.deleteItem(itemID: itemID)).value
    }

    // MARK: - Sets

    /// Resolves one Set to its current pool of candidate items, per
    /// CONTEXT.md: a Series pools its unwatched episodes; a BoxSet or
    /// Playlist pools all its unwatched children (movies and episodes
    /// alike); a Movie is its own single-item pool. The Set's own item
    /// rides along for name and artwork; a Set whose item is gone from the
    /// server resolves as ``SetPool/Status-swift.enum/missing`` with no item.
    func resolveSet(_ reference: SetReference) async throws -> SetResolution {
        let userId = try requireUserId()

        // Existence check doubles as the Movie pool's own data.
        let root: BaseItemDto
        do {
            root = try await apiClient.send(Paths.getItem(itemID: reference.id, userID: userId)).value
        } catch APIError.unacceptableStatusCode(404) {
            return SetResolution(
                item: nil,
                pool: SetPool(reference: reference, status: .missing, items: [])
            )
        }

        switch reference.kind {
        case .movie:
            let played = root.userData?.isPlayed ?? false
            return SetResolution(
                item: root,
                pool: SetPool(
                    reference: reference,
                    status: played ? .exhausted : .available,
                    items: played ? [] : [CandidateItem(root)]
                )
            )

        case .series:
            let items = try await unwatchedChildren(
                parentId: reference.id,
                types: [.episode],
                userId: userId
            )
            return SetResolution(item: root, pool: pool(reference: reference, from: items))

        case .boxSet:
            // A collection's pool is every unwatched leaf under it — the
            // movies it holds and the episodes of the shows it holds.
            let items = try await unwatchedChildren(
                parentId: reference.id,
                types: [.movie, .episode],
                userId: userId
            )
            return SetResolution(item: root, pool: pool(reference: reference, from: items))

        case .playlist:
            // A playlist's pool is its own unwatched items, in its order.
            let items = try await playlistItems(playlistID: reference.id)
                .filter { !($0.userData?.isPlayed ?? false) }
                .map(CandidateItem.init)
            return SetResolution(item: root, pool: pool(reference: reference, from: items))
        }
    }

    /// The unwatched children of `parentId` of the given item types, gathered
    /// recursively and paged.
    private func unwatchedChildren(
        parentId: String,
        types: [ItemType],
        userId: String
    ) async throws -> [CandidateItem] {
        let items: [BaseItemDto] = try await paginate { startIndex, pageSize in
            let result = try await getItems(
                parentId: parentId,
                includeItemTypes: types,
                recursive: true,
                filters: [.isUnplayed],
                startIndex: startIndex,
                limit: pageSize,
                fields: Self.orderingFields
            )
            return result.items ?? []
        }
        return items.map(CandidateItem.init)
    }

    /// Walks a paged Jellyfin query to its end: fetches 200 at a time until
    /// the server returns a short page, gathering every item.
    private func paginate(
        _ page: @Sendable (_ startIndex: Int, _ pageSize: Int) async throws -> [BaseItemDto]
    ) async throws -> [BaseItemDto] {
        var items: [BaseItemDto] = []
        var startIndex = 0
        let pageSize = 200
        while true {
            let batch = try await page(startIndex, pageSize)
            items.append(contentsOf: batch)
            if batch.count < pageSize { break }
            startIndex += pageSize
        }
        return items
    }

    private func pool(reference: SetReference, from items: [CandidateItem]) -> SetPool {
        let valid = items.filter { !$0.id.isEmpty }
        return SetPool(
            reference: reference,
            status: valid.isEmpty ? .exhausted : .available,
            items: valid
        )
    }

    /// A page of library items of one type, for the Set picker — searched
    /// when `searchTerm` is given, sorted by name. `mediaTypes` narrows
    /// e.g. the Playlists tab to video playlists: JFTV is a video app, so
    /// an audio playlist is never a Set.
    func libraryItems(
        types: [ItemType],
        mediaTypes: [MediaType]? = nil,
        searchTerm: String? = nil,
        startIndex: Int = 0,
        limit: Int = 60
    ) async throws -> [BaseItemDto] {
        let result = try await getItems(
            includeItemTypes: types,
            mediaTypes: mediaTypes,
            recursive: true,
            sortBy: [.sortName],
            sortOrder: .ascending,
            searchTerm: searchTerm,
            startIndex: startIndex,
            limit: limit,
            fields: [.primaryImageAspectRatio]
        )
        return result.items ?? []
    }
}

/// The literal tag that marks a playlist as managed, kept in one place so
/// the string is never mistyped between writing and reading it.
enum ManagedPlaylistTag {
    static let name = "jftv"
}

/// What one Set currently is on the server: the Set's own item (for name
/// and artwork; `nil` when the Set is missing) and its resolved pool.
struct SetResolution: Sendable {
    let item: BaseItemDto?
    let pool: SetPool
}
