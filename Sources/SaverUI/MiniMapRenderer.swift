import AppKit
import CoreGraphics
import Foundation
import MapKit
import SaverCore

/// Draws the small map next to the info line: world or country outlines from the bundled atlas, or a
/// MapKit snapshot for the local view. A dot marks the photo's location.
public struct MiniMapRenderer: Sendable {
    public static let defaultSize = CGSize(width: 120, height: 80)

    /// World view crop. Antarctica and the far north are left out.
    static let worldLatitudes: ClosedRange<Double> = -60...85
    /// Country view: landmass bounding box plus this fraction.
    static let countryMargin = 0.15
    static let tinyLandmass = 1.0
    static let tinyWindow = CGSize(width: 4, height: 3)
    static let localSpanMeters = 20_000.0

    static let dotDiameter = 4.0
    static let ringWidth = 1.0
    static let cornerRadius = 6.0

    private let atlas: CountryAtlas

    public init(atlas: CountryAtlas = .shared) {
        self.atlas = atlas
    }

    public func image(
        latitude: Double, longitude: Double, level: MapLevel, pointSize: CGSize = MiniMapRenderer.defaultSize,
        scale: CGFloat
    ) async -> CGImage? {
        switch level {
        case .local:
            if let local = await localImage(latitude: latitude, longitude: longitude, pointSize: pointSize, scale: scale) {
                return local
            }
            return countryImage(latitude: latitude, longitude: longitude, pointSize: pointSize, scale: scale)
        case .country:
            return countryImage(latitude: latitude, longitude: longitude, pointSize: pointSize, scale: scale)
        case .world:
            return worldImage(latitude: latitude, longitude: longitude, pointSize: pointSize, scale: scale)
        }
    }

    /// The MapKit snapshot with the dot, or nil when there is none (offline, say), so callers can tell a real
    /// local map from the country fallback.
    func localImage(latitude: Double, longitude: Double, pointSize: CGSize, scale: CGFloat) async -> CGImage? {
        guard let snapshot = await localSnapshot(latitude: latitude, longitude: longitude, pointSize: pointSize)
        else { return nil }
        return render(pointSize: pointSize, scale: scale) { ctx in
            ctx.draw(snapshot, in: CGRect(origin: .zero, size: pointSize))
            drawDot(in: ctx, at: CGPoint(x: pointSize.width / 2, y: pointSize.height / 2))
        }
    }

    // MARK: Levels

    private func worldImage(latitude: Double, longitude: Double, pointSize: CGSize, scale: CGFloat) -> CGImage? {
        // Fit longitude -180...180 to the width, keep the aspect and centre the latitude crop vertically.
        let lat = Self.worldLatitudes
        // No resource bundle, no outlines: omit the map rather than show an empty box.
        guard !atlas.worldPolygons.isEmpty else { return nil }
        let frame = CGRect(
            x: -180, y: lat.lowerBound, width: 360, height: lat.upperBound - lat.lowerBound)
        let projection = Projection(frame: frame, size: pointSize, fit: .width)
        return render(pointSize: pointSize, scale: scale) { ctx in
            ctx.saveGState()
            let band = projection.point(latitude: lat.lowerBound, longitude: -180)
            ctx.clip(to: CGRect(x: band.x, y: band.y, width: frame.width * projection.scale, height: frame.height * projection.scale))
            ctx.setFillColor(Self.landColor)
            for ring in atlas.worldPolygons { fill(ring, projection, in: ctx) }
            ctx.restoreGState()
            let clamped = min(max(latitude, lat.lowerBound), lat.upperBound)
            drawDot(in: ctx, at: projection.point(latitude: clamped, longitude: longitude))
        }
    }

    private func countryImage(latitude: Double, longitude: Double, pointSize: CGSize, scale: CGFloat) -> CGImage? {
        guard let country = atlas.country(containingLatitude: latitude, longitude: longitude) else {
            return worldImage(latitude: latitude, longitude: longitude, pointSize: pointSize, scale: scale)
        }
        guard let frame = countryFrame(latitude: latitude, longitude: longitude, aspect: pointSize.width / pointSize.height)
        else { return nil }
        let projection = Projection(frame: frame, size: pointSize, fit: .contain)
        return render(pointSize: pointSize, scale: scale) { ctx in
            ctx.setFillColor(Self.neighbourColor)
            for neighbour in atlas.countries(intersecting: frame) where neighbour.isoA2 != country.isoA2 || neighbour.name != country.name {
                for ring in neighbour.polygons { fill(ring, projection, in: ctx) }
            }
            ctx.setFillColor(Self.landColor)
            for ring in country.polygons { fill(ring, projection, in: ctx) }
            drawDot(in: ctx, at: projection.point(latitude: latitude, longitude: longitude))
        }
    }

