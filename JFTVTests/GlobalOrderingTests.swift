import Foundation
import Testing
@testable import JFTV

/// A deterministic "random" for tests: always picks the first element of
/// what it is given, after an optional fixed permutation the test controls.
private func firstChoice(_ items: [CandidateItem]) -> CandidateItem { items[0] }

@Suite("Global Ordering")
struct GlobalOrderingTests {
    private func date(_ s: String) -> Date {
        let f = ISO8601DateFormatter()
        return f.date(from: s)!
    }

    @Test("Oldest PremiereDate wins")
    func oldestPremiereDateWins() {
        let pool = [
            CandidateItem(id: "late", premiereDate: date("2020-05-01T00:00:00Z")),
            CandidateItem(id: "early", premiereDate: date("2019-01-15T00:00:00Z")),
            CandidateItem(id: "middle", premiereDate: date("2019-08-20T00:00:00Z")),
        ]
        #expect(GlobalOrdering.nextItem(in: pool, chooseRandom: firstChoice)?.id == "early")
    }

    @Test("Equal PremiereDates break on season then episode")
    func equalDatesBreakOnSeasonEpisode() {
        let sameDay = date("2021-03-03T00:00:00Z")
        let pool = [
            CandidateItem(id: "s2e1", premiereDate: sameDay, parentIndexNumber: 2, indexNumber: 1),
            CandidateItem(id: "s1e9", premiereDate: sameDay, parentIndexNumber: 1, indexNumber: 9),
            CandidateItem(id: "s1e2", premiereDate: sameDay, parentIndexNumber: 1, indexNumber: 2),
        ]
        #expect(GlobalOrdering.nextItem(in: pool, chooseRandom: firstChoice)?.id == "s1e2")
    }

    @Test("Dated items always outrank undated ones")
    func datedOutranksUndated() {
        // The undated item has the oldest ProductionYear in the pool, but a
        // PremiereDate anywhere in the pool beats every fallback signal.
        let pool = [
            CandidateItem(id: "undated-old", productionYear: 1950),
            CandidateItem(id: "dated", premiereDate: date("2024-01-01T00:00:00Z")),
        ]
        #expect(GlobalOrdering.nextItem(in: pool, chooseRandom: firstChoice)?.id == "dated")
    }

    @Test("Undated pool falls back to oldest ProductionYear")
    func undatedFallsBackToProductionYear() {
        let pool = [
            CandidateItem(id: "newer", productionYear: 2005),
            CandidateItem(id: "older", productionYear: 1999),
        ]
        #expect(GlobalOrdering.nextItem(in: pool, chooseRandom: firstChoice)?.id == "older")
    }

    @Test("ProductionYear ties break on oldest DateLastMediaAdded")
    func productionYearTiesBreakOnDateLastMediaAdded() {
        let pool = [
            CandidateItem(id: "added-later", productionYear: 2001, dateLastMediaAdded: date("2023-06-01T00:00:00Z")),
            CandidateItem(id: "added-first", productionYear: 2001, dateLastMediaAdded: date("2022-01-01T00:00:00Z")),
        ]
        #expect(GlobalOrdering.nextItem(in: pool, chooseRandom: firstChoice)?.id == "added-first")
    }

    @Test("A pool with no signals at all still yields an item")
    func noSignalsYieldsRandom() {
        let pool = [CandidateItem(id: "a"), CandidateItem(id: "b")]
        #expect(GlobalOrdering.nextItem(in: pool, chooseRandom: firstChoice)?.id == "a")
    }

    @Test("An empty pool has no Next Item")
    func emptyPoolIsNil() {
        #expect(GlobalOrdering.nextItem(in: []) == nil)
    }
}
