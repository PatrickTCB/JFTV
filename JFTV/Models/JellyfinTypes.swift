import Foundation
import JellyfinAPI

// The SDK's names, bridged to the ones the app reads by — the same
// arrangement Jelly Jams uses: `ItemType` is the SDK's `BaseItemKind`, and
// `SortOrder` is pinned to the SDK's so the `Get` package's own `SortOrder`
// never collides with it in a file that imports both.
typealias BaseItemDto = JellyfinAPI.BaseItemDto
typealias BaseItemDtoQueryResult = JellyfinAPI.BaseItemDtoQueryResult
typealias ItemType = JellyfinAPI.BaseItemKind
typealias SortOrder = JellyfinAPI.SortOrder

extension JellyfinAPI.BaseItemDto {
    var itemType: ItemType? { type }

    var primaryImageTag: String? {
        imageTags?[JellyfinAPI.ImageType.primary.rawValue]
    }
}