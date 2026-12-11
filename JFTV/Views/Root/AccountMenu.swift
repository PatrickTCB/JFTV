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
                keepData = true
                isConfirmingSignOut = true
            } label: {
                Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
            }
        } label: {
            Label("Account", systemImage: "person.crop.circle")
        }
        .sheet(isPresented: $isConfirmingSignOut) {
            SignOutSheet(
                userName: session.currentUser?.name ?? "this account",
                keepData: $keepData,
                onSignOut: signOut
            )
        }
    }

    private func signOut() {
        if !keepData, let user = session.currentUser {
            managedPlaylists.removeAll(serverID: user.serverId, userID: user.id)
        }
        session.signOut()
    }
}

/// The sign-out confirmation as a compact sheet. A `confirmationDialog`
/// can't host the "Keep data" toggle — iOS action sheets render buttons
/// only — so the choice lives in a real sheet instead. Signing out tears
/// down the signed-in view tree, which dismisses this sheet with it.
private struct SignOutSheet: View {
    let userName: String
    @Binding var keepData: Bool
    var onSignOut: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Keep data", isOn: $keepData)
                } footer: {
                    Text("With “Keep data” off, JFTV forgets the managed playlists it holds for this account on all your devices. The playlists themselves stay on your server and can be adopted again.")
                }
                Section {
                    Button(role: .destructive) {
                        onSignOut()
                    } label: {
                        Text("Sign Out")
                            .frame(maxWidth: .infinity)
                    }
                } footer: {
                    Text("Sign-out removes the saved sign-in from iCloud, so your other devices sign out too.")
                }
            }
            .navigationTitle("Sign out of \(userName)?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
