import Foundation

/// Owns the process-wide service graph, so there is one of each service per
/// process whichever surface reaches them first. The scene hands these exact
/// instances to the environment; the app itself only holds on to their owner.
@MainActor
final class AppServices {
    static let shared = AppServices()

    let session = SessionStore()
    /// The canonical record of the user's Managed Playlists (ADR-0001),
    /// synced through their iCloud (ADR-0004). A store that cannot be opened
    /// (no Application Support, unwritable) falls back to a throwaway
    /// in-memory one — unsynced — rather than blocking the app.
    let managedPlaylists: ManagedPlaylistStore

    private init() {
        // Restoring here rather than in the app's `onAppear` puts the saved
        // session in place at process start, foreground launch or background.
        session.restore()
        managedPlaylists = (try? ManagedPlaylistStore(sync: UbiquitousConfigSync())) ?? AppServices.fallbackStore()
    }

    private static func fallbackStore() -> ManagedPlaylistStore {
        do {
            return try ManagedPlaylistStore(
                directoryURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("JFTV-managed-playlists", isDirectory: true)
            )
        } catch {
            fatalError("JFTV could not open any managed-playlist store: \(error)")
        }
    }
}
