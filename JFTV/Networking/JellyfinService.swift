import Foundation
import Get
import JellyfinAPI

/// Authenticated session details for a signed-in Jellyfin user.
struct ServerCredentials: Sendable, Hashable {
    var userId: String
    var token: String
}

/// App-level access to Jellyfin built entirely on the official Swift SDK.
final class JellyfinService: Sendable {
    let baseURL: URL
    let deviceInfo: DeviceInfo
    let credentials: ServerCredentials?
    /// Internal, not private: the managed-playlist extension lives in its
    /// own file and sends requests through the same client.
    let apiClient: JellyfinAPI.JellyfinClient

    private static let defaultFields: [JellyfinAPI.ItemFields] = [
        .genres,
        .dateCreated,
        .childCount,
        .parentID,
        .primaryImageAspectRatio,
        .overview,
        .mediaSources,
    ]

    private static let maxPlaylists = 500

    init(
        baseURL: URL,
        deviceInfo: DeviceInfo,
        credentials: ServerCredentials? = nil,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.baseURL = baseURL
        self.deviceInfo = deviceInfo
        self.credentials = credentials

        let networkConfiguration: URLSessionConfiguration
        if let sessionConfiguration {
            networkConfiguration = sessionConfiguration
        } else {
            let config = URLSessionConfiguration.default
            config.httpAdditionalHeaders = ["User-Agent": "\(deviceInfo.clientName)/\(deviceInfo.version) \(deviceInfo.deviceOS)"]
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60
            config.waitsForConnectivity = true
            networkConfiguration = config
        }

        apiClient = JellyfinAPI.JellyfinClient(
            configuration: .init(
                url: baseURL,
                accessToken: credentials?.token,
                client: deviceInfo.clientName,
                deviceName: deviceInfo.deviceName,
                deviceID: deviceInfo.deviceId,
                version: deviceInfo.version
            ),
            sessionConfiguration: networkConfiguration
        )
    }

    func authenticated(with credentials: ServerCredentials) -> JellyfinService {
        JellyfinService(baseURL: baseURL, deviceInfo: deviceInfo, credentials: credentials)
    }

    var userId: String? { credentials?.userId }

    func requireUserId() throws -> String {
        guard let userId = credentials?.userId else { throw JellyfinError.notAuthenticated }
        return userId
    }

    private func validated(_ result: BaseItemDtoQueryResult) throws -> BaseItemDtoQueryResult {
        guard (result.items ?? []).allSatisfy({ $0.id != nil }) else {
            throw JellyfinError.missingItemIdentifier
        }
        return result
    }

    // MARK: - Auth & server

    func publicSystemInfo() async throws -> JellyfinAPI.PublicSystemInfo {
        try await apiClient.send(Paths.getPublicSystemInfo).value
    }

    func authenticateByName(username: String, password: String) async throws -> JellyfinAPI.AuthenticationResult {
        try await apiClient.signIn(username: username, password: password)
    }

    // MARK: - Quick Connect

    /// Whether the server offers Quick Connect sign-in
    /// (`GET /QuickConnect/Enabled`). The endpoint answers a bare JSON
    /// boolean; a server too old to know it answers 404, and any failure
    /// reads as disabled — the caller's next step is the password form
    /// either way.
    func isQuickConnectEnabled() async -> Bool {
        do {
            let data = try await apiClient.send(Paths.getQuickConnectEnabled).value
            return (try? JSONDecoder().decode(Bool.self, from: data)) == true
        } catch {
            return false
        }
    }

    /// Starts a Quick Connect sign-in (`POST /QuickConnect/Initiate`): the
    /// code to show the user, and the secret that polls for their approval.
    /// A server with Quick Connect turned off refuses the initiation itself
    /// (401), which reads as ``JellyfinError/quickConnectNotEnabled`` the
    /// same as the enabled check saying so.
    func initiateQuickConnect() async throws -> (secret: String, code: String) {
        let result: JellyfinAPI.QuickConnectResult
        do {
            result = try await apiClient.send(Paths.initiateQuickConnect).value
        } catch APIError.unacceptableStatusCode(401) {
            throw JellyfinError.quickConnectNotEnabled
        }
        guard let secret = result.secret, let code = result.code else {
            throw JellyfinError.incompleteQuickConnectResponse
        }
        return (secret, code)
    }

