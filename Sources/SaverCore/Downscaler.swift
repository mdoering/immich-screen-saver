import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum Downscaler {
    public enum Failure: Error, Equatable, Sendable {
        /// The data is not an image ImageIO can decode.
        case undecodable
        /// Neither HEIC nor JPEG encoding produced output.
        case encodingFailed
    }

    /// Decodes `data`, applies its EXIF orientation, shrinks it so the longer side is at most
    /// `maxPixelSize` (never enlarging) and encodes it as HEIC at quality 0.85, falling back
    /// to JPEG when HEIC encoding is unavailable. Width and height are those of the result.
    public static func downscale(_ data: Data, maxPixelSize: Int) throws -> (data: Data, width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0
        else { throw Failure.undecodable }

        var limit = max(1, maxPixelSize)
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        {
            limit = min(limit, max(width, height))
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw Failure.undecodable
        }
        for type in [UTType.heic, UTType.jpeg] {
            if let encoded = encode(image, as: type) {
                return (encoded, image.width, image.height)
            }
        }
        throw Failure.encodingFailed
    }

    /// File extension matching the encoded `data` ("heic" or "jpg"; "heic" when unknown).
    public static func fileExtension(of data: Data) -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let identifier = CGImageSourceGetType(source),
            let type = UTType(identifier as String),
            let ext = type.preferredFilenameExtension
        else { return "heic" }
        return ext
    }

    private static func encode(_ image: CGImage, as type: UTType) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)
        else { return nil }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else { return nil }
        return output as Data
    }
}
