import SwiftUI

/// The home screen: the playlists of the signed-in account.
///
/// Managed Playlists — the ones this device keeps fresh — lead in their
/// own section; every other video playlist on the server follows. Each
/// playlist shows as a portrait poster in an adaptive grid, from iPhone to
/// iPad.
///
/// The toolbar's refresh button runs the global Refresh: every managed
/// playlist, one after another, under a "Refreshing x/y lists" banner.
/// Pull-to-refresh only re-reads the server — it never runs the algorithm.
struct HomeView: View {
    @Environment(SessionStore.self) private var session
    @Environment(ManagedPlaylistStore.self) private var store
    @State private var model = HomeModel()
    @State private var isPresentingCreate = false
    /// The playlist whose Delete confirmation is up.
    @State private var playlistPendingDelete: PlaylistSummary?
    /// The playlist whose Change Cover Art sheet is up.
    @State private var playlistPendingCoverArt: PlaylistSummary?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if model.isRefreshingAll {
                    refreshBanner
                }
                if !model.managed.isEmpty {
                    PosterSection(title: "Managed") {
                        ForEach(model.managed) { playlist in
                            card(playlist)
                        }
                    }
                }

                PosterSection(title: "Playlists") {
                    ForEach(model.unmanaged) { playlist in
                        card(playlist)
                    }
                }
            }
            .padding()
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("JFTV")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    Task { await model.refreshAll(session: session, store: store) }
                } label: {
                    Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                }
                .disabled(model.isRefreshingAll || model.managed.isEmpty)
                .accessibilityLabel("Refresh Managed Playlists")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isPresentingCreate = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New Managed Playlist")
            }
            ToolbarItem(placement: .topBarTrailing) {
                AccountMenu()
            }
        }
        .sheet(isPresented: $isPresentingCreate) {
            CreatePlaylistSheet { _ in
                // The sheet already ran the new playlist's first Refresh,
                // so one reload shows it filled, with artwork.
                Task { await model.reload(session: session, store: store) }
            }
        }
        .sheet(item: $playlistPendingCoverArt) { playlist in
            CoverArtSheet(
                playlistID: playlist.id,
                playlistName: playlist.name,
                currentArtworkURL: playlist.artworkURL
            ) {
                // Reload so the card picks up the freshly uploaded cover; the
                // server returns a new image tag, so the artwork URL changes.
                Task { await model.reload(session: session, store: store) }
            }
        }
        .refreshable { await model.reload(session: session, store: store) }
        .task { await model.reload(session: session, store: store) }
        // Configurations arriving from the user's other devices (iCloud
        // sync) land after the launch reload — re-join when they do.
        .onChange(of: store.revision) {
            Task { await model.reload(session: session, store: store) }
        }
        .confirmationDialog(
            "Delete “\(playlistPendingDelete?.name ?? "")”?",
            isPresented: Binding(
                get: { playlistPendingDelete != nil },
                set: { if !$0 { playlistPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                guard let playlist = playlistPendingDelete else { return }
                playlistPendingDelete = nil
                Task { await model.delete(playlist, session: session, store: store) }
            }
            Button("Cancel", role: .cancel) { playlistPendingDelete = nil }
        } message: {
            if playlistPendingDelete?.isManaged == true {
                Text("The playlist is deleted from your Jellyfin server, and JFTV stops managing it. Media files are untouched.")
            } else {
                Text("The playlist is deleted from your Jellyfin server. Media files are untouched.")
            }
        }
        .alert(
            "Some Playlists Couldn’t Be Refreshed",
            isPresented: Binding(
                get: { !model.refreshFailures.isEmpty },
                set: { if !$0 { model.dismissFailures() } }
            )
        ) {
            Button("OK", role: .cancel) { model.dismissFailures() }
        } message: {
            Text(model.refreshFailures.joined(separator: "\n"))
        }
        .overlay {
            if model.isLoading && !model.hasAnyPlaylists {
                ProgressView()
            } else if model.loadErrorMessage != nil && !model.hasAnyPlaylists {
                ContentUnavailableView {
                    Label("Couldn’t Load Playlists", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(model.loadErrorMessage ?? "")
                } actions: {
                    Button("Try Again") { Task { await model.reload(session: session, store: store) } }
                }
            } else if !model.hasAnyPlaylists && !model.isLoading && model.loadErrorMessage == nil {
                ContentUnavailableView {
                    Label("No Playlists", systemImage: "tv")
                } description: {
                    Text("Create a managed playlist, or add playlists on your Jellyfin server — they will appear here.")
                } actions: {
                    Button("New Managed Playlist") { isPresentingCreate = true }
                }
            }
        }
    }

    /// "(spinner) Refreshing x/y lists" at the top of the screen while the
    /// global Refresh runs.
    private var refreshBanner: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("Refreshing \(model.refreshCompleted)/\(model.refreshTotal) lists")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func card(_ playlist: PlaylistSummary) -> some View {
        NavigationLink(value: playlist) {
            PlaylistPosterCard(
                name: playlist.name,
                summary: playlist.managedCaption,
                artworkURL: playlist.artworkURL
            )
        }
        .buttonStyle(.plain)
        .contextMenu { contextMenu(for: playlist) }
    }

    @ViewBuilder
    private func contextMenu(for playlist: PlaylistSummary) -> some View {
        if playlist.isManaged {
            Button {
                Task { await model.refreshOne(playlist.id, session: session, store: store) }
            } label: {
                Label("Refresh", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
            }
            .disabled(model.isRefreshingAll)
            coverArtButton(playlist)
            Button(role: .destructive) {
                playlistPendingDelete = playlist
            } label: {
                Label("Delete", systemImage: "trash")
            }
        } else {
            // Adopt is offered only on playlists carrying the jftv tag —
            // the tag stands in for "this came from JFTV" (ADR-0003).
            if playlist.isAdoptable {
                Button {
                    model.adopt(playlist, session: session, store: store)
                } label: {
                    Label("Adopt", systemImage: "square.and.arrow.down")
                }
            }
            coverArtButton(playlist)
            Button(role: .destructive) {
                playlistPendingDelete = playlist
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    /// Cover art can change on any playlist, managed or not: the write goes to
    /// the server item itself, and a playlist the user cannot edit simply
    /// reports the refusal inside the sheet.
    private func coverArtButton(_ playlist: PlaylistSummary) -> some View {
        Button {
            playlistPendingCoverArt = playlist
        } label: {
            Label("Change Cover Art", systemImage: "photo")
        }
    }
}

/// A titled section of the home screen: a heading above a grid of posters.
private struct PosterSection<Content: View>: View {
    let title: String
    private let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3.weight(.semibold))
            LazyVGrid(columns: columns, spacing: 16) {
                content
            }
        }
    }

    /// Posters at least ~140pt wide; the grid takes as many columns as fit.
    private let columns = [GridItem(.adaptive(minimum: 140), spacing: 16)]
}

/// One playlist as a portrait poster: a large cover with its name beneath
/// and, for a managed playlist, what it holds.
private struct PlaylistPosterCard: View {
    let name: String
    let summary: String?
    let artworkURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            PosterArtwork(artworkURL: artworkURL)
            Text(name)
                .font(.subheadline)
                .lineLimit(2)
            if let summary {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }
}
