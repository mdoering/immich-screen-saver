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

    @Test func photoOfTheScreensShapeIsFetchedToCoverAtTheZoom() {
        // 16:9 on 16:9 fills the screen: 1920 × 1.15.
        #expect(screen.maxPixelSize(for: Asset(id: "a", width: 4000, height: 2250)) == 2208)
        // Within 5% of the screen's shape (16:9.4) it still fills the screen.
        #expect(screen.maxPixelSize(for: Asset(id: "a", width: 4000, height: 2350)) == 2208)
    }

    @Test func landscapeOfAnotherShapeIsFetchedToFitTheScreen() {
        // 4:3 on 16:9 is shown whole: 1080 px tall, so 1440 px wide.
        #expect(screen.maxPixelSize(for: Asset(id: "a", width: 4000, height: 3000)) == 1440)
        // A 20:1 panorama fits the 1920 px width.
        #expect(screen.maxPixelSize(for: Asset(id: "a", width: 20000, height: 1000)) == 1920)
    }

    @Test func portraitOnALandscapeScreenIsFetchedToFitTheScreenHeight() {
        // Shown whole: a 3:4 photo is 1080 px tall on a 1080 px screen.
        #expect(screen.maxPixelSize(for: Asset(id: "a", width: 3000, height: 4000)) == 1080)
        #expect(screen.maxPixelSize(for: Asset(id: "a", width: 1000, height: 9000)) == 1080)
    }

    @Test func landscapeOnAPortraitScreenIsFetchedToFitTheScreenWidth() {
        let portraitScreen = PhotoSizing.cover(screen: CGSize(width: 1080, height: 1920), zoom: 1.15)
        #expect(portraitScreen.maxPixelSize(for: Asset(id: "a", width: 4000, height: 3000)) == 1080)
    }

    @Test func showsWholeWhenShapesDiffer() {
        let landscape = CGSize(width: 1920, height: 1080)
        #expect(PhotoSizing.showsWhole(photo: CGSize(width: 3, height: 4), screen: landscape))
        #expect(PhotoSizing.showsWhole(photo: CGSize(width: 4, height: 3), screen: landscape))
        #expect(PhotoSizing.showsWhole(photo: CGSize(width: 3, height: 2), screen: landscape))
        #expect(PhotoSizing.showsWhole(photo: CGSize(width: 1, height: 1), screen: landscape))
        #expect(PhotoSizing.showsWhole(photo: CGSize(width: 3, height: 1), screen: landscape))
        #expect(!PhotoSizing.showsWhole(photo: CGSize(width: 16, height: 9), screen: landscape))
        #expect(!PhotoSizing.showsWhole(photo: CGSize(width: 4000, height: 2300), screen: landscape))
        #expect(PhotoSizing.showsWhole(photo: CGSize(width: 4, height: 3), screen: CGSize(width: 1080, height: 1920)))
        #expect(!PhotoSizing.showsWhole(photo: .zero, screen: landscape))
    }

    @Test func exifSizeCountsWhenTheAssetHasNone() {
        let exif = Exif(exifImageWidth: 3000, exifImageHeight: 4000)
        #expect(screen.maxPixelSize(for: Asset(id: "a", exifInfo: exif)) == 1080)
    }

    @Test func rotatedExifSizeIsTurned() {
        // Orientation 6: stored landscape, shown portrait.
        let exif = Exif(orientation: "6", exifImageWidth: 4000, exifImageHeight: 3000)
        #expect(screen.maxPixelSize(for: Asset(id: "a", exifInfo: exif)) == 1080)
    }

    @Test func portraitScreenCoversAPortraitPhotoOfItsShape() {
        let portrait = PhotoSizing.cover(screen: CGSize(width: 1080, height: 1920), zoom: 1.15)
        #expect(portrait.maxPixelSize(for: Asset(id: "a", width: 2250, height: 4000)) == 2208)
    }
}
