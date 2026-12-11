import Foundation
import JellyfinAPI
import OSLog
import SwiftUI

private let sessionLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "net.aseriesoftubes.JFTV",
    category: "Session"
)

/// Owns the signed-in state: the SDK-backed ``JellyfinService``, the current
/// user, and persistence of both. This is the single source of truth other
/// services and views read the client from.
///
/// The account record and its access token live in the synchronizable
/// Keychain (iCloud Keychain), so the session follows the user to a new
/// device and Sign Out — which also revokes the token on the server — signs
/// the account out everywhere.
@MainActor
@Observable
final class SessionStore {

    struct StoredUser: Codable, Sendable, Equatable {
        var id: String
        var name: String
        var serverURL: URL
        var serverName: String?
        var serverId: String
    }

    private(set) var client: JellyfinService?
    private(set) var currentUser: StoredUser?
    private(set) var isRestoring = true
    private(set) var errorMessage: String?

    /// Identifies this device to the server. Generated once at launch, so the
    /// server recognises the same device across launches and sign-outs.
    private(set) var deviceInfo = DeviceInfo.current()

    /// The URLSession configuration sign-in probes are built with — nil
    /// uses the app's default setup; tests inject a stubbed one so a whole
    /// sign-in flow runs against canned answers.
    private let sessionConfiguration: URLSessionConfiguration?
    /// The wait between Quick Connect approval polls. Five seconds is the
    /// cadence Jellyfin clients poll at; tests shrink it so a flow runs at
    /// full speed.
    private let quickConnectPollInterval: Duration

    init(
        sessionConfiguration: URLSessionConfiguration? = nil,
        quickConnectPollInterval: Duration = .seconds(5)
    ) {
        self.sessionConfiguration = sessionConfiguration
        self.quickConnectPollInterval = quickConnectPollInterval
    }

    /// Where pre-iCloud sessions kept the account record; read once to
    /// migrate it into the Keychain, then never written again.
    private let userDefaultsKey = "jftv.currentUser"
    /// The account record's Keychain account, under ``Keychain/userService``.
    private static let storedUserAccount = "currentUser"

    var isSignedIn: Bool { client != nil && currentUser != nil }

    // MARK: - Restore

    func restore() {
        isRestoring = true
        defer { isRestoring = false }
        errorMessage = nil

        let raw: String?
        do {
            if let synced = try Keychain.get(account: Self.storedUserAccount, service: Keychain.userService) {
                raw = synced
            } else if let legacy = UserDefaults.standard.data(forKey: userDefaultsKey) {
                raw = String(decoding: legacy, as: UTF8.self)
            } else {
                raw = nil
            }
        } catch {
            errorMessage = error.userFacingMessage
            return
        }
        guard let raw else { return }

        let user: StoredUser
        do {
            user = try JSONDecoder().decode(StoredUser.self, from: Data(raw.utf8))
        } catch DecodingError.keyNotFound(let key, _) where key.stringValue == "serverId" {
            // Sessions saved before `serverId` was stored require a fresh sign-in.
            clearStoredSession()
            return
        } catch {
            clearStoredSession()
            errorMessage = "The saved account information was damaged and has been cleared."
            return
        }

        do {
            guard let token = try Keychain.get(account: user.id) else {
                // The account record arrived but its token hasn't yet —
                // iCloud Keychain can deliver them separately. Leave both
                // standing and try again next launch; deleting the record
                // here would sign the account out on every device.
                return
            }
            // Finish a pre-iCloud migration: the account record joins the
            // token in the synchronizable Keychain (the token itself was
            // upgraded by reading it).
            if UserDefaults.standard.data(forKey: userDefaultsKey) != nil {
                try Keychain.set(raw, account: Self.storedUserAccount, service: Keychain.userService)
                UserDefaults.standard.removeObject(forKey: userDefaultsKey)
            }
            let credentials = ServerCredentials(userId: user.id, token: token)
            client = JellyfinService(baseURL: user.serverURL, deviceInfo: deviceInfo, credentials: credentials)
            currentUser = user
        } catch {
            errorMessage = error.userFacingMessage
        }
    }

