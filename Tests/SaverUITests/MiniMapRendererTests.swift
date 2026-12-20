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
}
