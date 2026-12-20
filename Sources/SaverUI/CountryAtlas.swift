import CoreGraphics
import Foundation
import Synchronization

/// Country outlines from the bundled Natural Earth GeoJSON (public domain), for the offline mini map.
///
/// Points are `CGPoint(x: longitude, y: latitude)`. Lookups are safe from any thread: the files are
/// parsed once, on first use.
public final class CountryAtlas: Sendable {
    public struct Country: Sendable {
        public let isoA2: String
        public let name: String
        /// Outer rings only. Holes are ignored.
        public let polygons: [[CGPoint]]
        public let boundingBox: CGRect
        /// One box per polygon, to skip polygons that cannot contain a point.
        let polygonBoxes: [CGRect]

        init(isoA2: String, name: String, polygons: [[CGPoint]]) {
            self.isoA2 = isoA2
            self.name = name
            self.polygons = polygons
            self.polygonBoxes = polygons.map(Self.box)
            self.boundingBox = polygonBoxes.dropFirst().reduce(polygonBoxes.first ?? .null) { $0.union($1) }
        }

        private static func box(_ ring: [CGPoint]) -> CGRect {
            guard let first = ring.first else { return .null }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in ring {
                minX = min(minX, p.x)
                maxX = max(maxX, p.x)
                minY = min(minY, p.y)
                maxY = max(maxY, p.y)
            }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }

        func contains(latitude: Double, longitude: Double) -> Bool {
            let point = CGPoint(x: longitude, y: latitude)
            guard boundingBox.contains(point) else { return false }
            for (ring, box) in zip(polygons, polygonBoxes) where box.contains(point) {
                if CountryAtlas.ringContains(ring, point) { return true }
            }
            return false
        }

        /// Bounding box of the landmass (polygon) containing the point; for a point just off the coast, of the
        /// nearest one.
        func landmassBox(latitude: Double, longitude: Double) -> CGRect? {
            let point = CGPoint(x: longitude, y: latitude)
            for (ring, box) in zip(polygons, polygonBoxes) where box.contains(point) {
                if CountryAtlas.ringContains(ring, point) { return box }
            }
            var best: (box: CGRect, distance: Double)?
            for (ring, box) in zip(polygons, polygonBoxes) where ring.count > 1 {
                var previous = ring[ring.count - 1]
                for current in ring {
                    let d = CountryAtlas.distance(from: point, toSegment: previous, current)
                    if d < (best?.distance ?? .infinity) { best = (box, d) }
                    previous = current
                }
            }
            return best?.box
        }

        /// Distance in degrees to the nearest polygon edge, or nil when the point is far from the country.
        func distance(latitude: Double, longitude: Double, within limit: Double) -> Double? {
            let point = CGPoint(x: longitude, y: latitude)
            guard boundingBox.insetBy(dx: -limit, dy: -limit).contains(point) else { return nil }
            var best: Double?
            for (ring, box) in zip(polygons, polygonBoxes) where box.insetBy(dx: -limit, dy: -limit).contains(point) {
                var previous = ring[ring.count - 1]
                for current in ring {
                    let d = CountryAtlas.distance(from: point, toSegment: previous, current)
                    if d <= limit, d < (best ?? .infinity) { best = d }
                    previous = current
                }
            }
            return best
        }
    }

    private struct State: Sendable {
        var countries: [Country]?
        var world: [[CGPoint]]?
    }

    public static let shared = CountryAtlas()

    private let state = Mutex(State())

    public init() {}

    /// Outlines of all countries from the 110m file, for the world view.
    public var worldPolygons: [[CGPoint]] {
        state.withLock { state in
            if let world = state.world { return world }
            let world = Self.parse(resource: "ne_110m_countries").flatMap(\.polygons)
            state.world = world
            return world
        }
    }

    /// Photos taken on a shore can land a few km off the simplified 50m outline (Lisbon sits on the Tagus
    /// estuary, which the outline cuts as water). Points this close, in degrees, still count as inside.
    static let coastalTolerance = 0.05

    /// The country from the 50m file that contains the point, or lies within `coastalTolerance` of it.
    /// Nil at sea.
    public func country(containingLatitude latitude: Double, longitude: Double) -> Country? {
        let countries = loadCountries()
        if let hit = countries.first(where: { $0.contains(latitude: latitude, longitude: longitude) }) {
            return hit
        }
        return countries
            .compactMap { country in
                country.distance(latitude: latitude, longitude: longitude, within: Self.coastalTolerance)
                    .map { (country, $0) }
            }
            .min { $0.1 < $1.1 }?.0
    }

    /// All 50m countries whose bounding box intersects `rect` (longitude/latitude).
    func countries(intersecting rect: CGRect) -> [Country] {
        loadCountries().filter { $0.boundingBox.intersects(rect) }
    }

    /// The 50m file is parsed on first use only, independently of the world outlines.
    private func loadCountries() -> [Country] {
        state.withLock { state in
            if let countries = state.countries { return countries }
            let countries = Self.parse(resource: "ne_50m_countries")
            state.countries = countries
            return countries
        }
    }

    // MARK: Parsing

    private static func parse(resource: String) -> [Country] {
        // Without the resource bundle the atlas is empty and the mini map is simply omitted.
        guard
            let url = SaverUIResources.url(forResource: resource, withExtension: "geojson"),
            let data = try? Data(contentsOf: url),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let features = root["features"] as? [[String: Any]]
        else { return [] }
        return features.compactMap { feature in
            guard
                let props = feature["properties"] as? [String: Any],
                let geometry = feature["geometry"] as? [String: Any],
                let type = geometry["type"] as? String,
                let coordinates = geometry["coordinates"] as? [Any]
            else { return nil }
            let polygonRings: [Any]
            switch type {
            case "Polygon": polygonRings = [coordinates]
            case "MultiPolygon": polygonRings = coordinates
            default: return nil
            }
            // Outer ring of each polygon only.
            let outers = polygonRings.compactMap { ($0 as? [Any])?.first }.compactMap(ring)
            guard !outers.isEmpty else { return nil }
            return Country(
                isoA2: props["ISO_A2"] as? String ?? "-99", name: props["NAME"] as? String ?? "", polygons: outers)
        }
    }

    private static func ring(_ value: Any) -> [CGPoint]? {
        guard let positions = value as? [[Double]] else { return nil }
        return positions.compactMap { $0.count >= 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
    }

    // MARK: Geometry

    static func distance(from p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        let t = lengthSquared == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// Even-odd ray casting.
    static func ringContains(_ ring: [CGPoint], _ point: CGPoint) -> Bool {
        var inside = false
        var j = ring.count - 1
        for i in 0..<ring.count {
            let a = ring[i], b = ring[j]
            if (a.y > point.y) != (b.y > point.y),
                point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x
            {
                inside.toggle()
            }
            j = i
        }
        return inside
    }
}
