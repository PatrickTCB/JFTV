import Foundation

enum JellyfinError: LocalizedError, Sendable, Equatable {
    case invalidServerURL
    case notAuthenticated
    case incompleteAuthenticationResponse
    case quickConnectNotEnabled
    case quickConnectExpired
    case incompleteQuickConnectResponse
    case missingItemIdentifier

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "The server address is not valid."
        case .notAuthenticated:
            return "You are not signed in."
        case .incompleteAuthenticationResponse:
            return "The server accepted the sign-in but did not return a complete user session."
        case .quickConnectNotEnabled:
            return "This server has Quick Connect turned off. Sign in with a username and password instead."
        case .quickConnectExpired:
            return "The Quick Connect code expired before it was approved. Start again to get a fresh code."
        case .incompleteQuickConnectResponse:
            return "The server started Quick Connect but did not return a code to show."
        case .missingItemIdentifier:
            return "The server returned a media item without an identifier."
        }
    }
}

extension Error {
    var userFacingMessage: String {
        (self as? LocalizedError)?.errorDescription ?? localizedDescription
    }

    /// Whether this error just means "the work was cancelled" rather than
    /// something the user needs to know about.
    ///
    /// A cancelled request surfaces as `URLError.cancelled` once it has been
    /// through `URLSession`, and only as `CancellationError` when the task was
    /// cancelled before it got that far. Both happen routinely in normal use —
    /// a `.task(id:)` re-running, a view going away, a search term changing —
    /// so both must be treated as "no result", never as a failure to report.
    var isCancellation: Bool {
        if self is CancellationError { return true }
        if let urlError = self as? URLError, urlError.code == .cancelled { return true }
        return false
    }
}