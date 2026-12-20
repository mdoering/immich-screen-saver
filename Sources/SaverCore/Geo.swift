import Foundation

/// Great-circle distance in metres between two coordinates (haversine, Earth radius 6,371 km).
public func distanceMeters(
    fromLatitude lat1: Double, longitude lon1: Double, toLatitude lat2: Double, longitude lon2: Double
) -> Double {
    let radius = 6_371_000.0
    let phi1 = lat1 * .pi / 180
    let phi2 = lat2 * .pi / 180
    let deltaPhi = (lat2 - lat1) * .pi / 180
    let deltaLambda = (lon2 - lon1) * .pi / 180
    let a = sin(deltaPhi / 2) * sin(deltaPhi / 2) + cos(phi1) * cos(phi2) * sin(deltaLambda / 2) * sin(deltaLambda / 2)
    return 2 * radius * asin(min(1, sqrt(a)))
}

/// How far the mini map is zoomed out, chosen by the distance from home.
public enum MapLevel: Sendable, Equatable {
    case local
    case country
    case world

    /// Below 50 km local, below 1,500 km country, otherwise world. Without a distance (no home) country.
    public static func forDistance(meters: Double?) -> MapLevel {
        guard let meters else { return .country }
        if meters < 50_000 { return .local }
        if meters < 1_500_000 { return .country }
        return .world
    }
}
