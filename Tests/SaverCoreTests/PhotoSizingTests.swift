import CoreGraphics
import ImmichKit
import Testing
@testable import SaverCore

@Suite struct PhotoSizingTests {
    private let screen = PhotoSizing.cover(screen: CGSize(width: 1920, height: 1080), zoom: 1.15)

    @Test func fixedSizeIgnoresTheAsset() {
        #expect(PhotoSizing.fixed(640).maxPixelSize(for: Asset(id: "a", width: 3000, height: 4000)) == 640)
    }

    @Test func unknownSizeUsesTheScreensLongEdge() {
        #expect(screen.maxPixelSize(for: Asset(id: "a")) == 2208)  // 1920 × 1.15
    }

    @Test func landscapeNarrowerThanTheScreenNeedsTheScreenWidth() {
        // 4:3 on 16:9 covers by width: 4000 px long edge shrinks to 1920 × 1.15.
        #expect(screen.maxPixelSize(for: Asset(id: "a", width: 4000, height: 3000)) == 2208)
    }

    @Test func portraitIsFetchedTallEnoughToCoverTheScreen() {
        // Covering 1920 px of width at 1.15 zoom needs a 3:4 photo 1920 × 1.15 × 4/3 px tall.
        #expect(screen.maxPixelSize(for: Asset(id: "a", width: 3000, height: 4000)) == 2944)
    }

    @Test func veryTallOrWidePhotosAreCappedAtTwoAndAHalfScreens() {
        #expect(screen.maxPixelSize(for: Asset(id: "a", width: 1000, height: 9000)) == 4800)
        #expect(screen.maxPixelSize(for: Asset(id: "a", width: 20000, height: 1000)) == 4800)
    }

    @Test func exifSizeCountsWhenTheAssetHasNone() {
        let exif = Exif(exifImageWidth: 3000, exifImageHeight: 4000)
        #expect(screen.maxPixelSize(for: Asset(id: "a", exifInfo: exif)) == 2944)
    }

    @Test func rotatedExifSizeIsTurned() {
        // Orientation 6: stored landscape, shown portrait.
        let exif = Exif(orientation: "6", exifImageWidth: 4000, exifImageHeight: 3000)
        #expect(screen.maxPixelSize(for: Asset(id: "a", exifInfo: exif)) == 2944)
    }

    @Test func portraitScreenCoversLandscapeByHeight() {
        let portrait = PhotoSizing.cover(screen: CGSize(width: 1080, height: 1920), zoom: 1.15)
        #expect(portrait.maxPixelSize(for: Asset(id: "a", width: 4000, height: 3000)) == 2944)
    }
}
