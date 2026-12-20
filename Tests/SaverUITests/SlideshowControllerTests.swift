import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import Testing
import UniformTypeIdentifiers

import SaverCore

@testable import SaverUI

struct ContentsRectTests {
    @Test func flipsTopLeftPlanRectToBottomLeftContentsRect() {
        let rect = SlideshowController.contentsRectFromPlan(CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
        #expect(rect == CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5))
    }

    @Test func keepsXAndSizeAndMirrorsY() {
        let rect = SlideshowController.contentsRectFromPlan(CGRect(x: 0.25, y: 0.1, width: 0.6, height: 0.7))
        #expect(abs(rect.minX - 0.25) < 1e-12)
        #expect(abs(rect.minY - 0.2) < 1e-12)
        #expect(rect.size == CGSize(width: 0.6, height: 0.7))
        #expect(SlideshowController.contentsRectFromPlan(CGRect(x: 0, y: 0, width: 1, height: 1))
            == CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}

/// Records which levels the map provider was asked for.
private final class MapCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var levels: [MapLevel] = []

    func record(_ level: MapLevel) { lock.withLock { levels.append(level) } }
    var all: [MapLevel] { lock.withLock { levels } }
}

@MainActor
struct SlideshowControllerTests {
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SlideshowControllerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func makeHost() -> CALayer {
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        return layer
    }

