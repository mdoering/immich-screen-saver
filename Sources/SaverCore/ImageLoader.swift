import CoreGraphics
import Foundation
import ImmichKit

/// The slice of the Immich API the loader needs; a seam for tests.
public protocol ImageFetching: Sendable {
    func imageData(assetID: String, variant: ImageVariant) async throws -> Data
    func faces(assetID: String) async throws -> [FaceBox]
}

extension ImmichClient: ImageFetching {}

/// Fetches the best available variant of a photo, downscales it for the screen and caches it.
public struct ImageLoader: Sendable {
    private let fetcher: any ImageFetching
    private let cache: ImageCache

    /// Variants in order of preference: sharpest first, the small preview as a last resort.
    private static let variantOrder: [ImageVariant] = [.fullsize, .original, .preview]

    public init(fetcher: any ImageFetching, cache: ImageCache) {
        self.fetcher = fetcher
        self.cache = cache
    }

    public func load(_ asset: Asset, sourceKey: String, maxPixelSize: Int, wantFaces: Bool) async throws
        -> PhotoItem
    {
        if let cached = await cache.item(id: asset.id) { return cached }

        var lastError: (any Error)?
        var downscaled: (data: Data, width: Int, height: Int)?
        for variant in Self.variantOrder {
            try Task.checkCancellation()
            do {
                let data = try await fetcher.imageData(assetID: asset.id, variant: variant)
                downscaled = try Downscaler.downscale(data, maxPixelSize: maxPixelSize)
                break
            } catch where Self.isCancellation(error) {
                throw CancellationError()
            } catch {
                lastError = error
                // The server is gone, not this variant: one timeout is enough.
                if let immichError = error as? ImmichError, case .unreachable = immichError { break }
            }
        }
        guard let downscaled else { throw lastError ?? Downscaler.Failure.undecodable }

        var faces: [CGRect] = []
        if wantFaces, Self.aspectDiffersFromScreen(asset) {
            try Task.checkCancellation()
            do {
                faces = try await fetcher.faces(assetID: asset.id).map(\.normalizedRect)
            } catch where Self.isCancellation(error) {
                throw CancellationError()
            } catch {
                // Faces only refine the Ken Burns target; show the photo without them.
            }
        }

        try Task.checkCancellation()
        let metadata = PhotoMetadata(
            asset: asset, sourceKey: sourceKey, pixelWidth: downscaled.width,
            pixelHeight: downscaled.height, faces: faces)
        return try await cache.store(
            downscaled.data, metadata: metadata, fileExtension: Downscaler.fileExtension(of: downscaled.data))
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// True when the photo's aspect ratio is more than 25% away from 16:10.
    /// Unknown sizes count as matching, so no faces are fetched for them.
    static func aspectDiffersFromScreen(_ asset: Asset) -> Bool {
        let width = asset.width ?? asset.exifInfo?.exifImageWidth
        let height = asset.height ?? asset.exifInfo?.exifImageHeight
        guard let width, let height, width > 0, height > 0 else { return false }
        return abs(log(Double(width) / Double(height) / 1.6)) > log(1.25)
    }
}
