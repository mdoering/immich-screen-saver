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
    /// The server is reachable but refuses the API key (401) or a permission it lacks (403): retrying will not
    /// help until the key changes.
    public var rejectsKey: Bool {
        switch self {
        case .unauthorized, .forbidden: true
        default: false
        }
    }
}
