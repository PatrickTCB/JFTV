import SwiftUI
import JellyfinAPI

/// The Set picker's content: TV / Collections / Movies / Playlists tabs,
/// each a searchable paged list with multi-select. Already-added Sets —
/// and, in a managed playlist's own picker, the playlist itself — never
/// appear. Embedded in the create sheet and in ``SetPickerSheet`` alike.
struct SetPickerContent: View {
    /// Item ids that must not show: the Sets already in the configuration.
    let existingSetIDs: Set<String>
    /// The playlist being configured, excluded so it can't become a Set of
    /// itself.
    let excludingPlaylistID: String?

    @Environment(SessionStore.self) private var session
    @Bindable var model: SetPickerModel

    private var excludedIDs: Set<String> {
        var ids = existingSetIDs
        if let excludingPlaylistID { ids.insert(excludingPlaylistID) }
        return ids
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Type", selection: $model.kind) {
                Text("TV").tag(SetKind.series)
                Text("Collections").tag(SetKind.boxSet)
                Text("Movies").tag(SetKind.movie)
                Text("Playlists").tag(SetKind.playlist)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)

            List {
                ForEach(model.items, id: \.id) { item in
                    row(for: item)
                }
                if model.canLoadMore {
                    Button("Load More") {
                        guard let client else { return }
                        Task { await model.loadMore(client: client, excludingIDs: excludedIDs) }
                    }
                }
            }
            .listStyle(.plain)
            .searchable(text: $model.searchTerm, prompt: "Search")
            .overlay {
                if model.isLoading && model.items.isEmpty {
                    ProgressView()
                } else if let message = model.loadErrorMessage, model.items.isEmpty {
                    ContentUnavailableView {
                        Label("Couldn’t Load", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Try Again") { Task { await reload() } }
                    }
                } else if model.items.isEmpty && !model.isLoading {
                    ContentUnavailableView.search(text: model.searchTerm)
                }
            }
        }
        // Reload on first appearance and whenever the tab or search term
        // changes; the task's identity is what re-runs it.
        .task(id: SearchState(kind: model.kind, term: model.searchTerm)) {
            await reload()
        }
    }

    private var client: JellyfinService? { session.client }

    /// The reload identity: a search pause, so typing doesn't fire a
    /// request per character.
    private struct SearchState: Equatable {
        let kind: SetKind
        let term: String
    }

    private func reload() async {
        guard let client else { return }
        // Small debounce for search typing; instant for tab switches.
        if !model.searchTerm.isEmpty {
            try? await Task.sleep(for: .milliseconds(300))
            if Task.isCancelled { return }
        }
        await model.loadFirstPage(client: client, excludingIDs: excludedIDs)
    }

    private func row(for item: BaseItemDto) -> some View {
        let itemID = item.id ?? ""
        let selected = model.isSelected(itemID)
        return Button {
            model.toggle(itemID)
        } label: {
            HStack(spacing: 12) {
                ThumbnailArtwork(artworkURL: session.client?.artworkURL(for: item, size: 200))
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name ?? "")
                        .lineLimit(2)
                        .foregroundStyle(.primary)
                    Text(model.kind.subtitle(productionYear: item.productionYear))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The add-Sets picker as a modal sheet — presented from a managed
/// playlist's Sets tab.
struct SetPickerSheet: View {
    let existingSetIDs: Set<String>
    let excludingPlaylistID: String?
    /// Called with everything ticked when the user taps Add.
    let onAdd: ([SetDraft]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var model = SetPickerModel()

    var body: some View {
        NavigationStack {
            SetPickerContent(
                existingSetIDs: existingSetIDs,
                excludingPlaylistID: excludingPlaylistID,
                model: model
            )
            .navigationTitle("Add Sets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        onAdd(model.selectedDrafts())
                        dismiss()
                    }
                    .disabled(model.selection.isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(!model.selection.isEmpty)
    }
}
