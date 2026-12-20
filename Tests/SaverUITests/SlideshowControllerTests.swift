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

/// A small solid image for map providers to return.
private func solidImage(width: Int = 4, height: Int = 4) -> CGImage? {
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    ctx?.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
    ctx?.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx?.makeImage()
}

/// Polls `condition` every 10 ms until it holds or `timeout` passes.
@MainActor
private func eventually(timeout: Duration = .seconds(2), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

@MainActor
final class SlideshowControllerTests {
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SlideshowControllerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeHost() -> CALayer {
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: 160, height: 90)
        return layer
    }

    /// Writes a tiny JPEG and returns a photo item for it. `twoTone` paints the top half (in image space) red
    /// and the bottom half blue; `bare` leaves out date and place, so there is no info line text.
    private func makeItem(
        id: String, latitude: Double? = nil, longitude: Double? = nil, city: String? = "Lisbon",
        twoTone: Bool = false, bare: Bool = false, size: (width: Int, height: Int)? = nil
    ) throws -> PhotoItem {
        // 16:9 like the test screens, so the photo fills the screen with Ken Burns unless `size` says otherwise.
        let width = size?.width ?? (twoTone ? 32 : 16)
        let height = size?.height ?? (twoTone ? 18 : 9)
        let ctx = try #require(
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        if twoTone {
            // CGContext's origin is bottom-left, so the upper rect is the top of the image.
            ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
        } else {
            ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let image = try #require(ctx.makeImage())
        let url = directory.appendingPathComponent("\(id).jpg")
        let destination = try #require(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        let metadata = PhotoMetadata(
            id: id, sourceKey: "test", takenLocal: bare ? nil : Date(timeIntervalSince1970: 1_700_000_000),
            city: bare ? nil : city, state: nil, country: bare ? nil : "Portugal", latitude: latitude, longitude: longitude, pixelWidth: width,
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
            layer.animation(forKey: SlideshowController.kenBurnsKey) as? CAKeyframeAnimation)
        #expect(animation.keyPath == "contentsRect")
        // 20 s on screen, the 1.5 s fade, and headroom for a late successor.
        let total = 20 + 1.5 + SlideScheduler.lateHeadroom
        #expect(animation.duration == total)
        #expect(animation.fillMode == .forwards)
        #expect(animation.isRemovedOnCompletion == false)
        let values = try #require(animation.values as? [NSValue]).map(\.rectValue)
        #expect(values.count == 3)
        // The planned path ends exactly when the next photo has faded in: the full path is seen when on time.
        let keyTimes = try #require(animation.keyTimes).map(\.doubleValue)
        #expect(keyTimes.count == 3)
        #expect(abs(keyTimes[1] - 21.5 / total) < 1e-9)
        #expect(values[0] != values[1])
        #expect(layer.contentsRect == values[2])
    }

    @Test func lateTailContinuesThePanAtTheSameSpeed() {
        let start = CGRect(x: 0.0, y: 0.1, width: 0.8, height: 0.8)
        let end = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        // 10 s path; 2 s more at the same speed moves 0.02 further right.
        let tail = SlideshowController.lateTail(from: start, to: end, planned: 10, extra: 2)
        #expect(abs(tail.minX - 0.12) < 1e-9)
        #expect(tail.size == end.size)
    }

    @Test func lateTailStaysInsideThePhotoAndNeverZoomsOutPastThePlan() {
        // Zooming out towards the edge: the tail holds the widest planned size and stays inside the unit rect.
        let start = CGRect(x: 0.15, y: 0.15, width: 0.7, height: 0.7)
        let end = CGRect(x: 0.1, y: 0.0, width: 0.9, height: 0.9)
        let tail = SlideshowController.lateTail(from: start, to: end, planned: 5, extra: 3)
        #expect(tail.width <= 0.9 + 1e-9)
        #expect(tail.minX >= 0 && tail.maxX <= 1 + 1e-9)
        #expect(tail.minY >= 0 && tail.maxY <= 1 + 1e-9)
        // Zooming in fast: the tail zooms in at most 3% more than planned.
        let zoomIn = SlideshowController.lateTail(
            from: CGRect(x: 0, y: 0, width: 1, height: 1), to: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6),
            planned: 2, extra: 3)
        #expect(zoomIn.width >= 0.6 / 1.03 - 1e-9)
    }

    /// The fade is checked on its factory: on a layer outside any render tree (as in tests) Core Animation may
    /// finish and remove it at once, so its presence on the layer is not deterministic.
    @Test func fadeInRunsFromTransparentToOpaque() {
        let fade = SlideshowController.fadeInAnimation(duration: SaverSettings.crossfadeSeconds)
        #expect(fade.keyPath == "opacity")
        #expect(fade.fromValue as? Int == 0)
        #expect(fade.toValue as? Int == 1)
        #expect(fade.duration == 1.5)
    }

    @Test func missingFileIsSkipped() async throws {
        let host = makeHost()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        let item = try makeItem(id: "a")
        try FileManager.default.removeItem(at: item.fileURL)
        #expect(await controller.show(item, settings: SaverSettings()) == .undecodable)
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
        #expect(await task.value == .discarded)

        #expect(controller.lastShownID == nil)
        #expect((host.sublayers ?? []).isEmpty)
    }

    @Test func preparedPhotoGoesOnScreenOnlyWhenShown() async throws {
        let host = makeHost()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        await controller.show(try makeItem(id: "a"), settings: SaverSettings())

        guard case .ready(let prepared) = await controller.prepare(try makeItem(id: "b"), settings: SaverSettings())
        else {
            Issue.record("expected a prepared photo")
            return
        }
        #expect(controller.lastShownID == "a", "preparing leaves the current photo alone")
        #expect(host.sublayers?.count == 1)

        #expect(controller.show(prepared) == .shown)
        #expect(controller.lastShownID == "b")
    }

    @Test func preparedPhotoNeverReachesAStoppedController() async throws {
        let host = makeHost()
        let map = try #require(solidImage())
        let calls = MapCalls()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: true,
            mapProvider: { _, level in
                calls.record(level)
                return map
            })
        guard case .ready(let prepared) = await controller.prepare(
            try makeItem(id: "a", latitude: 38.73, longitude: -9.14), settings: SaverSettings())
        else {
            Issue.record("expected a prepared photo")
            return
        }
        controller.stop()

        #expect(controller.show(prepared) == .discarded)
        #expect(controller.lastShownID == nil)
        #expect((host.sublayers ?? []).isEmpty)
        #expect(controller.overlayModel.map == nil)
    }

    @Test func undecodablePhotoIsReportedByPrepare() async throws {
        let controller = SlideshowController(
            hostLayer: makeHost(), screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        let item = try makeItem(id: "a")
        try FileManager.default.removeItem(at: item.fileURL)
        guard case .undecodable = await controller.prepare(item, settings: SaverSettings()) else {
            Issue.record("expected undecodable")
            return
        }
    }

    /// A map that arrives after the grace period but before the photo goes on screen is shown with the photo.
    @Test func mapReadyByShowTimeIsShownWithThePhoto() async throws {
        let map = try #require(solidImage())
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let controller = SlideshowController(
            hostLayer: makeHost(), screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: true,
            mapProvider: { _, _ in
                for await _ in release { break }
                return map
            })
        guard case .ready(let prepared) = await controller.prepare(
            try makeItem(id: "a", latitude: 38.73, longitude: -9.14), settings: SaverSettings())
        else {
            Issue.record("expected a prepared photo")
            return
        }
        releaseContinuation.yield()
        #expect(await eventually { prepared.isMapReady })

        #expect(controller.show(prepared) == .shown)
        #expect(controller.overlayModel.map === map)
    }

    /// A photo whose successor comes late keeps moving: its Ken Burns move outlasts the delay and the fade.
    @Test func lateSuccessorFindsThePreviousPhotoStillMoving() async throws {
        let host = makeHost()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        let timing = SlideScheduler(secondsPerPhoto: 0.3, crossfade: SaverSettings.crossfadeSeconds)
        guard case .ready(let first) = await controller.prepare(try makeItem(id: "a"), settings: SaverSettings())
        else {
            Issue.record("expected a prepared photo")
            return
        }
        controller.show(first, timing: timing)
        let shownAt = ContinuousClock.now
        let firstLayer = try #require(host.sublayers?.last)

        // The successor is due after 0.3 s but is ready only after a second.
        try await Task.sleep(for: .seconds(1))
        guard case .ready(let second) = await controller.prepare(try makeItem(id: "b"), settings: SaverSettings())
        else {
            Issue.record("expected a prepared photo")
            return
        }
        controller.show(second, timing: timing)
        let onScreen = (ContinuousClock.now - shownAt) + .seconds(timing.crossfade)

        let move = try #require(firstLayer.animation(forKey: SlideshowController.kenBurnsKey))
        #expect(.seconds(move.duration) >= onScreen, "the old photo must not freeze before it has faded out")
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
        #expect(await task.value == .discarded)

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

    @Test func mapIsShownWithTheLineAndClearedWithoutIt() async throws {
        let map = try #require(solidImage())
        let controller = SlideshowController(
            hostLayer: makeHost(), screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: true,
            mapProvider: { _, _ in map })
        let item = try makeItem(id: "a", latitude: 38.73, longitude: -9.14)

        await controller.show(item, settings: SaverSettings())
        #expect(controller.overlayModel.map === map)

        await controller.show(item, settings: SaverSettings(showInfoLine: false))
        #expect(controller.overlayModel.infoText == nil)
        #expect(controller.overlayModel.map == nil)

        await controller.show(item, settings: SaverSettings())
        #expect(controller.overlayModel.map === map)
        await controller.show(try makeItem(id: "bare", latitude: 38.73, longitude: -9.14, bare: true),
            settings: SaverSettings())
        #expect(controller.overlayModel.infoText == nil)
        #expect(controller.overlayModel.map == nil)
    }

    @Test func slowMapDoesNotHoldThePhoto() async throws {
        let map = try #require(solidImage())
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let controller = SlideshowController(
            hostLayer: makeHost(), screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: true,
            mapProvider: { _, _ in
                for await _ in release { break }
                return map
            })

        let started = ContinuousClock.now
        await controller.show(try makeItem(id: "a", latitude: 38.73, longitude: -9.14), settings: SaverSettings())
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(controller.lastShownID == "a")
        #expect(controller.overlayModel.infoText != nil)
        #expect(controller.overlayModel.map == nil)

        releaseContinuation.yield()
        let late = try #require(controller.lateMapTask)
        await late.value
        #expect(controller.overlayModel.map === map)
    }

    @Test func lateMapIsDroppedAfterStop() async throws {
        let map = try #require(solidImage())
        let (release, releaseContinuation) = AsyncStream<Void>.makeStream()
        let controller = SlideshowController(
            hostLayer: makeHost(), screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: true,
            mapProvider: { _, _ in
                for await _ in release { break }
                return map
            })
        await controller.show(try makeItem(id: "a", latitude: 38.73, longitude: -9.14), settings: SaverSettings())
        let late = try #require(controller.lateMapTask)

        controller.stop()
        releaseContinuation.yield()
        await late.value
        #expect(controller.overlayModel.map == nil)
        #expect(controller.lateMapTask == nil)
    }

    /// Renders the layer tree from model values (the model `contentsRect` is the plan's end crop).
    private func centreColumn(of layer: CALayer) throws -> [(red: UInt8, blue: UInt8)] {
        let width = Int(layer.bounds.width)
        let height = Int(layer.bounds.height)
        var data = [UInt8](repeating: 0, count: width * height * 4)
        try data.withUnsafeMutableBytes { buffer in
            let ctx = try #require(
                CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            layer.render(in: ctx)
        }
        let x = width / 2
        return [height / 8, height / 2, height * 7 / 8].map { y in
            let offset = (y * width + x) * 4
            return (data[offset], data[offset + 2])
        }
    }

    @Test func topHalfPlanShowsTheTopOfTheImage() async throws {
        let host = makeHost()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        let topHalf = CGRect(x: 0, y: 0, width: 1, height: 0.5)
        controller.planner = { _, _, _ in KenBurnsPlan(start: topHalf, end: topHalf) }

        await controller.show(try makeItem(id: "tone", twoTone: true), settings: SaverSettings())
        let layer = try #require(host.sublayers?.last)
        #expect(layer.contentsRect == CGRect(x: 0, y: 0.5, width: 1, height: 0.5))

        for pixel in try centreColumn(of: host) {
            #expect(pixel.red > 200 && pixel.blue < 60, "expected red, got \(pixel)")
        }
    }

    @Test func plansForTheHostLayerShapeWhenItHasOne() async throws {
        let host = makeHost()
        var screens: [CGSize] = []
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 3840, height: 2160), showsOverlay: false)
        controller.planner = { image, screen, _ in
            screens.append(screen)
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            return KenBurnsPlan(start: unit, end: unit)
        }
        await controller.show(try makeItem(id: "a"), settings: SaverSettings())
        host.bounds = .zero
        await controller.show(try makeItem(id: "b"), settings: SaverSettings())
        #expect(screens == [CGSize(width: 160, height: 90), CGSize(width: 3840, height: 2160)])
    }

    @Test func photoOfAnotherShapeIsShownWholeAndGrowsToFit() async throws {
        let host = makeHost()
        let controller = SlideshowController(
            hostLayer: host, screenPixelSize: CGSize(width: 1920, height: 1080), showsOverlay: false)
        var planned = false
        controller.planner = { _, _, _ in
            planned = true
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            return KenBurnsPlan(start: unit, end: unit)
        }
        // A portrait photo on a landscape screen.
        await controller.show(try makeItem(id: "tall", size: (9, 16)), settings: SaverSettings(secondsPerPhoto: 10))
        let layer = try #require(host.sublayers?.last)
        #expect(!planned, "no crop is planned for a photo shown whole")
        #expect(layer.contentsGravity == .resizeAspect)
        #expect(layer.contentsRect == CGRect(x: 0, y: 0, width: 1, height: 1))
        let move = try #require(layer.animation(forKey: SlideshowController.kenBurnsKey) as? CAKeyframeAnimation)
        #expect(move.keyPath == "transform.scale")
        let scales = try #require(move.values as? [Double])
        #expect(scales == [SlideshowController.wholePhotoStartScale, 1, 1], "grows to fit, never past it")
        let keyTimes = try #require(move.keyTimes).map(\.doubleValue)
        #expect(abs(keyTimes[1] - 11.5 / (11.5 + SlideScheduler.lateHeadroom)) < 1e-9)

        // A 4:3 landscape photo on the 16:9 screen is shown whole too.
        await controller.show(try makeItem(id: "four-three", size: (8, 6)), settings: SaverSettings(secondsPerPhoto: 10))
        #expect(host.sublayers?.last?.contentsGravity == .resizeAspect)
        #expect(!planned)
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

    @Test func valueInTimeIsReturned() async {
        let task = Task<Int, Never> { 42 }
        #expect(await SlideshowController.value(of: task, within: .seconds(30)) == 42)
    }

    @Test func slowValueIsReportedAsTimeout() async {
        let task = Task<Int, Never> {
            try? await Task.sleep(for: .seconds(5))
            return 42
        }
        #expect(await SlideshowController.value(of: task, within: .milliseconds(50)) == nil)
        task.cancel()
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
