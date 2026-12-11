import SwiftUI

/// The Sets tab of a managed playlist: the configuration surface (the Item
/// Limit, Remove Unwatched, and the Sets themselves — add with "+", remove
/// with swipe).
///
/// Each Set row shows its current state: an Exhausted Set is dimmed with a
/// checkmark, a Missing Set dimmed with a questionmark, and neither is ever
/// removed automatically — only the user removes Sets.
struct SetsTab: View {
    @Bindable var model: PlaylistDetailModel
    @Binding var isPresentingSetPicker: Bool
    let store: ManagedPlaylistStore

    var body: some View {
        List {
            Section {
                HStack {
                    Text("Item Limit")
                    Spacer()
                    Stepper(
                        value: Binding(
                            get: { model.config?.itemLimit ?? ManagedPlaylistConfig.defaultItemLimit },
                            set: { model.setItemLimit($0, store: store) }
                        ),
                        in: ManagedPlaylistConfig.minimumItemLimit...Int.max
                    ) {
                        Text("\(model.config?.itemLimit ?? ManagedPlaylistConfig.defaultItemLimit)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            } footer: {
                Text("The cap this playlist fills toward — one item per Set per Refresh.")
            }

            Section {
                Toggle(
                    "Remove Unwatched on Refresh",
                    isOn: Binding(
                        get: { model.config?.removesUnwatched ?? ManagedPlaylistConfig.defaultRemovesUnwatched },
                        set: { model.setRemovesUnwatched($0, store: store) }
                    )
                )
            } footer: {
                Text("On: every Refresh empties the playlist and draws fresh, so a list built from many Sets rotates instead of holding the same items until they're watched. Off: unwatched items stay, and the playlist fills toward its limit over several Refreshes.")
            }

            Section {
                ForEach(model.setRows) { row in
                    SetRowView(row: row)
                }
                .onDelete { offsets in
                    // Capture the references first: removing mutates the
                    // rows, so the offsets go stale after the first one.
                    let references = offsets.map { model.setRows[$0].reference }
                    for reference in references {
                        model.removeSet(reference, store: store)
                    }
                }
            } header: {
                Text("Sets")
            } footer: {
                Text("Each Set contributes at most one unwatched item per Refresh — the earliest by premiere date. Dimmed Sets with a checkmark are exhausted; a questionmark means the item no longer exists on the server.")
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if model.setRows.isEmpty && !model.isLoading {
                ContentUnavailableView {
                    Label("No Sets", systemImage: "square.stack.3d.up")
                } description: {
                    Text("Add shows, collections, movies, or playlists to draw items from.")
                } actions: {
                    Button("Add Sets") { isPresentingSetPicker = true }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    isPresentingSetPicker = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Sets")
            }
        }
    }
}

/// One Set row: thumbnail, name, kind, and its state badge.
private struct SetRowView: View {
    let row: SetRow

    var body: some View {
        HStack(spacing: 12) {
            ThumbnailArtwork(artworkURL: row.artworkURL)
                .opacity(row.status == .available ? 1 : 0.4)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                    .lineLimit(2)
                Text(row.kindLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .opacity(row.status == .available ? 1 : 0.5)
            Spacer()
            switch row.status {
            case .available:
                EmptyView()
            case .exhausted:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel("Exhausted")
            case .missing:
                Image(systemName: "questionmark.circle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Missing from server")
            }
        }
        .padding(.vertical, 2)
    }
}
