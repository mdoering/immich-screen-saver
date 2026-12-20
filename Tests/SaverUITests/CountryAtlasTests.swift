import CoreGraphics
import Testing

@testable import SaverUI

struct CountryAtlasTests {
    @Test func findsCountries() {
        let atlas = CountryAtlas.shared
        #expect(atlas.country(containingLatitude: 38.7223, longitude: -9.1393)?.isoA2 == "PT")
        #expect(atlas.country(containingLatitude: 52.52, longitude: 13.405)?.isoA2 == "DE")
        #expect(atlas.country(containingLatitude: 21.3069, longitude: -157.8583)?.isoA2 == "US")
        #expect(atlas.country(containingLatitude: 30.0, longitude: -40.0) == nil)
    }

    @Test func countryCarriesGeometry() throws {
        let portugal = try #require(CountryAtlas.shared.country(containingLatitude: 38.7223, longitude: -9.1393))
        #expect(portugal.name == "Portugal")
        #expect(!portugal.polygons.isEmpty)
        #expect(portugal.boundingBox.contains(CGPoint(x: -9.1393, y: 38.7223)))
    }

    @Test func worldPolygonsAreLoaded() {
        #expect(CountryAtlas.shared.worldPolygons.count > 100)
    }
}

struct SaverUIResourcesTests {
    @Test func resourceBundleIsFoundWithoutBundleModule() throws {
        let url = try #require(SaverUIResources.url(forResource: "ne_110m_countries", withExtension: "geojson"))
        #expect(url.path.contains(SaverUIResources.bundleName))
    }
}
