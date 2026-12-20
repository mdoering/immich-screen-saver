import Testing
@testable import SaverCore

@Suite struct GeoTests {
    @Test func distanceBerlinToLisbonIsAbout2310km() {
        let meters = distanceMeters(
            fromLatitude: 52.52, longitude: 13.405, toLatitude: 38.7223, longitude: -9.1393)
        #expect(meters > 2_300_000 && meters < 2_320_000)
    }

    @Test func distanceToSamePointIsZero() {
        #expect(distanceMeters(fromLatitude: 10, longitude: 20, toLatitude: 10, longitude: 20) == 0)
    }

    @Test func mapLevelThresholds() {
        #expect(MapLevel.forDistance(meters: 49_999) == .local)
        #expect(MapLevel.forDistance(meters: 50_000) == .country)
        #expect(MapLevel.forDistance(meters: 1_499_999) == .country)
        #expect(MapLevel.forDistance(meters: 1_500_000) == .world)
        #expect(MapLevel.forDistance(meters: nil) == .country)
    }
}
