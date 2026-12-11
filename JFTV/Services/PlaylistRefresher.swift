import Foundation
import Get
import JellyfinAPI
import OSLog

private let refreshLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "app.coffey.JFTV",
    category: "Refresh"
)

/// Executes Refreshes against the server: resolves each Set's pool, plans
/// with ``RefreshPlanner``, applies the plan, and rebuilds the playlist.
///
/// Server errors in the 500 range are waited out and retried with
/// exponential backoff (1s, 2s, 4s, 8s between attempts); after the fifth
/// failed request the error surfaces to the user. Any non-500 error
/// surfaces immediately. ``RefreshError`` messages describe the operation,
/// never the playlist — callers name the playlist in what they show.
struct PlaylistRefresher: Sendable {
    let client: JellyfinService

    /// Backoff waits between the five attempts allowed per request.
    static let retryWaits: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8)]

    enum RefreshError: LocalizedError, Sendable, Equatable {
        case server(String)
        case other(String)

        var errorDescription: String? {
            switch self {
            case .server(let message): return message
            case .other(let message): return message
            }
        }
    }

    /// Refreshes one managed playlist end to end and returns what changed,
    /// for progress and error reporting.
    func refresh(config: ManagedPlaylistConfig) async throws -> RefreshPlan {
        let playlistID = config.playlistID

        let entries = try await retrying("read the playlist’s items") {
            try await client.playlistEntries(playlistID: playlistID)
        }

        // Resolve every Set concurrently — each is an independent query.
        let pools: [SetPool] = try await withThrowingTaskGroup(of: SetResolution.self) { group in
            for reference in config.sets {
                group.addTask {
                    do {
                        return try await client.resolveSet(reference)
                    } catch APIError.unacceptableStatusCode(404) {
                        return SetResolution(
                            item: nil,
                            pool: SetPool(reference: reference, status: .missing, items: [])
                        )
                    }
                }
            }
            var resolved: [SetResolution] = []
            for try await resolution in group { resolved.append(resolution) }
            // Keep the configuration's own order for stable logging/debugging.
            let byID = Dictionary(uniqueKeysWithValues: resolved.map { ($0.pool.reference.id, $0.pool) })
            return config.sets.compactMap { byID[$0.id] }
        }

        var rng = SystemRandomNumberGenerator()
        let plan = RefreshPlanner.plan(
            entries: entries,
            pools: pools,
            itemLimit: config.itemLimit,
            removesUnwatched: config.removesUnwatched,
            using: &rng
        )

        // Apply: removals out, then the drawn items in. With nothing
        // surviving (Remove Unwatched on), adding in the plan's shuffled
        // order is the whole Rebuild — Jellyfin appends in the order given.
        // With survivors, the additions are appended and every item is
        // moved into the shuffled order.
        try await retrying(plan.survivors.isEmpty ? "clear the playlist" : "remove watched items") {
            try await client.removeEntriesFromPlaylist(playlistID: playlistID, entryIDs: plan.removals)
        }
        if plan.survivors.isEmpty {
            try await retrying("add new items") {
                try await client.addItemsToPlaylist(playlistID: playlistID, itemIDs: plan.finalOrder)
            }
        } else {
            try await retrying("add new items") {
                try await client.addItemsToPlaylist(playlistID: playlistID, itemIDs: plan.additions)
            }
            try await rebuild(playlistID: playlistID, finalOrder: plan.finalOrder)
        }

        refreshLogger.info("Refreshed \(playlistID, privacy: .public): -\(plan.removals.count) +\(plan.additions.count)")
        return plan
    }

    /// The Rebuild when items survive: walk the shuffled order and move
    /// each item to its position. Moves address playlist *entry* ids, and
    /// the additions have none until they are in the list — so the entries
    /// are read back after the add, mapped by media id, then moved one by
    /// one (each move depends on the list state the last one left).
    private func rebuild(playlistID: String, finalOrder: [String]) async throws {
        guard !finalOrder.isEmpty else { return }
        let entries = try await retrying("read the playlist back") {
            try await client.playlistEntries(playlistID: playlistID)
        }
        var entryIDByItemID: [String: String] = [:]
        for entry in entries where entryIDByItemID[entry.itemID] == nil {
            entryIDByItemID[entry.itemID] = entry.entryID
        }
        for (index, itemID) in finalOrder.enumerated() {
            guard let entryID = entryIDByItemID[itemID] else { continue }
            try await retrying("reorder the playlist") {
                try await client.movePlaylistItem(playlistID: playlistID, entryID: entryID, newIndex: index)
            }
        }
    }

    /// Runs `work`, retrying 500-level server failures with exponential
    /// backoff. After the fifth failed request — or immediately for any
    /// other error — throws a user-facing ``RefreshError``.
    private func retrying<T: Sendable>(
        _ description: String,
        _ work: @Sendable () async throws -> T
    ) async throws -> T {
        var attempts = 0
        while true {
            attempts += 1
            do {
                return try await work()
            } catch APIError.unacceptableStatusCode(let statusCode) where (500...599).contains(statusCode) {
                guard attempts <= Self.retryWaits.count else {
                    throw RefreshError.server("The server kept failing while JFTV tried to \(description). It may be overloaded — try again later.")
                }
                let wait = Self.retryWaits[attempts - 1]
                refreshLogger.warning("Server \(statusCode) while trying to \(description, privacy: .public); attempt \(attempts), waiting \(wait)")
                try await Task.sleep(for: wait)
            } catch {
                if error.isCancellation { throw error }
                throw RefreshError.other("JFTV couldn’t \(description): \(error.userFacingMessage)")
            }
        }
    }
}
