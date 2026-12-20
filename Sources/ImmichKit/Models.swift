import CoreGraphics
import Foundation

/// A semantic server version as reported by `GET /api/server/version`.
public struct ServerVersion: Codable, Comparable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// The oldest Immich server this app supports.
    public static let minimumSupported = ServerVersion(major: 3, minor: 0, patch: 0)

    /// `major.minor.patch`, for example "3.4.3".
    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: ServerVersion, rhs: ServerVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

public struct Album: Codable, Identifiable, Sendable, Hashable {
    public let id: String
    public let albumName: String
    public let assetCount: Int
    public let shared: Bool
    public let albumThumbnailAssetId: String?

    public init(id: String, albumName: String, assetCount: Int, shared: Bool, albumThumbnailAssetId: String? = nil) {
        self.id = id
        self.albumName = albumName
        self.assetCount = assetCount
        self.shared = shared
        self.albumThumbnailAssetId = albumThumbnailAssetId
    }
}

public enum AssetType: String, Codable, Sendable {
    case image = "IMAGE"
    case video = "VIDEO"
    case audio = "AUDIO"
    case other = "OTHER"
}

public struct Exif: Codable, Sendable {
    public let dateTimeOriginal: Date?
    public let timeZone: String?
    public let city: String?
    public let state: String?
    public let country: String?
    public let latitude: Double?
    public let longitude: Double?
    public let orientation: String?
    public let exifImageWidth: Int?
    public let exifImageHeight: Int?

    public init(
        dateTimeOriginal: Date? = nil,
        timeZone: String? = nil,
        city: String? = nil,
        state: String? = nil,
        country: String? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        orientation: String? = nil,
        exifImageWidth: Int? = nil,
        exifImageHeight: Int? = nil
    ) {
        self.dateTimeOriginal = dateTimeOriginal
        self.timeZone = timeZone
        self.city = city
        self.state = state
        self.country = country
        self.latitude = latitude
        self.longitude = longitude
        self.orientation = orientation
        self.exifImageWidth = exifImageWidth
        self.exifImageHeight = exifImageHeight
    }
}

public struct Asset: Codable, Sendable, Identifiable {
    public let id: String
    public let type: AssetType
    /// The photographer's local wall-clock time, encoded by Immich as if it were UTC.
    /// Format it with a UTC time zone to show the time as taken.
    public let localDateTime: Date?
    public let width: Int?
    public let height: Int?
    public let isFavorite: Bool
    public let exifInfo: Exif?

    public init(
        id: String,
        type: AssetType = .image,
        localDateTime: Date? = nil,
        width: Int? = nil,
        height: Int? = nil,
        isFavorite: Bool = false,
        exifInfo: Exif? = nil
    ) {
        self.id = id
        self.type = type
        self.localDateTime = localDateTime
        self.width = width
        self.height = height
        self.isFavorite = isFavorite
        self.exifInfo = exifInfo
    }
}

/// A detected face, in pixel coordinates of an image of `imageWidth` x `imageHeight`.
public struct FaceBox: Codable, Sendable {
    public let boundingBoxX1: Int
    public let boundingBoxY1: Int
    public let boundingBoxX2: Int
    public let boundingBoxY2: Int
    public let imageWidth: Int
    public let imageHeight: Int

    public init(
        boundingBoxX1: Int, boundingBoxY1: Int, boundingBoxX2: Int, boundingBoxY2: Int,
        imageWidth: Int, imageHeight: Int
    ) {
        self.boundingBoxX1 = boundingBoxX1
        self.boundingBoxY1 = boundingBoxY1
        self.boundingBoxX2 = boundingBoxX2
        self.boundingBoxY2 = boundingBoxY2
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
    }

    /// The box in unit coordinates (0...1) with the origin at the top-left.
    public var normalizedRect: CGRect {
        guard imageWidth > 0, imageHeight > 0 else { return .zero }
        let w = Double(imageWidth)
        let h = Double(imageHeight)
        return CGRect(
            x: Double(boundingBoxX1) / w,
            y: Double(boundingBoxY1) / h,
            width: Double(boundingBoxX2 - boundingBoxX1) / w,
            height: Double(boundingBoxY2 - boundingBoxY1) / h
        )
    }
}

/// Body for `POST /api/search/random`. Always asks for non-hidden images with EXIF.
public struct RandomSearchRequest: Encodable, Sendable, Equatable {
    public var size: Int
    public var albumIds: [String]?
    public var isFavorite: Bool?
    public let type = "IMAGE"
    public let visibility = "timeline"
    public let withExif = true

    public init(size: Int, albumIds: [String]? = nil, isFavorite: Bool? = nil) {
        self.size = size
        self.albumIds = albumIds
        self.isFavorite = isFavorite
    }
}

public enum ImageVariant: Sendable {
    case preview, fullsize, original
}

public struct ServerEndpoint: Sendable, Equatable {
    public let primary: URL
    public let fallback: URL?

    public init(primary: URL, fallback: URL? = nil) {
        self.primary = primary
        self.fallback = fallback
    }
}

extension JSONDecoder {
    /// A decoder accepting Immich's ISO 8601 dates with and without fractional seconds.
    public static func immich() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let string = try decoder.singleValueContainer().decode(String.self)
            let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            if let date = try? withFraction.parse(string) { return date }
            if let date = try? Date.ISO8601FormatStyle().parse(string) { return date }
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Invalid ISO 8601 date: \(string)"))
        }
        return decoder
    }
}

extension URLSession {
    /// Ephemeral session: 10 s request timeout, 60 s resource timeout.
    public static let immichDefault: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }()
}
