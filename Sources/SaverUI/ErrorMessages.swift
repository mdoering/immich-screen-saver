import ImmichKit

/// The words for every error, in one table shared by the screen and the Options sheet. On screen, errors the
/// user has to fix point to Options, and errors that only mean the server is out of reach read as offline.
enum ErrorMessages {
    enum Place {
        /// Over the slideshow.
        case screen
        /// In the Options sheet, next to the fields.
        case options
    }

    static let notConfiguredOnScreen = "Open Options to connect to your Immich server."
    static let insecureTransport =
        "This Mac's screen saver can't reach this server address. Use an HTTPS address for your Immich server."
    static let offline = "Can't reach your Immich server. Retrying…"
    static let noPhotos = "No photos to show. Check the albums and favorites filter in Options."

    static func text(for error: ImmichError, on place: Place) -> String {
        let onScreen = place == .screen
        switch error {
        case .notConfigured:
            return onScreen ? notConfiguredOnScreen : "Enter the server address and API key."
        case .unreachable:
            return onScreen ? offline : "Can't reach the server. Check the address and that this Mac can reach it."
        case .http(let status):
            return onScreen ? offline : "The server answered with error \(status)."
        case .decoding:
            return onScreen ? offline : "The server's answer wasn't understood. Check the address."
        case .insecureTransportBlocked:
            return insecureTransport
        case .serverTooOld(let version):
            return "Immich \(version) is too old. This screen saver needs Immich 3.0 or later."
        case .unauthorized:
            return "Your Immich server rejected the API key." + (onScreen ? " Open Options to enter a valid key." : "")
        case .forbidden(let permission):
            return "The API key is missing the \"\(permission ?? "required")\" permission."
                + (onScreen ? " Open Options to use another key." : "")
        }
    }
}
