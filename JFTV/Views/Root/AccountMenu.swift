import SwiftUI

/// A toolbar menu showing the signed-in user, with a Sign Out action.
///
/// Signing out offers to keep the Managed Playlist configurations for the
/// account (default on); with "Keep data" off, the configurations of the
/// account being signed out are wiped on every device — a local-only wipe
/// would be resurrected by iCloud sync (ADR-0004). Other accounts' stay.
/// Server playlists keep their `jftv` tag either way, so they can be
/// adopted again later.
struct AccountMenu: View {
    @Environment(SessionStore.self) private var session
    @Environment(ManagedPlaylistStore.self) private var managedPlaylists

    @State private var isConfirmingSignOut = false
    @State private var keepData = true

    var body: some View {
        Menu {
            if let user = session.currentUser {
                Section {
                    Text("User: \(user.name)")
                }
                Section {
                    Text("Server: \(user.serverName ?? "-")")
                    Text("Address: \(user.serverURL.host() ?? "-")")
                }
            }
            Button(role: .destructive) {
                isConfirmingSignOut = true
            } label: {
                Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
            }
        } label: {
            Label("Account", systemImage: "person.crop.circle")
        }
        .confirmationDialog("Sign out of \(session.currentUser?.name ?? "this account")?", isPresented: $isConfirmingSignOut, titleVisibility: .visible) {
            Toggle("Keep data", isOn: $keepData)
            Button("Sign Out", role: .destructive) { signOut() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sign-out removes the saved sign-in from iCloud, so your other devices sign out too. With “Keep data” off, JFTV forgets the managed playlists it holds for this account on all your devices. The playlists themselves stay on your server and can be adopted again.")
        }
    }

    private func signOut() {
        if !keepData, let user = session.currentUser {
            managedPlaylists.removeAll(serverID: user.serverId, userID: user.id)
        }
        keepData = true
        session.signOut()
    }
}
