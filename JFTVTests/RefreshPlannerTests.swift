import Testing
@testable import JFTV

/// A deterministic seeded generator (Knuth's MMIX LCG). Note: a generator
/// that always returns 0 — tempting for "deterministic" tests — makes
/// `shuffle(using:)` loop forever, so the state must actually advance.
/// Tests assert membership and per-Set properties, not shuffle order.
private struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64 = 42) { state = seed }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }
}

private func entry(_ id: String, played: Bool = false) -> PlaylistEntry {
    PlaylistEntry(itemID: id, entryID: "entry-\(id)", isPlayed: played)
}

/// A candidate with a distinct ProductionYear, so Global Ordering picks it
/// deterministically (oldest year wins in an otherwise signal-free pool).
private func candidate(_ id: String, year: Int) -> CandidateItem {
    CandidateItem(id: id, productionYear: year)
}

private func pool(
    _ id: String,
    kind: SetKind = .series,
    status: SetPool.Status = .available,
    items: [CandidateItem] = []
) -> SetPool {
    SetPool(
        reference: SetReference(id: id, kind: kind),
        status: status,
        items: items
    )
}

@Suite("Refresh planner")
struct RefreshPlannerTests {
    // MARK: - Remove Unwatched on (the default): every Refresh is a fresh draw

