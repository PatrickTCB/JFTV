import Foundation
import JellyfinAPI

/// One item currently in a managed playlist, as the planner sees it: the
/// media item, the playlist entry that holds it (removals address entries,
/// not items), and whether the user has played it.
struct PlaylistEntry: Sendable, Hashable {
    let itemID: String
    /// The playlist's own entry id for this item (`PlaylistItemId`) — what
    /// RemoveItemFromPlaylist wants.
    let entryID: String
    let isPlayed: Bool
}

/// What one Set can contribute right now, resolved from the server before
/// planning a Refresh.
struct SetPool: Sendable, Hashable {
    enum Status: Sendable, Hashable {
        /// The Set exists and has unwatched items.
        case available
        /// The Set exists but everything in it is watched (an Exhausted Set).
        case exhausted
        /// The Set's item no longer exists on the server (a Missing Set).
        case missing
    }

    let reference: SetReference
    let status: Status
    /// The Set's unwatched items under Global Ordering — empty unless
    /// `available`.
    let items: [CandidateItem]

    /// Whether this Set can contribute an item to a Refresh.
    var canContribute: Bool { status == .available && !items.isEmpty }
}

/// The outcome of planning one Refresh — everything the executor needs, as
/// plain data, so the algorithm is testable without a server.
struct RefreshPlan: Sendable, Hashable {
    /// Playlist entry ids to remove — every item when Remove Unwatched is
    /// on, only the watched ones when it is off.
    let removals: [String]
    /// Media item ids that survive, unwatched — empty when Remove Unwatched
    /// is on.
    let survivors: [String]
    /// Media item ids to add, drawn from Sets.
    let additions: [String]
    /// The Rebuild order: survivors and additions shuffled together.
    let finalOrder: [String]
}

/// The Refresh algorithm (CONTEXT.md), as pure planning: watched items out
/// — and, with Remove Unwatched on, everything else too — one Next Item
/// each from a random selection of eligible Sets up to the room under the
/// Item Limit, everything shuffled into the Rebuild order.
enum RefreshPlanner {
    /// Plans a Refresh.
    ///
    /// - `entries`: the playlist's current items, in their current order.
    /// - `pools`: every Set of the configuration, resolved from the server.
    /// - `itemLimit`: the cap the playlist fills toward.
    /// - `removesUnwatched`: the playlist's Remove Unwatched setting — on
    ///   makes the Refresh a fresh draw of the whole playlist; off keeps
    ///   unwatched items and tops up around them.
    static func plan(
        entries: [PlaylistEntry],
        pools: [SetPool],
        itemLimit: Int,
        removesUnwatched: Bool,
        using rng: inout some RandomNumberGenerator
    ) -> RefreshPlan {
        // 1. Watched items always leave. With Remove Unwatched on, every
        //    item leaves — each Refresh is a fresh draw, not a top-up.
        let removals = entries.filter { removesUnwatched || $0.isPlayed }.map(\.entryID)
        let survivors = removesUnwatched ? [] : entries.filter { !$0.isPlayed }.map(\.itemID)

        // 2. The room the Item Limit leaves.
        let room = max(0, itemLimit - survivors.count)

        // 3. Eligible Sets: able to contribute, and not already represented
        //    by a surviving unwatched item of their own. (With Remove
        //    Unwatched on nothing survives, so no Set is held back.)
        let survivorIDs = Set(survivors)
        let eligible = pools.filter { pool in
            guard pool.canContribute else { return false }
            return !pool.items.contains { survivorIDs.contains($0.id) }
        }

        // Shuffle the eligible Sets, take up to `room` of them, one Next
        // Item each — deduplicated against the survivors and each other, so
        // a show inside two Sets never lands twice.
        //
        // A Set whose Next Item is already taken (it duplicates a survivor,
        // or an earlier Set drew the same item) simply contributes nothing
        // this Refresh; we never fall through to its second-earliest item.
        // That's deliberate: one Next Item per Set per Refresh is the
        // rotation model, so a Refresh is a single pass, not a fill loop —
        // a Set held back here gets its turn on a later Refresh.
        var chosen = eligible
        chosen.shuffle(using: &rng)
        var additions: [String] = []
        var takenIDs = survivorIDs
        for pool in chosen {
            guard additions.count < room else { break }
            guard let next = GlobalOrdering.nextItem(in: pool.items) else { continue }
            guard !takenIDs.contains(next.id) else { continue }
            takenIDs.insert(next.id)
            additions.append(next.id)
        }

        // 4. Merge and shuffle: the Rebuild order.
        var finalOrder = survivors + additions
        finalOrder.shuffle(using: &rng)

        return RefreshPlan(
            removals: removals,
            survivors: survivors,
            additions: additions,
            finalOrder: finalOrder
        )
    }
}