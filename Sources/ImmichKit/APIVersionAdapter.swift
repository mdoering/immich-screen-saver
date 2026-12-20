import Foundation

/// The single place where Immich v3/v4 API differences live.
public enum APIVersionAdapter {
    public static func imagePath(
        assetID: String, variant: ImageVariant, version: ServerVersion
    ) -> (path: String, query: [URLQueryItem]) {
        // Identical for v3 and v4 today; branch on `version` here when they diverge.
        switch variant {
        case .preview:
            return ("/api/assets/\(assetID)/thumbnail", [URLQueryItem(name: "size", value: "preview")])
        case .fullsize:
            return ("/api/assets/\(assetID)/thumbnail", [URLQueryItem(name: "size", value: "fullsize")])
        case .original:
            return ("/api/assets/\(assetID)/original", [])
        }
    }
}