    /// Writes a tiny solid JPEG and returns a photo item for it.
    private func makeItem(
        id: String, latitude: Double? = nil, longitude: Double? = nil, city: String? = "Lisbon"
    ) throws -> PhotoItem {
        let width = 8
        let height = 6
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())
        let url = directory.appendingPathComponent("\(id).jpg")
        let destination = try #require(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        let metadata = PhotoMetadata(
            id: id, sourceKey: "test", takenLocal: Date(timeIntervalSince1970: 1_700_000_000), city: city,
            state: nil, country: "Portugal", latitude: latitude, longitude: longitude, pixelWidth: width,
            pixelHeight: height, faces: [])
        return PhotoItem(metadata: metadata, fileURL: url)
    }

    @Test func showCommitsLatestPhotoAndStopClearsLayers() async throws {
        let host = makeHost()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        let settings = SaverSettings()

        await controller.show(try makeItem(id: "a"), settings: settings)
        #expect(controller.lastShownID == "a")
        await controller.show(try makeItem(id: "b"), settings: settings)

        #expect(controller.lastShownID == "b")
        let sublayers = host.sublayers ?? []
        #expect((1...2).contains(sublayers.count))
        let top = try #require(sublayers.last)
        #expect(top.contents != nil)
        #expect(top.contentsGravity == .resize)
        #expect(top.frame == host.bounds)
        #expect(top.animation(forKey: SlideshowController.kenBurnsKey) != nil)

        controller.stop()
        #expect((host.sublayers ?? []).isEmpty)
        #expect(top.animationKeys() == nil)
    }

    @Test func kenBurnsAnimationRunsFromPlanStartToEndOverAnimationDuration() async throws {
        let host = makeHost()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        await controller.show(try makeItem(id: "a"), settings: SaverSettings(secondsPerPhoto: 20))

        let layer = try #require(host.sublayers?.last)
        let animation = try #require(
            layer.animation(forKey: SlideshowController.kenBurnsKey) as? CABasicAnimation)
        #expect(animation.keyPath == "contentsRect")
        #expect(animation.duration == 21.5)
        #expect(animation.fillMode == .forwards)
        #expect(animation.isRemovedOnCompletion == false)
        let from = try #require((animation.fromValue as? NSValue)?.rectValue)
        let to = try #require((animation.toValue as? NSValue)?.rectValue)
        #expect(from != to)
        #expect(layer.contentsRect == to)
        let fade = try #require(
            layer.animation(forKey: SlideshowController.fadeKey) as? CABasicAnimation)
        #expect(fade.keyPath == "opacity")
        #expect(fade.duration == SaverSettings.crossfadeSeconds)
    }

    @Test func missingFileIsSkipped() async throws {
        let host = makeHost()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        let item = try makeItem(id: "a")
        try FileManager.default.removeItem(at: item.fileURL)
        await controller.show(item, settings: SaverSettings())
        #expect(controller.lastShownID == nil)
        #expect((host.sublayers ?? []).isEmpty)
    }

    @Test func stopDuringDecodeDiscardsTheImage() async throws {
        let host = makeHost()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        controller.decoder = { url in
            enteredContinuation.yield()
            for await _ in release { break }
            return await SlideshowController.decodeImage(at: url)
        }

        let item = try makeItem(id: "a")
        let task = Task { await controller.show(item, settings: SaverSettings()) }
        for await _ in entered { break }
        controller.stop()
        releaseContinuation.yield()
        await task.value

        #expect(controller.lastShownID == nil)
        #expect((host.sublayers ?? []).isEmpty)
    }

    @Test func newerShowSupersedesAnOlderPendingOne() async throws {
        let host = makeHost()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        let slow = try makeItem(id: "slow")
        let fast = try makeItem(id: "fast")
        let slowURL = slow.fileURL
        let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        controller.decoder = { url in
            if url == slowURL {
                enteredContinuation.yield()
                for await _ in release { break }
            }
            return await SlideshowController.decodeImage(at: url)
        }

        let task = Task { await controller.show(slow, settings: SaverSettings()) }
        for await _ in entered { break }
        await controller.show(fast, settings: SaverSettings())
        releaseContinuation.yield()
        await task.value

        #expect(controller.lastShownID == "fast")
        #expect(host.sublayers?.count == 1)
    }

    @Test func infoLineAndMapFollowSettings() async throws {
        let host = makeHost()
        let calls = MapCalls()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: true,
            mapProvider: { _, level in
                calls.record(level)
                return nil
            })
        let lisbon = HomeLocation(latitude: 38.7223, longitude: -9.1393, label: "Lisbon")
        let item = try makeItem(id: "a", latitude: 38.73, longitude: -9.14)

        await controller.show(item, settings: SaverSettings(home: lisbon))
        #expect(calls.all == [.local])
        #expect(controller.overlayModel.infoText?.contains("Lisbon") == true)

        await controller.show(item, settings: SaverSettings(showMiniMap: false, home: lisbon))
        #expect(calls.all == [.local])
        #expect(controller.overlayModel.infoText != nil)

        await controller.show(item, settings: SaverSettings(showInfoLine: false, home: lisbon))
        #expect(calls.all == [.local])
        #expect(controller.overlayModel.infoText == nil)

        await controller.show(item, settings: SaverSettings())
        #expect(calls.all == [.local, .country])

        await controller.show(try makeItem(id: "b"), settings: SaverSettings(home: lisbon))
        #expect(calls.all == [.local, .country])
    }

    @Test func previewModeShowsNoInfoLineAndAsksForNoMap() async throws {
        let host = makeHost()
        let calls = MapCalls()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false,
            mapProvider: { _, level in
                calls.record(level)
                return nil
            })
        await controller.show(try makeItem(id: "a", latitude: 38.73, longitude: -9.14), settings: SaverSettings())
        #expect(calls.all.isEmpty)
        #expect(controller.overlayModel.infoText == nil)
        #expect(controller.lastShownID == "a")
    }

    @Test func overlayIsHostedInOverlayHostAndRemovedOnStop() async throws {
        let host = makeHost()
        let overlayHost = NSView(frame: CGRect(x: 0, y: 0, width: 160, height: 90))
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: true)
        controller.overlayHost = overlayHost

        await controller.show(try makeItem(id: "a"), settings: SaverSettings())
        #expect(overlayHost.subviews.count == 1)
        #expect(overlayHost.subviews.first?.frame == overlayHost.bounds)

        controller.stop()
        #expect(overlayHost.subviews.isEmpty)
        #expect(controller.overlayModel.infoText == nil)

        controller.showMessage("No photos")
        #expect(overlayHost.subviews.count == 1)
    }

    @Test func messageIsShownAndHidden() {
        let controller = SlideshowController(
            hostLayer: makeHost(), screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: true)
        controller.showMessage("Server unreachable")
        #expect(controller.overlayModel.message == "Server unreachable")
        controller.showMessage(nil)
        #expect(controller.overlayModel.message == nil)
    }
}
