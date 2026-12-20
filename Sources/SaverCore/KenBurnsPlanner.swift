import CoreGraphics

/// Start and end crop of a photo, in unit image coordinates (origin top-left).
public struct KenBurnsPlan: Sendable, Equatable {
    public let start: CGRect
    public let end: CGRect

    public init(start: CGRect, end: CGRect) {
        self.start = start
        self.end = end
    }
}

public enum KenBurnsPlanner {
    private static let zoomRange = 1.05...1.15
    private static let faceMargin = 0.10
    /// Without faces the crops stay within the middle 30% of the free travel.
    private static let travelBand = 0.35...0.65

    /// Plans a slow zoom between two crops that have the screen's aspect ratio (in pixels).
    /// The larger crop is the aspect-fill crop, the smaller one is that crop zoomed in.
    /// Faces stay inside both crops when they fit, otherwise the largest face does.
    public static func plan(
        imageSize: CGSize, screenSize: CGSize, faces: [CGRect], rng: inout some RandomNumberGenerator
    ) -> KenBurnsPlan {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let sizes = [imageSize.width, imageSize.height, screenSize.width, screenSize.height]
        guard sizes.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            return KenBurnsPlan(start: unit, end: unit)
        }

        let screenAspect = screenSize.width / screenSize.height
        let imageAspect = imageSize.width / imageSize.height
        // Biggest screen-aspect crop inside the image, in unit coordinates.
        let largeSize =
            imageAspect >= screenAspect
            ? CGSize(width: screenAspect / imageAspect, height: 1)
            : CGSize(width: 1, height: imageAspect / screenAspect)
        let zoom = Double.random(in: zoomRange, using: &rng)
        let smallSize = CGSize(width: largeSize.width / zoom, height: largeSize.height / zoom)
        let startIsLarge = Bool.random(using: &rng)

        let focus = focusRect(faces: faces, fitting: smallSize)
        let large = crop(size: largeSize, focus: focus, rng: &rng)
        let small = crop(size: smallSize, focus: focus, rng: &rng)
        return startIsLarge ? KenBurnsPlan(start: large, end: small) : KenBurnsPlan(start: small, end: large)
    }

    /// The area that must stay in frame: all faces if they fit in `size`, else the largest face if it does.
    private static func focusRect(faces: [CGRect], fitting size: CGSize) -> CGRect? {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let padded = faces.filter { $0.width > 0 && $0.height > 0 && $0.width.isFinite && $0.height.isFinite }
            .map { face in
                face.insetBy(dx: -face.width * faceMargin, dy: -face.height * faceMargin).intersection(unit)
            }
            .filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
        guard let first = padded.first else { return nil }
        let union = padded.dropFirst().reduce(first) { $0.union($1) }
        if union.width <= size.width && union.height <= size.height { return union }
        let largest = padded.max { $0.width * $0.height < $1.width * $1.height } ?? first
        if largest.width <= size.width && largest.height <= size.height { return largest }
        return nil
    }

    private static func crop(size: CGSize, focus: CGRect?, rng: inout some RandomNumberGenerator) -> CGRect {
        let x = origin(length: size.width, focus: focus.map { $0.minX...$0.maxX }, rng: &rng)
        let y = origin(length: size.height, focus: focus.map { $0.minY...$0.maxY }, rng: &rng)
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// A random origin for a crop of `length` along one axis, keeping `focus` inside when given.
    private static func origin(
        length: Double, focus: ClosedRange<Double>?, rng: inout some RandomNumberGenerator
    ) -> Double {
        let travel = max(0, 1 - length)
        var low = travel * travelBand.lowerBound
        var high = travel * travelBand.upperBound
        if let focus {
            low = max(0, focus.upperBound - length)
            high = min(travel, focus.lowerBound)
        }
        if low >= high { return min(max((low + high) / 2, 0), travel) }
        return Double.random(in: low...high, using: &rng)
    }
}
