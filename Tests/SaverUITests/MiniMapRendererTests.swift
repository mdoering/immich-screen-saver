import CoreGraphics
import Testing

import SaverCore

@testable import SaverUI

struct MiniMapRendererTests {
    private let size = CGSize(width: 120, height: 80)

    private func pixels(_ image: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        data.withUnsafeMutableBytes { buffer in
            let ctx = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return data
    }

    private func hasVisiblePixels(_ image: CGImage) -> Bool {
        let data = pixels(image)
        return stride(from: 3, to: data.count, by: 4).contains { data[$0] > 0 }
    }

    @Test func rendersWorldAndCountryAtRequestedSize() async throws {
        let renderer = MiniMapRenderer()
        for level in [MapLevel.world, .country] {
            let image = try #require(
                await renderer.image(latitude: 38.7223, longitude: -9.1393, level: level, pointSize: size, scale: 2))
            #expect(image.width == 240)
            #expect(image.height == 160)
            #expect(hasVisiblePixels(image))
        }
    }

    @Test func seaPointAtCountryLevelFallsBackToWorld() async throws {
        let renderer = MiniMapRenderer()
        let sea = try #require(
            await renderer.image(latitude: 30, longitude: -40, level: .country, pointSize: size, scale: 2))
        let world = try #require(
            await renderer.image(latitude: 30, longitude: -40, level: .world, pointSize: size, scale: 2))
        #expect(sea.width == 240 && sea.height == 160)
        #expect(pixels(sea) == pixels(world))
    }

    @Test func countryLevelDiffersFromWorldForLand() async throws {
        let renderer = MiniMapRenderer()
        let country = try #require(
            await renderer.image(latitude: 38.7223, longitude: -9.1393, level: .country, pointSize: size, scale: 2))
        let world = try #require(
            await renderer.image(latitude: 38.7223, longitude: -9.1393, level: .world, pointSize: size, scale: 2))
        #expect(pixels(country) != pixels(world))
    }

    // MARK: Country frame

    private let aspect = 120.0 / 80.0

    private func frame(_ lat: Double, _ lon: Double) throws -> CGRect {
        try #require(MiniMapRenderer().countryFrame(latitude: lat, longitude: lon, aspect: aspect))
    }

    @Test func lisbonFrameCoversMainlandOnly() throws {
        let f = try frame(38.7223, -9.1393)
        // Azores (lon below -25) and Madeira (below -16) are outside; the mainland is inside.
        #expect(f.minX > -14 && f.maxX < -3)
        #expect(f.minY > 36 && f.maxY < 43)
        #expect(f.contains(CGPoint(x: -9.1393, y: 38.7223)))
        #expect(f.contains(CGPoint(x: -7.0, y: 41.8)))
    }

    @Test func parisFrameCoversMetropolitanFranceOnly() throws {
        let f = try frame(48.8566, 2.3522)
        #expect(f.minX > -10)
        #expect(f.contains(CGPoint(x: -4.5, y: 48.4)))
        #expect(f.contains(CGPoint(x: 7.7, y: 48.6)))
    }

    @Test func tinyLandmassGetsFixedWindowAroundPoint() throws {
        for (lat, lon) in [(35.8997, 14.5146), (49.6116, 6.1319)] {  // Malta, Luxembourg
            let f = try frame(lat, lon)
            #expect(abs(f.midX - lon) < 1e-9 && abs(f.midY - lat) < 1e-9)
            // The 4 x 3 degree window is widened to the 3:2 image aspect (4.5 x 3); nothing else is added.
            #expect(abs(f.width - 4.5) < 1e-9)
            #expect(abs(f.height - 3) < 1e-9)
            let square = try #require(MiniMapRenderer().countryFrame(latitude: lat, longitude: lon, aspect: 4.0 / 3.0))
            #expect(abs(square.width - 4) < 1e-9 && abs(square.height - 3) < 1e-9)
        }
    }

    @Test func frameKeepsImageAspect() throws {
        for aspect in [1.5, 1.0, 0.5] {
            for (lat, lon) in [(38.7223, -9.1393), (48.8566, 2.3522), (49.6116, 6.1319)] {
                let f = try #require(MiniMapRenderer().countryFrame(latitude: lat, longitude: lon, aspect: aspect))
                #expect(abs(f.width / f.height - aspect) < 1e-9)
            }
        }
    }

    @Test func seaPointHasNoCountryFrame() {
        #expect(MiniMapRenderer().countryFrame(latitude: 30, longitude: -40, aspect: aspect) == nil)
    }
}
