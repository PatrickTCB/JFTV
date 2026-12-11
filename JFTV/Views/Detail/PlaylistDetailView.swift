import Get
import JellyfinAPI
import SwiftUI

/// One playlist's detail screen.
///
/// A Managed Playlist shows a Picker with two tabs — Sets (the pools new
/// items are drawn from, and the Item Limit) and Items (the playlist's
/// contents). An unmanaged playlist shows Items only, with no Picker at
/// all.
struct PlaylistDetailView: View {
    @Environment(SessionStore.self) private var session
    @Environment(ManagedPlaylistStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var model: PlaylistDetailModel
    @State private var tab: DetailTab = .sets
    @State private var isPresentingSetPicker = false
    @State private var isConfirmingDelete = false

    /// The playlist's display name — the server's current name once known,
    /// falling back to what the card brought along.
    let fallbackName: String

    private enum DetailTab: String, CaseIterable {
        case sets = "Sets"
        case items = "Items"
    }

    init(playlist: PlaylistSummary) {
        self.fallbackName = playlist.name
        _model = State(initialValue: PlaylistDetailModel(playlistID: playlist.id))
        // Unmanaged playlists have no Sets tab to land on.
        _tab = State(initialValue: playlist.isManaged ? .sets : .items)
    }

    var body: some View {
        Group {
            if model.isManaged {
                VStack(spacing: 0) {
                    Picker("View", selection: $tab) {
                        ForEach(DetailTab.allCases, id: \.self) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)

                    switch tab {
                    case .sets:
                        SetsTab(model: model, isPresentingSetPicker: $isPresentingSetPicker, store: store)
                    case .items:
                        ItemsTab(model: model, session: session)
                    }
                }
            } else {
                ItemsTab(model: model, session: session)
            }
        }
        .navigationTitle(model.config?.name.isEmpty == false ? model.config!.name : fallbackName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if model.isManaged {
                ToolbarItem(placement: .topBarTrailing) {
                    if model.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button {
                            Task { await model.refresh(session: session, store: store) }
                        } label: {
                            Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90")
                        }
                        .accessibilityLabel("Refresh Playlist")
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: .destructive) {
                        isConfirmingDelete = true
                    } label: {
                        Label("Delete Playlist", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog(
            "Delete “\(model.config?.name ?? fallbackName)”?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task { await deletePlaylist() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if model.isManaged {
                Text("The playlist is deleted from your Jellyfin server, and JFTV stops managing it. Media files are untouched.")
            } else {
                Text("The playlist is deleted from your Jellyfin server. Media files are untouched.")
            }
        }
        .sheet(isPresented: $isPresentingSetPicker) {
            SetPickerSheet(existingSetIDs: Set(model.setRows.map(\.reference.id)), excludingPlaylistID: model.playlistID) { drafts in
                model.addSets(drafts.map(\.reference), store: store)
                Task { await model.load(session: session, store: store) }
            }
        }
        .alert(
            "Something Went Wrong",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.dismissError() } }
            )
        ) {
            Button("OK", role: .cancel) { model.dismissError() }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .task { await model.load(session: session, store: store) }
        // Configuration edits arriving from the user's other devices
        // (iCloud sync) re-load the detail screen too.
        .onChange(of: store.revision) {
            Task { await model.load(session: session, store: store) }
        }
    }

    private func deletePlaylist() async {
        guard let client = session.client, let user = session.currentUser else { return }
        do {
            try await client.deleteItem(itemID: model.playlistID)
        } catch APIError.unacceptableStatusCode(404) {
            // Already gone; the local record still goes.
        } catch {
            guard !error.isCancellation else { return }
            model.errorMessage = error.userFacingMessage
            return
        }
        store.remove(playlistID: model.playlistID, serverID: user.serverId, userID: user.id)
        dismiss()
    }
}
