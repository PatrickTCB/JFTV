import Foundation
import JellyfinAPI
import Observation

/// Drives the Set picker: searches and pages the library for one item
/// type at a time, tracking multi-selection so a single Add commits them
/// all as Sets. Selections accumulate across tabs — tick TV shows, switch
/// to Movies, tick more, and one Add takes them all.
@MainActor
@Observable
final class SetPickerModel {
    private(set) var items: [BaseItemDto] = []
    private(set) var isLoading = false
    private(set) var loadErrorMessage: String?

    /// Everything the user has ticked, across all tabs: id to the Set kind
    /// it was ticked under.
    private(set) var selection: [String: SetKind] = [:]

    /// Display data for everything seen, so a draft ticked on one tab still
    /// has a name after the user switches to another.
    private var displayByID: [String: (name: String, productionYear: Int?)] = [:]

    /// The type currently browsed.
    var kind: SetKind = .series {
        didSet {
            guard kind != oldValue else { return }
            searchTerm = ""
            items = []
        }
    }

    var searchTerm = ""

    /// The `startIndex` the next page fetch should use, or `nil` once the
    /// server has returned a short page and there is nothing left to load.
    private var nextPageIndex: Int?

    /// Whether a "Load More" row should show — i.e. a next page is pending.
    var canLoadMore: Bool { nextPageIndex != nil }

    /// The item types the current tab queries.
    private var itemTypes: [ItemType] { [kind.itemType] }

    /// The Playlists tab lists video playlists only — JFTV is a video app,
    /// so an audio playlist is never a Set (mirrors `getPlaylists`).
    private var mediaTypes: [MediaType]? { kind == .playlist ? [.video] : nil }

    func toggle(_ itemID: String) {
        if selection[itemID] != nil {
            selection.removeValue(forKey: itemID)
        } else {
            selection[itemID] = kind
        }
    }

    func isSelected(_ itemID: String) -> Bool {
        selection[itemID] != nil
    }

    func loadFirstPage(client: JellyfinService, excludingIDs: Set<String>) async {
        nextPageIndex = nil
        await loadPage(client: client, startIndex: 0, excludingIDs: excludingIDs, replace: true)
    }

    func loadMore(client: JellyfinService, excludingIDs: Set<String>) async {
        guard let startIndex = nextPageIndex else { return }
        await loadPage(client: client, startIndex: startIndex, excludingIDs: excludingIDs, replace: false)
    }

    private func loadPage(
        client: JellyfinService,
        startIndex: Int,
        excludingIDs: Set<String>,
        replace: Bool
    ) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await client.libraryItems(
                types: itemTypes,
                mediaTypes: mediaTypes,
                searchTerm: searchTerm.isEmpty ? nil : searchTerm,
                startIndex: startIndex,
                limit: 60
            )
            let filtered = page.filter { item in
                guard let id = item.id else { return false }
                return !excludingIDs.contains(id)
            }
            for item in filtered {
                if let id = item.id {
                    displayByID[id] = (item.name ?? id, item.productionYear)
                }
            }
            if replace { items = filtered } else { items.append(contentsOf: filtered) }
            loadErrorMessage = nil
            // More to fetch only when the server filled the page.
            nextPageIndex = page.count == 60 ? startIndex + 60 : nil
        } catch {
            guard !error.isCancellation else { return }
            loadErrorMessage = error.userFacingMessage
        }
    }

    /// Everything ticked, with the name to display it by — what the create
    /// sheet lists before the playlist exists.
    func selectedDrafts() -> [SetDraft] {
        selection.compactMap { itemID, kind in
            SetDraft(
                reference: SetReference(id: itemID, kind: kind),
                name: displayByID[itemID]?.name ?? itemID,
                productionYear: displayByID[itemID]?.productionYear
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// One ticked item in the picker, with enough to display it by.
struct SetDraft: Identifiable, Hashable, Sendable {
    let reference: SetReference
    let name: String
    let productionYear: Int?

    var id: String { reference.id }

    var subtitle: String { reference.kind.subtitle(productionYear: productionYear) }
}