    /// Geographic frame (longitude/latitude) of the country view, or nil when the point is in no country.
    ///
    /// Frames the landmass containing the point plus the margin, so Azores, Madeira or French Guiana do not
    /// stretch the view. A tiny landmass (under 1 degree in both directions) gets a fixed 4 x 3 degree
    /// window around the point instead. The frame always has the aspect ratio of the image (`aspect` is
    /// width / height); the shorter side is expanded.
    func countryFrame(latitude: Double, longitude: Double, aspect: Double) -> CGRect? {
        guard let country = atlas.country(containingLatitude: latitude, longitude: longitude),
            let land = country.landmassBox(latitude: latitude, longitude: longitude)
        else { return nil }
        var frame: CGRect
        if land.width < Self.tinyLandmass && land.height < Self.tinyLandmass {
            frame = CGRect(
                x: longitude - Self.tinyWindow.width / 2, y: latitude - Self.tinyWindow.height / 2,
                width: Self.tinyWindow.width, height: Self.tinyWindow.height)
        } else {
            frame = land.insetBy(dx: -land.width * Self.countryMargin / 2, dy: -land.height * Self.countryMargin / 2)
        }
        if frame.width / frame.height < aspect {
            let width = frame.height * aspect
            frame = frame.insetBy(dx: -(width - frame.width) / 2, dy: 0)
        } else {
            let height = frame.width / aspect
            frame = frame.insetBy(dx: 0, dy: -(height - frame.height) / 2)
        }
        return frame
    }

    private func localSnapshot(latitude: Double, longitude: Double, pointSize: CGSize) async -> CGImage? {
        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            latitudinalMeters: Self.localSpanMeters, longitudinalMeters: Self.localSpanMeters)
        options.size = pointSize
        options.mapType = .mutedStandard
        options.appearance = NSAppearance(named: .darkAqua)
        do {
            let snapshot = try await MKMapSnapshotter(options: options).start()
            return snapshot.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        } catch {
            return nil
        }
    }

    // MARK: Drawing

    static let landColor = CGColor(srgbRed: 0.78, green: 0.84, blue: 0.9, alpha: 0.9)
    static let neighbourColor = CGColor(srgbRed: 0.78, green: 0.84, blue: 0.9, alpha: 0.28)
    static let backgroundColor = CGColor(srgbRed: 0.05, green: 0.07, blue: 0.1, alpha: 0.65)
    static let dotColor = CGColor(srgbRed: 1, green: 0.27, blue: 0.23, alpha: 1)

    /// Creates a context of `pointSize * scale` pixels, draws in point units with a rounded, translucent
    /// background, and hands over the clipped context. Origin is bottom left, so latitude grows upwards.
    private func render(pointSize: CGSize, scale: CGFloat, _ draw: (CGContext) -> Void) -> CGImage? {
        let width = Int((pointSize.width * scale).rounded())
        let height = Int((pointSize.height * scale).rounded())
        guard width > 0, height > 0,
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.scaleBy(x: CGFloat(width) / pointSize.width, y: CGFloat(height) / pointSize.height)
        let bounds = CGRect(origin: .zero, size: pointSize)
        ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: Self.cornerRadius, cornerHeight: Self.cornerRadius, transform: nil))
        ctx.clip()
        ctx.setFillColor(Self.backgroundColor)
        ctx.fill(bounds)
        draw(ctx)
        return ctx.makeImage()
    }

    private func fill(_ ring: [CGPoint], _ projection: Projection, in ctx: CGContext) {
        guard ring.count > 2 else { return }
        ctx.beginPath()
        ctx.move(to: projection.point(latitude: ring[0].y, longitude: ring[0].x))
        for p in ring.dropFirst() { ctx.addLine(to: projection.point(latitude: p.y, longitude: p.x)) }
        ctx.closePath()
        ctx.fillPath()
    }

    private func drawDot(in ctx: CGContext, at center: CGPoint) {
        let radius = Self.dotDiameter / 2
        ctx.setFillColor(Self.dotColor)
        ctx.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        // The 1 pt ring sits around the dot, so its inner edge touches the dot.
        let ringRadius = radius + Self.ringWidth / 2
        ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.setLineWidth(Self.ringWidth)
        ctx.strokeEllipse(
            in: CGRect(x: center.x - ringRadius, y: center.y - ringRadius, width: ringRadius * 2, height: ringRadius * 2))
    }
}

/// Equirectangular projection (x = longitude, y = latitude) of a geographic frame into a point-sized
/// canvas. Never distorts: one scale for both axes, frame centred.
struct Projection {
    enum Fit { case width, contain }

    let originX: Double
    let originY: Double
    let scale: Double

    init(frame: CGRect, size: CGSize, fit: Fit) {
        let sx = size.width / frame.width
        let sy = size.height / frame.height
        scale = fit == .width ? sx : min(sx, sy)
        originX = (size.width - frame.width * scale) / 2 - frame.minX * scale
        originY = (size.height - frame.height * scale) / 2 - frame.minY * scale
    }

    /// Canvas point, origin bottom left (north up).
    func point(latitude: Double, longitude: Double) -> CGPoint {
        CGPoint(x: originX + longitude * scale, y: originY + latitude * scale)
    }
}
