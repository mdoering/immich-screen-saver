import CoreGraphics
import Testing
@testable import SaverCore

private let imageSizes = [CGSize(width: 3000, height: 4000), CGSize(width: 4000, height: 3000)]
private let screenSizes = [CGSize(width: 2560, height: 1600), CGSize(width: 3440, height: 1440)]

private func pixelAspect(_ rect: CGRect, _ image: CGSize) -> Double {
    (rect.width * image.width) / (rect.height * image.height)
}

@Suite struct KenBurnsPlannerTests {
    @Test func kenBurnsRectsMatchScreenAspectAndStayInBounds() {
        var rng = SeededGenerator(seed: 1)
        for image in imageSizes {
            for screen in screenSizes {
                for _ in 0..<500 {
                    let plan = KenBurnsPlanner.plan(imageSize: image, screenSize: screen, faces: [], rng: &rng)
                    for rect in [plan.start, plan.end] {
                        #expect(abs(pixelAspect(rect, image) - screen.width / screen.height) < 1e-6)
                        #expect(rect.minX >= -1e-9 && rect.minY >= -1e-9)
                        #expect(rect.maxX <= 1 + 1e-9 && rect.maxY <= 1 + 1e-9)
                        #expect(rect.width > 0 && rect.height > 0)
                    }
                }
            }
        }
    }

    @Test func kenBurnsZoomWithinRange() {
        var rng = SeededGenerator(seed: 2)
        for image in imageSizes {
            for screen in screenSizes {
                for _ in 0..<500 {
                    let plan = KenBurnsPlanner.plan(imageSize: image, screenSize: screen, faces: [], rng: &rng)
                    let a = plan.start.width * plan.start.height
                    let b = plan.end.width * plan.end.height
                    let ratio = max(a, b) / min(a, b)
                    #expect(ratio >= 1.05 * 1.05 - 1e-9 && ratio <= 1.15 * 1.15 + 1e-9)
                }
            }
        }
    }

    @Test func kenBurnsLargerRectIsAspectFillCropAndStartEndBothOccur() {
        var rng = SeededGenerator(seed: 3)
        let image = CGSize(width: 4000, height: 3000)
        let screen = CGSize(width: 2560, height: 1600)
        var startLarger = 0
        for _ in 0..<200 {
            let plan = KenBurnsPlanner.plan(imageSize: image, screenSize: screen, faces: [], rng: &rng)
            let larger = plan.start.width > plan.end.width ? plan.start : plan.end
            #expect(abs(larger.width - 1) < 1e-9)  // landscape image on a wider screen: full width
            #expect(abs(larger.height - 2500.0 / 3000.0) < 1e-9)
            if plan.start.width > plan.end.width { startLarger += 1 }
        }
        #expect(startLarger > 50 && startLarger < 150)
    }

    @Test func kenBurnsWithoutFacesStaysNearTheMiddle() {
        var rng = SeededGenerator(seed: 4)
        let image = CGSize(width: 4000, height: 3000)
        let screen = CGSize(width: 2560, height: 1600)
        for _ in 0..<300 {
            let plan = KenBurnsPlanner.plan(imageSize: image, screenSize: screen, faces: [], rng: &rng)
            for rect in [plan.start, plan.end] {
                let travelX = 1 - rect.width
                let travelY = 1 - rect.height
                #expect(rect.minX >= travelX * 0.35 - 1e-9 && rect.minX <= travelX * 0.65 + 1e-9)
                #expect(rect.minY >= travelY * 0.35 - 1e-9 && rect.minY <= travelY * 0.65 + 1e-9)
            }
        }
    }

    @Test func kenBurnsKeepsFacesInFrame() {
        var rng = SeededGenerator(seed: 5)
        let image = CGSize(width: 3000, height: 4000)
        let screen = CGSize(width: 2560, height: 1600)
        let face = CGRect(x: 0.4, y: 0.1, width: 0.15, height: 0.15)
        for _ in 0..<500 {
            let plan = KenBurnsPlanner.plan(imageSize: image, screenSize: screen, faces: [face], rng: &rng)
            for rect in [plan.start, plan.end] {
                #expect(rect.insetBy(dx: -1e-9, dy: -1e-9).contains(face))
            }
        }
    }

    @Test func kenBurnsFallsBackToLargestFaceWhenAllDoNotFit() {
        var rng = SeededGenerator(seed: 6)
        let image = CGSize(width: 3000, height: 4000)
        let screen = CGSize(width: 2560, height: 1600)
        // Two faces far apart vertically cannot share a crop; the larger one must be kept.
        let small = CGRect(x: 0.4, y: 0.05, width: 0.05, height: 0.05)
        let large = CGRect(x: 0.4, y: 0.8, width: 0.1, height: 0.1)
        for _ in 0..<200 {
            let plan = KenBurnsPlanner.plan(
                imageSize: image, screenSize: screen, faces: [small, large], rng: &rng)
            for rect in [plan.start, plan.end] {
                #expect(rect.insetBy(dx: -1e-9, dy: -1e-9).contains(large))
            }
        }
    }

    @Test func kenBurnsDegenerateSizesYieldUnitRect() {
        var rng = SeededGenerator(seed: 7)
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let bad = [CGSize.zero, CGSize(width: 100, height: 0), CGSize(width: -1, height: 5)]
        for size in bad {
            let a = KenBurnsPlanner.plan(
                imageSize: size, screenSize: CGSize(width: 16, height: 10), faces: [], rng: &rng)
            let b = KenBurnsPlanner.plan(
                imageSize: CGSize(width: 100, height: 100), screenSize: size, faces: [], rng: &rng)
            #expect(a == KenBurnsPlan(start: unit, end: unit))
            #expect(b == KenBurnsPlan(start: unit, end: unit))
        }
    }
}
