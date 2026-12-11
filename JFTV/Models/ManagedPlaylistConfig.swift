import Foundation
import JellyfinAPI

/// What kind of Jellyfin item a Set points at. The kind decides how the
/// Set's pool of candidate items is gathered: a Series pools its episodes,
/// a BoxSet or Playlist pools all its unwatched children, a Movie is its
/// own single-item pool.
enum SetKind: String, Codable, Sendable, Hashable, CaseIterable {
    case series
    case boxSet
    case playlist
    case movie

    /// The SDK's item kind this Set kind points at.
    var itemType: ItemType {
        switch self {
        case .series: return .series
        case .boxSet: return .boxSet
        case .playlist: return .playlist
        case .movie: return .movie
        }
    }

    /// The kind in plain words, for row and picker labels.
    var label: String {
        switch self {
        case .series: return "TV"
        case .boxSet: return "Collection"
        case .playlist: return "Playlist"
        case .movie: return "Movie"
        }
    }

    /// The label with a year appended where the kind has one worth showing
    /// (TV and Movie); Collections and Playlists carry no year.
    func subtitle(productionYear: Int?) -> String {
        switch self {
        case .series, .movie:
            return productionYear.map { "\(label) · \($0)" } ?? label
        case .boxSet, .playlist:
            return label
        }
    }
}

/// One Set of a Managed Playlist: a pointer at a Jellyfin item that
/// contributes items to the playlist. Only the id and kind are stored —
/// names and artwork are always read fresh from the server, so a renamed
/// show never leaves a stale label here.
struct SetReference: Codable, Sendable, Identifiable, Hashable {
    let id: String
    var kind: SetKind
}

/// The on-device record of a Managed Playlist — the canonical
/// configuration (ADR-0001). The server holds the playlist itself and its
/// `jftv` tag; this holds what makes it managed: its Sets, Item Limit, and
/// Remove Unwatched setting.
///
/// Keyed by the account it belongs to: the same playlist id on another
/// server, or managed by another user of the same server, is a different
/// record.
struct ManagedPlaylistConfig: Codable, Sendable, Identifiable, Hashable {
    /// The Jellyfin playlist id this configuration manages.
    let playlistID: String
    let serverID: String
    let userID: String
    /// The playlist's name as last seen — a display cache, not canonical:
    /// the server's current name always wins when the playlist is reachable.
    var name: String
    var sets: [SetReference]
    var itemLimit: Int
    /// Whether a Refresh removes unwatched items along with watched ones
    /// (ADR-0005). On: every Refresh is a fresh draw of the whole playlist.
    /// Off: unwatched items survive, and the playlist fills toward its Item
    /// Limit over several Refreshes.
    var removesUnwatched: Bool

    var id: String { playlistID }

    /// The default Item Limit for a new Managed Playlist (and an adopted
    /// one, until the user sets their own).
    static let defaultItemLimit = 10
    /// The smallest Item Limit the UI allows.
    static let minimumItemLimit = 1
    /// New and adopted playlists redraw by default (ADR-0005).
    static let defaultRemovesUnwatched = true

    init(
        playlistID: String,
        serverID: String,
        userID: String,
        name: String = "",
        sets: [SetReference] = [],
        itemLimit: Int = ManagedPlaylistConfig.defaultItemLimit,
        removesUnwatched: Bool = ManagedPlaylistConfig.defaultRemovesUnwatched
    ) {
        self.playlistID = playlistID
        self.serverID = serverID
        self.userID = userID
        self.name = name
        self.sets = sets
        self.itemLimit = itemLimit
        self.removesUnwatched = removesUnwatched
    }

    /// Records written before Remove Unwatched existed carry no flag; they
    /// read as the default (on) rather than failing to decode.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        playlistID = try container.decode(String.self, forKey: .playlistID)
        serverID = try container.decode(String.self, forKey: .serverID)
        userID = try container.decode(String.self, forKey: .userID)
        name = try container.decode(String.self, forKey: .name)
        sets = try container.decode([SetReference].self, forKey: .sets)
        itemLimit = try container.decode(Int.self, forKey: .itemLimit)
        removesUnwatched = try container.decodeIfPresent(Bool.self, forKey: .removesUnwatched)
            ?? Self.defaultRemovesUnwatched
    }
}
