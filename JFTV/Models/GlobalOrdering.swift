import Foundation
import JellyfinAPI

/// One candidate item a Set can contribute to a Refresh, stripped down to
/// exactly what Global Ordering reads. Plain data, so the ordering rule is
/// testable without a server.
struct CandidateItem: Sendable, Hashable, Identifiable {
    let id: String
    var premiereDate: Date?
    var parentIndexNumber: Int?
    var indexNumber: Int?
    var productionYear: Int?
    var dateLastMediaAdded: Date?

    init(
        id: String,
        premiereDate: Date? = nil,
        parentIndexNumber: Int? = nil,
        indexNumber: Int? = nil,
        productionYear: Int? = nil,
        dateLastMediaAdded: Date? = nil
    ) {
        self.id = id
        self.premiereDate = premiereDate
        self.parentIndexNumber = parentIndexNumber
        self.indexNumber = indexNumber
        self.productionYear = productionYear
        self.dateLastMediaAdded = dateLastMediaAdded
    }

    init(_ dto: BaseItemDto) {
        self.init(
            id: dto.id ?? "",
            premiereDate: dto.premiereDate,
            parentIndexNumber: dto.parentIndexNumber,
            indexNumber: dto.indexNumber,
            productionYear: dto.productionYear,
            dateLastMediaAdded: dto.dateLastMediaAdded
        )
    }
}

/// Global Ordering: the rule that picks the Next Item of a Set (CONTEXT.md).
///
/// Items with a `PremiereDate` always outrank items without one. Dated
/// items sort oldest-first, ties broken by lowest season then episode
/// number, else randomly among the tied items. Undated items come after
/// every dated one and compete among themselves: oldest `ProductionYear`
/// (random among ties), then oldest `DateLastMediaAdded`, then random.
enum GlobalOrdering {
    /// The Next Item of `pool`, or `nil` for an empty pool. `chooseRandom`
    /// exists so tests can pin the random tie-breaks; production uses the
    /// default.
    static func nextItem(
        in pool: [CandidateItem],
        chooseRandom: (([CandidateItem]) -> CandidateItem)? = nil
    ) -> CandidateItem? {
        guard !pool.isEmpty else { return nil }
        let pick = chooseRandom ?? { $0.randomElement()! }

        let dated = pool.filter { $0.premiereDate != nil }
        if !dated.isEmpty {
            let oldestDate = dated.compactMap(\.premiereDate).min()!
            let dateTied = dated.filter { $0.premiereDate == oldestDate }
            if dateTied.count == 1 { return dateTied[0] }

            // Same PremiereDate: lowest season, then lowest episode. Items
            // with numbers decide it among themselves; an unnumbered item
            // tied on date has no signal left, so it only competes when no
            // tied item has season/episode numbers at all.
            let numbered = dateTied.filter { $0.parentIndexNumber != nil }
            if !numbered.isEmpty {
                let lowestSeason = numbered.compactMap(\.parentIndexNumber).min()!
                let seasonTied = numbered.filter { $0.parentIndexNumber == lowestSeason }
                let numberedInSeason = seasonTied.filter { $0.indexNumber != nil }
                if !numberedInSeason.isEmpty {
                    let lowestEpisode = numberedInSeason.compactMap(\.indexNumber).min()!
                    let episodeTied = numberedInSeason.filter { $0.indexNumber == lowestEpisode }
                    return episodeTied.count == 1 ? episodeTied[0] : pick(episodeTied)
                }
                return seasonTied.count == 1 ? seasonTied[0] : pick(seasonTied)
            }
            // Dated and tied but no season/episode numbers: random among them.
            return dateTied.count == 1 ? dateTied[0] : pick(dateTied)
        }

        // No item has a PremiereDate: oldest ProductionYear, random among ties.
        let years = pool.compactMap(\.productionYear)
        if !years.isEmpty {
            let oldestYear = years.min()!
            let yearTied = pool.filter { $0.productionYear == oldestYear }
            if yearTied.count == 1 { return yearTied[0] }

            // Same year: oldest DateLastMediaAdded, then random.
            let added = yearTied.compactMap(\.dateLastMediaAdded)
            if !added.isEmpty {
                let oldestAdded = added.min()!
                let addedTied = yearTied.filter { $0.dateLastMediaAdded == oldestAdded }
                return addedTied.count == 1 ? addedTied[0] : pick(addedTied)
            }
            return pick(yearTied)
        }

        // No PremiereDate, no ProductionYear: oldest DateLastMediaAdded, then random.
        let addedDates = pool.compactMap(\.dateLastMediaAdded)
        if !addedDates.isEmpty {
            let oldestAdded = addedDates.min()!
            let addedTied = pool.filter { $0.dateLastMediaAdded == oldestAdded }
            return addedTied.count == 1 ? addedTied[0] : pick(addedTied)
        }

        // Nothing to order by at all: random item.
        return pick(pool)
    }
}
