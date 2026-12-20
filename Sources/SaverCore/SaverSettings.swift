import Foundation
import ImmichKit

public struct HomeLocation: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var label: String

    public init(latitude: Double, longitude: Double, label: String) {
        self.latitude = latitude
        self.longitude = longitude
        self.label = label
    }
}

public struct SaverSettings: Codable, Equatable, Sendable {
    public static let crossfadeSeconds: Double = 1.5
    public static let secondsPerPhotoRange: ClosedRange<Double> = 5...300

    public var serverURL: URL?
    public var fallbackURL: URL?
    /// Empty means the whole library.
    public var albumIDs: [String]
    public var favoritesOnly: Bool
    public var secondsPerPhoto: Double
    public var showInfoLine: Bool
    public var showMiniMap: Bool
    public var home: HomeLocation?
    public var cacheLimitBytes: Int64

    public init(
        serverURL: URL? = nil,
        fallbackURL: URL? = nil,
        albumIDs: [String] = [],
        favoritesOnly: Bool = false,
        secondsPerPhoto: Double = 10,
        showInfoLine: Bool = true,
        showMiniMap: Bool = true,
        home: HomeLocation? = nil,
        cacheLimitBytes: Int64 = 2_000_000_000
    ) {
        self.serverURL = serverURL
        self.fallbackURL = fallbackURL
        self.albumIDs = albumIDs
        self.favoritesOnly = favoritesOnly
        self.secondsPerPhoto = Self.clamp(secondsPerPhoto)
        self.showInfoLine = showInfoLine
        self.showMiniMap = showMiniMap
        self.home = home
        self.cacheLimitBytes = cacheLimitBytes
    }

    private enum CodingKeys: String, CodingKey {
        case serverURL, fallbackURL, albumIDs, favoritesOnly, secondsPerPhoto
        case showInfoLine, showMiniMap, home, cacheLimitBytes
    }

    /// Missing keys fall back to defaults so older stored JSON keeps working as fields are added.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SaverSettings()
        self.init(
            serverURL: try c.decodeIfPresent(URL.self, forKey: .serverURL),
            fallbackURL: try c.decodeIfPresent(URL.self, forKey: .fallbackURL),
            albumIDs: try c.decodeIfPresent([String].self, forKey: .albumIDs) ?? d.albumIDs,
            favoritesOnly: try c.decodeIfPresent(Bool.self, forKey: .favoritesOnly) ?? d.favoritesOnly,
            secondsPerPhoto: try c.decodeIfPresent(Double.self, forKey: .secondsPerPhoto) ?? d.secondsPerPhoto,
            showInfoLine: try c.decodeIfPresent(Bool.self, forKey: .showInfoLine) ?? d.showInfoLine,
            showMiniMap: try c.decodeIfPresent(Bool.self, forKey: .showMiniMap) ?? d.showMiniMap,
            home: try c.decodeIfPresent(HomeLocation.self, forKey: .home),
            cacheLimitBytes: try c.decodeIfPresent(Int64.self, forKey: .cacheLimitBytes) ?? d.cacheLimitBytes
        )
    }

    public var endpoint: ServerEndpoint? {
        serverURL.map { ServerEndpoint(primary: $0, fallback: fallbackURL) }
    }

    /// Stable across launches; identical for the same set of albums and favorites flag.
    public var sourceKey: String {
        "albums=\(albumIDs.sorted().joined(separator: ","));fav=\(favoritesOnly ? 1 : 0)"
    }

    private static func clamp(_ seconds: Double) -> Double {
        min(max(seconds, secondsPerPhotoRange.lowerBound), secondsPerPhotoRange.upperBound)
    }
}