    /// Whether the user has approved the Quick Connect code yet
    /// (`GET /QuickConnect/Connect`). A secret the server no longer knows —
    /// expired, or never issued — answers 404, which reads as
    /// ``JellyfinError/quickConnectExpired``: the code is dead, and only a
    /// fresh initiation can revive the flow.
    func isQuickConnectAuthenticated(secret: String) async throws -> Bool {
        do {
            return try await apiClient.send(Paths.getQuickConnectState(secret: secret)).value.isAuthenticated == true
        } catch APIError.unacceptableStatusCode(404) {
            throw JellyfinError.quickConnectExpired
        }
    }

    /// Exchanges an approved Quick Connect secret for a user session
    /// (`POST /Users/AuthenticateWithQuickConnect`) — the same
    /// `AuthenticationResult` a password sign-in answers with.
    func authenticateWithQuickConnect(secret: String) async throws -> JellyfinAPI.AuthenticationResult {
        try await apiClient.signIn(quickConnectSecret: secret)
    }

    func logout() async throws {
        try await apiClient.send(Paths.reportSessionEnded)
    }

    // MARK: - Library

    func getItems(
        parentId: String? = nil,
        includeItemTypes: [ItemType]? = nil,
        mediaTypes: [MediaType]? = nil,
        recursive: Bool? = nil,
        sortBy: [ItemSortBy]? = nil,
        sortOrder: SortOrder? = nil,
        searchTerm: String? = nil,
        filters: [ItemFilter]? = nil,
        genres: [String]? = nil,
        genreIds: [String]? = nil,
        artistIds: [String]? = nil,
        albumArtistIds: [String]? = nil,
        contributingArtistIds: [String]? = nil,
        albumIds: [String]? = nil,
        ids: [String]? = nil,
        startIndex: Int? = nil,
        limit: Int? = nil,
        fields: [JellyfinAPI.ItemFields]? = JellyfinService.defaultFields
    ) async throws -> BaseItemDtoQueryResult {
        let userId = try requireUserId()
        let request = Paths.getItems(
            parameters: .init(
                userID: userId,
                startIndex: startIndex,
                limit: limit,
                isRecursive: recursive,
                searchTerm: searchTerm,
                sortOrder: sortOrder.map { [$0] },
                parentID: parentId,
                fields: fields,
                includeItemTypes: includeItemTypes,
                filters: filters,
                mediaTypes: mediaTypes,
                sortBy: sortBy,
                genres: genres,
                enableUserData: true,
                artistIDs: artistIds,
                albumArtistIDs: albumArtistIds,
                contributingArtistIDs: contributingArtistIds,
                albumIDs: albumIds,
                ids: ids,
                genreIDs: genreIds,
                enableTotalRecordCount: true,
                enableImages: true
            )
        )
        let result = try await apiClient.send(request).value
        return try validated(result)
    }

    // MARK: - Playlists

    /// The video playlists the signed-in user can see, by name. Audio and
    /// other non-video playlists are filtered out server-side: JFTV is a
    /// video app, so only playlists of video belong on the home screen.
    func getPlaylists() async throws -> [BaseItemDto] {
        try await getItems(
            includeItemTypes: [.playlist],
            mediaTypes: [.video],
            recursive: true,
            sortBy: [.sortName],
            sortOrder: .ascending,
            limit: Self.maxPlaylists,
            // Tags are requested so the home screen can tell which unmanaged
            // playlists carry the jftv tag and are therefore adoptable.
            fields: Self.defaultFields + [.tags]
        ).items ?? []
    }

    // MARK: - URL builders

    /// An item image URL. It deliberately carries no access token: Jellyfin
    /// serves images without authentication.
    func artworkURL(
        itemId: String?,
        tag: String? = nil,
        maxWidth: Int? = nil,
        maxHeight: Int? = nil,
        quality: Int = 90,
        type: JellyfinAPI.ImageType = .primary
    ) -> URL? {
        guard let itemId else { return nil }
        let request = Paths.getItemImage(
            itemID: itemId,
            imageType: type.rawValue,
            parameters: .init(
                maxWidth: maxWidth,
                maxHeight: maxHeight,
                quality: quality,
                tag: tag,
                format: .jpg
            )
        )
        return apiClient.url(with: request)
    }

    func artworkURL(for item: BaseItemDto, size: Int) -> URL? {
        if let tag = item.primaryImageTag {
            return artworkURL(itemId: item.id, tag: tag, maxWidth: size, maxHeight: size)
        }
        if item.itemType == .playlist {
            return artworkURL(itemId: item.id, maxWidth: size, maxHeight: size)
        }
        return nil
    }
}