    /// Drops the account record locally and from iCloud Keychain — the
    /// "damaged" and "no token" paths, where a fresh sign-in is the way out.
    private func clearStoredSession() {
        UserDefaults.standard.removeObject(forKey: userDefaultsKey)
        try? Keychain.delete(account: Self.storedUserAccount, service: Keychain.userService)
    }

    // MARK: - Sign in / out

    func signIn(serverURLString: String, username: String, password: String) async throws {
        let baseURL = try Self.normalizeServerURL(serverURLString)
        let probe = JellyfinService(baseURL: baseURL, deviceInfo: deviceInfo, sessionConfiguration: sessionConfiguration)
        let info = try await probe.publicSystemInfo()
        let auth = try await probe.authenticateByName(username: username, password: password)
        try await completeSignIn(
            probe: probe,
            auth: auth,
            baseURL: baseURL,
            serverId: info.id,
            serverName: info.serverName,
            fallbackName: username
        )
    }

    /// Sign in with Quick Connect: the server hands out a short code, the
    /// user approves it on a device already signed in to that server, and
    /// this device polls until the approval lands, then completes the
    /// sign-in exactly like a password one. No username or password is
    /// typed here.
    ///
    /// The returned stream yields the code once, for the UI to show, and
    /// stays open while it polls. It finishes when the sign-in has landed —
    /// the session is signed in by then — and throws if the flow fails.
    /// Cancelling the consuming task stops the polling and leaves the
    /// session signed out.
    func quickConnectSignIn(serverURLString: String) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task { @MainActor in
                do {
                    let baseURL = try Self.normalizeServerURL(serverURLString)
                    let probe = JellyfinService(baseURL: baseURL, deviceInfo: deviceInfo, sessionConfiguration: sessionConfiguration)
                    let info = try await probe.publicSystemInfo()
                    guard await probe.isQuickConnectEnabled() else {
                        throw JellyfinError.quickConnectNotEnabled
                    }
                    let (secret, code) = try await probe.initiateQuickConnect()
                    continuation.yield(code)

                    try await pollForQuickConnectApproval(probe: probe, secret: secret)

                    let auth = try await probe.authenticateWithQuickConnect(secret: secret)
                    try await completeSignIn(
                        probe: probe,
                        auth: auth,
                        baseURL: baseURL,
                        serverId: info.id,
                        serverName: info.serverName,
                        fallbackName: ""
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// Polls the server until the user approves the Quick Connect code.
    /// Approval is the `Authenticated` flag on the connect endpoint; a
    /// secret the server has expired answers 404, which surfaces as
    /// ``JellyfinError/quickConnectExpired`` and ends the wait. Transient
    /// network failures are tolerated for a few consecutive polls so a
    /// momentary blip doesn't abandon a code the user is mid-way through
    /// typing; a cancelled task stops at once.
    private func pollForQuickConnectApproval(probe: JellyfinService, secret: String) async throws {
        let maxPolls = 200
        let failureTolerance = 5
        var consecutiveFailures = 0

        for _ in 0 ..< maxPolls {
            try Task.checkCancellation()
            do {
                if try await probe.isQuickConnectAuthenticated(secret: secret) {
                    return
                }
                consecutiveFailures = 0
            } catch JellyfinError.quickConnectExpired {
                throw JellyfinError.quickConnectExpired
            } catch {
                if error.isCancellation { throw error }
                consecutiveFailures += 1
                guard consecutiveFailures <= failureTolerance else { throw error }
            }
            try await Task.sleep(for: quickConnectPollInterval)
        }
        throw JellyfinError.quickConnectExpired
    }

    /// The shared tail of every sign-in: validate the authentication
    /// answer, persist the token and user, and adopt the authenticated
    /// client. A failed persistence rolls the token back and invalidates
    /// the session so a half-saved sign-in never leaves a live token behind.
    /// `fallbackName` names the user when the server's answer omits a name —
    /// the typed username for a password sign-in; Quick Connect has none, so
    /// a nameless answer there is treated as incomplete.
    private func completeSignIn(
        probe: JellyfinService,
        auth: JellyfinAPI.AuthenticationResult,
        baseURL: URL,
        serverId: String?,
        serverName: String?,
        fallbackName: String
    ) async throws {
        guard let authenticatedUser = auth.user,
              let userId = authenticatedUser.id,
              let accessToken = auth.accessToken,
              let resolvedServerId = [serverId, auth.serverID].compactMap({ $0 }).first(where: { !$0.isEmpty })
        else {
            throw JellyfinError.incompleteAuthenticationResponse
        }
        let name = authenticatedUser.name ?? fallbackName
        guard !name.isEmpty else { throw JellyfinError.incompleteAuthenticationResponse }

        let credentials = ServerCredentials(userId: userId, token: accessToken)
        let authenticatedClient = probe.authenticated(with: credentials)
        let user = StoredUser(
            id: userId,
            name: name,
            serverURL: baseURL,
            serverName: serverName,
            serverId: resolvedServerId
        )

        do {
            try Keychain.set(accessToken, account: user.id)
            let encoded = try JSONEncoder().encode(user)
            try Keychain.set(
                String(decoding: encoded, as: UTF8.self),
                account: Self.storedUserAccount,
                service: Keychain.userService
            )
            UserDefaults.standard.removeObject(forKey: userDefaultsKey)
        } catch {
            do {
                try Keychain.delete(account: user.id)
            } catch {
                sessionLogger.error("Could not roll back Keychain token: \(error.localizedDescription, privacy: .public)")
            }
            do {
                try Keychain.delete(account: Self.storedUserAccount, service: Keychain.userService)
            } catch {
                sessionLogger.error("Could not roll back Keychain account record: \(error.localizedDescription, privacy: .public)")
            }
            do {
                try await authenticatedClient.logout()
            } catch {
                sessionLogger.error("Could not invalidate failed sign-in session: \(error.localizedDescription, privacy: .public)")
            }
            throw error
        }

        errorMessage = nil
        client = authenticatedClient
        currentUser = user
    }

    /// Signs the account out everywhere: the synchronizable credentials are
    /// deleted from iCloud Keychain (the deletion travels to the user's other
    /// devices) and the token is revoked on the server.
    func signOut() {
        var keychainError: String?
        do {
            if let userId = currentUser?.id {
                try Keychain.delete(account: userId)
            }
            try Keychain.delete(account: Self.storedUserAccount, service: Keychain.userService)
        } catch {
            keychainError = "You were signed out locally, but the saved sign-in details could not be removed. \(error.userFacingMessage)"
        }

        let clientToLogout = client
        UserDefaults.standard.removeObject(forKey: userDefaultsKey)
        client = nil
        currentUser = nil
        errorMessage = keychainError
        Task {
            do {
                try await clientToLogout?.logout()
            } catch {
                sessionLogger.error("Could not invalidate signed-out session: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func dismissError() {
        errorMessage = nil
    }

    // MARK: - Helpers

    /// Normalises user-entered server addresses: trims whitespace, adds a
    /// scheme if missing (defaults to `http` for LAN servers), and removes a
    /// trailing slash or `/web` suffix.
    static func normalizeServerURL(_ raw: String) throws -> URL {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw JellyfinError.invalidServerURL }
        if !text.contains("://") { text = "http://" + text }

        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil
        else {
            throw JellyfinError.invalidServerURL
        }

        components.scheme = scheme
        while components.path.hasSuffix("/") { components.path.removeLast() }
        if components.path.lowercased().hasSuffix("/web") {
            components.path.removeLast(4)
        }
        while components.path.hasSuffix("/") { components.path.removeLast() }

        guard let url = components.url else { throw JellyfinError.invalidServerURL }
        return url
    }
}