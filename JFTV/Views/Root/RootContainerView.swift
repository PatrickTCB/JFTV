import SwiftUI

/// Top-level view that swaps between onboarding and the signed-in app based
/// on session state. Service wiring happens in ``AppServices``; this view
/// only renders, and hosts the alerts that need to outlive the screens
/// raising them.
struct RootContainerView: View {
    @Environment(SessionStore.self) private var session

    var body: some View {
        Group {
            if session.isRestoring {
                ProgressView()
            } else if session.isSignedIn {
                NavigationStack {
                    HomeView()
                        .navigationDestination(for: PlaylistSummary.self) { playlist in
                            PlaylistDetailView(playlist: playlist)
                        }
                }
            } else {
                ServerLoginView()
            }
        }
        .alert(
            "Account Error",
            isPresented: Binding(
                get: { session.errorMessage != nil },
                set: { if !$0 { session.dismissError() } }
            )
        ) {
            Button("OK", role: .cancel) { session.dismissError() }
        } message: {
            Text(session.errorMessage ?? "")
        }
    }
}