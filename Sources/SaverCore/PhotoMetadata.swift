import CoreGraphics
import Foundation
import ImmichKit

/// What the renderer needs to know about a cached photo.
public struct PhotoMetadata: Codable, Sendable, Equatable {
    public let id: String
    /// Identifies the photo source (server, account, albums, favorites filter) this photo was picked for:
    /// `SaverSettings.sourceKey(apiKey:)`.
    public let sourceKey: String
    /// Immich's `localDateTime`: a wall-clock time encoded as UTC, so format it in UTC.
    public let takenLocal: Date?
    public let city: String?
    public let state: String?
    public let country: String?
    public let latitude: Double?
    public let longitude: Double?
    /// Actual pixel size of the downscaled image on disk (orientation applied).
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// Face boxes in unit coordinates, origin top-left.
    public let faces: [CGRect]

    public init(
        id: String, sourceKey: String, takenLocal: Date?, city: String?, state: String?,
        country: String?, latitude: Double?, longitude: Double?, pixelWidth: Int, pixelHeight: Int,
        faces: [CGRect]
    ) {
        self.id = id
        self.sourceKey = sourceKey
        self.takenLocal = takenLocal
        self.city = city
        self.state = state
        self.country = country
        self.latitude = latitude
        self.longitude = longitude
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.faces = faces
    }

    public init(asset: Asset, sourceKey: String, pixelWidth: Int, pixelHeight: Int, faces: [CGRect]) {
        self.init(
            id: asset.id, sourceKey: sourceKey, takenLocal: asset.localDateTime,
            city: asset.exifInfo?.city, state: asset.exifInfo?.state, country: asset.exifInfo?.country,
            latitude: asset.exifInfo?.latitude, longitude: asset.exifInfo?.longitude,
            pixelWidth: pixelWidth, pixelHeight: pixelHeight, faces: faces)
    }
}

/// A photo ready to show: its metadata and the downscaled image file in the cache.
public struct PhotoItem: Sendable, Equatable {
    public let metadata: PhotoMetadata
    public let fileURL: URL

    public init(metadata: PhotoMetadata, fileURL: URL) {
        self.metadata = metadata
        self.fileURL = fileURL
    }
}
