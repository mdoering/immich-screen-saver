import CoreGraphics
import Foundation
import ImmichKit

/// How large a photo is fetched (the long edge it is downscaled to) for a screen.
public enum PhotoSizing: Sendable, Equatable {
    /// The same long edge for every photo.
    case fixed(Int)
    /// Large enough that the photo covers a screen of `screen` pixels when zoomed in by `zoom` (the Ken Burns
    /// maximum): a portrait photo on a landscape screen needs a long edge well beyond the screen's. Capped at
    /// `maxScreenMultiple` times the screen's long edge; photos of unknown size get the screen's long edge.
    case cover(screen: CGSize, zoom: Double)

    public static let maxScreenMultiple = 2.5

    public func maxPixelSize(for asset: Asset) -> Int {
        switch self {
        case .fixed(let size):
            return max(1, size)
        case .cover(let screen, let zoom):
            let screenLong = max(screen.width, screen.height)
            let base = screenLong * zoom
            var needed = base
            if let (width, height) = Self.displaySize(of: asset), screen.width > 0, screen.height > 0 {
                let coverScale = max(screen.width / width, screen.height / height)
                needed = max(base, max(width, height) * coverScale * zoom)
            }
            return max(1, Int(min(needed, screenLong * Self.maxScreenMultiple).rounded(.up)))
        }
    }

    /// The photo's size as shown: the asset's own, else the EXIF size turned for a rotating orientation.
    private static func displaySize(of asset: Asset) -> (CGFloat, CGFloat)? {
        if let width = asset.width, let height = asset.height, width > 0, height > 0 {
            return (CGFloat(width), CGFloat(height))
        }
        guard let exif = asset.exifInfo, let width = exif.exifImageWidth, let height = exif.exifImageHeight,
            width > 0, height > 0
        else { return nil }
        // EXIF orientations 5 to 8 turn the image by 90 degrees.
        let turned = ["5", "6", "7", "8"].contains(exif.orientation ?? "")
        return turned ? (CGFloat(height), CGFloat(width)) : (CGFloat(width), CGFloat(height))
    }
}
