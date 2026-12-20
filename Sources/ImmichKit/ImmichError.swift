import Foundation

/// Errors surfaced by ``ImmichClient``.
public enum ImmichError: Error, Equatable, Sendable {
    /// No server URL or API key has been set up yet.
    case notConfigured
    /// The server could not be reached (connection, DNS, timeout, TLS or other transport failure).
    case unreachable(underlying: String)
    /// App Transport Security refused a plain `http://` URL.
    case insecureTransportBlocked
    /// HTTP 401: the API key is missing or invalid.
    case unauthorized
    /// HTTP 403: the API key lacks a permission (named when the server says which).
    case forbidden(permission: String?)
    /// The server is older than ``ServerVersion/minimumSupported``.
    case serverTooOld(ServerVersion)
    /// Any other non-2xx HTTP status.
    case http(status: Int)
    /// A 2xx response whose body could not be decoded.
    case decoding(String)
}

extension ImmichError {
    /// The server answered but will not serve this saver until the user acts: the API key is refused (401) or
    /// lacks a permission (403), the server is too old, or App Transport Security blocks the address.
    /// Retrying in the background will not help.
    public var needsUser: Bool {
        switch self {
        case .unauthorized, .forbidden, .serverTooOld, .insecureTransportBlocked: true
        default: false
        }
    }
}