    @Test("With Remove Unwatched on, every current item is removed")
    func allItemsAreRemoved() {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [entry("a"), entry("b", played: true), entry("c")],
            pools: [],
            itemLimit: 10,
            removesUnwatched: true,
            using: &rng
        )
        #expect(Set(plan.removals) == Set(["entry-a", "entry-b", "entry-c"]))
        #expect(plan.survivors.isEmpty)
        #expect(plan.additions.isEmpty)
    }

    @Test("With Remove Unwatched on, one item per Set up to the Item Limit")
    func oneItemPerSetUpToLimit() {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            // Current contents take no room: the limit caps the fresh draw
            // alone, since everything is removed first.
            entries: [entry("old1"), entry("old2")],
            pools: [
                pool("s1", items: [candidate("e1", year: 2001), candidate("e2", year: 2002)]),
                pool("s2", items: [candidate("f1", year: 2003)]),
                pool("s3", items: [candidate("g1", year: 2004)]),
            ],
            itemLimit: 2,
            removesUnwatched: true,
            using: &rng
        )
        // At most one item per Set, so at most 2 Sets contribute — and each
        // contributes its earliest item, never its second.
        #expect(plan.additions.count == 2)
        #expect(Set(plan.additions).isSubset(of: Set(["e1", "f1", "g1"])))
    }

    @Test("With Remove Unwatched on, a Set whose item was just removed can draw it straight back")
    func removedItemCanBeDrawnBack() {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [entry("e1")],
            pools: [pool("s1", items: [candidate("e1", year: 2001), candidate("e2", year: 2002)])],
            itemLimit: 10,
            removesUnwatched: true,
            using: &rng
        )
        #expect(plan.removals == ["entry-e1"])
        // e1 is still the Set's Next Item (its earliest unwatched), so the
        // fresh draw picks it right back up — "not right now", not "never".
        #expect(plan.additions == ["e1"])
    }

    @Test("With Remove Unwatched on, a playlist at its limit is still redrawn")
    func fullPlaylistIsRedrawn() {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [entry("a"), entry("b")],
            pools: [
                pool("s1", items: [candidate("n1", year: 2010)]),
                pool("s2", items: [candidate("n2", year: 2011)]),
            ],
            itemLimit: 2,
            removesUnwatched: true,
            using: &rng
        )
        #expect(Set(plan.removals) == Set(["entry-a", "entry-b"]))
        #expect(Set(plan.additions) == Set(["n1", "n2"]))
    }

    @Test("With Remove Unwatched on, a zero Item Limit empties the playlist and draws nothing")
    func zeroLimitDrawsNothing() {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [entry("a")],
            pools: [pool("s1", items: [candidate("n1", year: 2010)])],
            itemLimit: 0,
            removesUnwatched: true,
            using: &rng
        )
        #expect(plan.removals == ["entry-a"])
        #expect(plan.additions.isEmpty)
    }

    // MARK: - Remove Unwatched off: unwatched items survive the Refresh

    @Test("With Remove Unwatched off, watched items are removed and unwatched survive")
    func watchedItemsAreRemoved() {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [entry("w1", played: true), entry("u1"), entry("w2", played: true)],
            pools: [],
            itemLimit: 10,
            removesUnwatched: false,
            using: &rng
        )
        #expect(Set(plan.removals) == Set(["entry-w1", "entry-w2"]))
        #expect(plan.survivors == ["u1"])
    }

    @Test("With Remove Unwatched off, a Set already represented by a surviving item contributes nothing")
    func representedSetIsSkipped() {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [entry("e1")],
            pools: [pool("s1", items: [candidate("e1", year: 2001), candidate("e2", year: 2002)])],
            itemLimit: 10,
            removesUnwatched: false,
            using: &rng
        )
        #expect(plan.additions.isEmpty)
        #expect(plan.survivors == ["e1"])
    }

    @Test("With Remove Unwatched off, additions never duplicate survivors")
    func additionsNeverDuplicateSurvivors() {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [entry("shared")],
            pools: [
                // Two Sets whose only unwatched item is the one that
                // already survives: both are represented, so neither adds.
                pool("s1", items: [candidate("shared", year: 2001)]),
                pool("s2", items: [candidate("shared", year: 2002)]),
                // A Set offering the survivor plus something else: it too
                // is represented (the survivor is in its pool) and adds
                // nothing this Refresh.
                pool("s3", items: [candidate("shared", year: 2003), candidate("other", year: 2004)]),
            ],
            itemLimit: 10,
            removesUnwatched: false,
            using: &rng
        )
        #expect(plan.additions.isEmpty)
    }

    @Test("With Remove Unwatched off, a full playlist plans no additions")
    func fullPlaylistAddsNothing() {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [entry("a"), entry("b")],
            pools: [pool("s1", items: [candidate("n1", year: 2010)])],
            itemLimit: 2,
            removesUnwatched: false,
            using: &rng
        )
        #expect(plan.additions.isEmpty)
        #expect(Set(plan.finalOrder) == Set(["a", "b"]))
    }

    // MARK: - Both modes

    @Test("Exhausted and Missing Sets never contribute", arguments: [true, false])
    func nonAvailableSetsNeverContribute(removesUnwatched: Bool) {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [],
            pools: [
                pool("gone", status: .missing, items: [candidate("x", year: 1999)]),
                pool("done", status: .exhausted, items: []),
                pool("live", items: [candidate("y", year: 2020)]),
            ],
            itemLimit: 10,
            removesUnwatched: removesUnwatched,
            using: &rng
        )
        #expect(plan.additions == ["y"])
    }

    @Test("Two Sets sharing one Next Item add it only once", arguments: [true, false])
    func sharedNextItemAddedOnce(removesUnwatched: Bool) {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [],
            pools: [
                // A show inside two collections: both Sets' earliest item
                // is the same episode; only one copy may be added.
                pool("c1", kind: .boxSet, items: [candidate("dup", year: 2001), candidate("c1-only", year: 2005)]),
                pool("c2", kind: .boxSet, items: [candidate("dup", year: 2002)]),
            ],
            itemLimit: 10,
            removesUnwatched: removesUnwatched,
            using: &rng
        )
        // Whichever Set draws first takes dup; the other contributes
        // nothing — never its second-earliest item.
        #expect(plan.additions == ["dup"])
    }

    @Test("The final order holds exactly the survivors and additions", arguments: [true, false])
    func finalOrderIsRebuild(removesUnwatched: Bool) {
        var rng = SeededRNG()
        let plan = RefreshPlanner.plan(
            entries: [entry("a"), entry("b", played: true), entry("c")],
            pools: [pool("s1", items: [candidate("n1", year: 2010)])],
            itemLimit: 10,
            removesUnwatched: removesUnwatched,
            using: &rng
        )
        #expect(Set(plan.finalOrder) == Set(plan.survivors + plan.additions))
        #expect(plan.additions == ["n1"])
        #expect(plan.survivors == (removesUnwatched ? [] : ["a", "c"]))
    }
}