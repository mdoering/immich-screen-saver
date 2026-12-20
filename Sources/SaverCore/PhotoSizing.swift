import CoreGraphics
import Foundation
import ImmichKit

/// How large a photo is fetched (the long edge it is downscaled to) for a screen.
public enum PhotoSizing: Sendable, Equatable {
    /// The same long edge for every photo.
    case fixed(Int)
    /// Large enough that the photo covers a screen of `screen` pixels when zoomed in by `zoom` (the Ken Burns
    /// maximum). Capped at `maxScreenMultiple` times the screen's long edge; photos of unknown size get the
    /// screen's long edge. A photo shown whole (`showsWhole`) only needs to fit the screen.
    case cover(screen: CGSize, zoom: Double)

    public static let maxScreenMultiple = 2.5

    /// Filling the screen may cut off at most this share of a photo's width or height (as aspect ratios: the
    /// photo's and the screen's differ by at most this factor); otherwise the photo is shown whole.
    public static let maxFillCrop = 1.05

    /// Whether a photo of `photo` size is shown whole on a black background rather than filling the screen:
    /// whenever its shape differs from the screen's by more than `maxFillCrop`, so filling the screen would cut
    /// part of it off. A portrait photo on a landscape screen, a 4:3 or 3:2 photo or a panorama on a 16:9
    /// screen are all shown whole.
    public static func showsWhole(photo: CGSize, screen: CGSize) -> Bool {
        guard photo.width > 0, photo.height > 0, screen.width > 0, screen.height > 0 else { return false }
        let photoAspect = photo.width / photo.height
        let screenAspect = screen.width / screen.height
        return max(photoAspect / screenAspect, screenAspect / photoAspect) > maxFillCrop
    }

    public func maxPixelSize(for asset: Asset) -> Int {
        switch self {
        case .fixed(let size):
            return max(1, size)
        case .cover(let screen, let zoom):
            let screenLong = max(screen.width, screen.height)
            let base = screenLong * zoom
            var needed = base
            if let (width, height) = Self.displaySize(of: asset), screen.width > 0, screen.height > 0 {
                if Self.showsWhole(photo: CGSize(width: width, height: height), screen: screen) {
                    // Fitted inside the screen, never zoomed past it.
                    let fitScale = min(screen.width / width, screen.height / height)
                    return max(1, Int((max(width, height) * fitScale).rounded(.up)))
                }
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
