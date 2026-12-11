import SwiftUI

/// The Items tab: the playlist's contents, in order. Shared by managed and
/// unmanaged playlists. Items can be reordered by long-press drag and
/// removed by swipe — removal means "not right now", and the next Refresh
/// may draw an unwatched item straight back.
struct ItemsTab: View {
    @Bindable var model: PlaylistDetailModel
    let session: SessionStore

    var body: some View {
        List {
            ForEach(model.itemRows) { row in
                HStack(spacing: 12) {
                    ThumbnailArtwork(artworkURL: row.artworkURL)
                        .opacity(row.isPlayed ? 0.4 : 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name)
                            .lineLimit(2)
                            .strikethrough(row.isPlayed, color: .secondary)
                        if let subtitle = row.subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .onMove { indices, newOffset in
                Task { await model.moveItems(fromOffsets: indices, toOffset: newOffset, session: session) }
            }
            .onDelete { offsets in
                let rows = offsets.map { model.itemRows[$0] }
                Task {
                    for row in rows {
                        await model.removeItem(row, session: session)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .overlay {
            if model.itemRows.isEmpty && !model.isLoading {
                ContentUnavailableView {
                    Label("No Items", systemImage: "tray")
                } description: {
                    if model.isManaged {
                        Text("Refresh the playlist to draw the next unwatched items from its Sets.")
                    } else {
                        Text("Items added to this playlist on your Jellyfin server will appear here.")
                    }
                }
            }
        }
    }
}
