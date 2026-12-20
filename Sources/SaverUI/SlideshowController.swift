import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import SaverCore
import SwiftUI
import Synchronization

/// What became of a photo handed to `SlideshowController.show`.
public enum ShowResult: Equatable, Sendable {
    /// On screen.
    case shown
    /// The image file could not be decoded; nothing changed on screen.
    case undecodable
    /// A `stop` (or, for `show(_:settings:)`, a newer show) overtook it; nothing changed on screen.
    case discarded
}

/// A photo decoded and ready to go on screen, its mini map already requested. Made by
/// `SlideshowController.prepare` while the previous photo is still showing, put on screen by `show(_:timing:)`.
@MainActor
public struct PreparedPhoto {
    public let item: PhotoItem
    let image: CGImage
    let settings: SaverSettings
    let map: PendingMap?
    /// The controller's stop count when it was prepared: a stop since then makes it stale.
    let epoch: Int

    /// Whether the mini map has arrived (or there is none to wait for).
    var isMapReady: Bool { map.map { $0.slot.result != nil } ?? true }
}

/// What `SlideshowController.prepare` produced.
@MainActor
public enum Preparation {
    case ready(PreparedPhoto)
    /// The image file could not be decoded.
    case undecodable
    /// A `stop` came in meanwhile.
    case discarded
}

/// A mini map being made; `slot` holds the result once it is there, so `show` can use it without waiting.
@MainActor
struct PendingMap {
    let task: Task<CGImage?, Never>
    let slot: MapSlot
}

@MainActor
final class MapSlot {
    /// `.some` once the map provider has answered (possibly with nil).
    var result: CGImage??
}

/// Renders one screen's slideshow into a layer: each photo gets its own image layer whose `contentsRect`
/// pans and zooms (Ken Burns) on the GPU, fading in over the previous photo.
///
/// A photo is first prepared (decoded, its map requested, `prepare`) and then shown (`show(_:timing:)`), so the
/// engine can prepare the next photo while the current one is on screen and change exactly on time.
@MainActor
public final class SlideshowController {
    public typealias MapProvider = @Sendable (PhotoMetadata, MapLevel) async -> CGImage?

    static let kenBurnsKey = "kenBurns"
    static let fadeKey = "crossfade"
    /// How long a photo waits for its mini map before it goes on screen without one; the map follows when ready.
    static let mapGrace: Duration = .milliseconds(300)

    private let hostLayer: CALayer
    /// The screen's size in pixels: the fallback for the Ken Burns plan, and what photos are downscaled to.
    /// The view updates it once it knows its screen.
    public var screenPixelSize: CGSize
    private let showsOverlay: Bool
    private let mapProvider: MapProvider?
    private let formatter = InfoLineFormatter()

    /// The view the info line and messages are hosted in. Without one no overlay is shown.
    public var overlayHost: NSView? {
        didSet {
            guard overlayHost !== oldValue, let hostingView else { return }
            hostingView.removeFromSuperview()
            if let overlayHost { attach(hostingView, to: overlayHost) } else { self.hostingView = nil }
        }
    }

    /// The photo most recently put on screen.
    public private(set) var lastShownID: String?

    let overlayModel = OverlayModel()
    /// Turns an image file into a bitmap off the main actor. Replaceable so tests can hold a decode open.
    var decoder: @Sendable (URL) async -> CGImage? = { await SlideshowController.decodeImage(at: $0) }
    /// Plans the Ken Burns move from image size, screen size and faces. Replaceable so tests can fix the crop.
    var planner: (CGSize, CGSize, [CGRect]) -> KenBurnsPlan = { imageSize, screenSize, faces in
        var rng = SystemRandomNumberGenerator()
        return KenBurnsPlanner.plan(imageSize: imageSize, screenSize: screenSize, faces: faces, rng: &rng)
    }
    /// Attaches a map that missed the grace period to the photo already on screen. Exposed for tests.
    private(set) var lateMapTask: Task<Void, Never>?
    /// Called right after a photo went on screen. For tests.
    var didCommit: ((PhotoItem) -> Void)?

    /// Bumped by every show and by `stop`; a decode or late map that finishes under an older value is discarded.
    private var generation = 0
    /// Bumped by `stop` only: a photo prepared before the last stop never goes on screen.
    private var stopEpoch = 0
    /// The map of the most recent prepared photo that has not gone on screen yet; `stop` cancels it.
    private var preparedMapTask: Task<CGImage?, Never>?
    /// Image layers on screen, oldest first: at most the fading-out photo and the current one.
    private var imageLayers: [CALayer] = []
    private var mapTask: Task<CGImage?, Never>?
    private var hostingView: NSHostingView<OverlayRootView>?

    public init(hostLayer: CALayer, screenPixelSize: CGSize, showsOverlay: Bool, mapProvider: MapProvider? = nil) {
        self.hostLayer = hostLayer
        self.screenPixelSize = screenPixelSize
        self.showsOverlay = showsOverlay
        self.mapProvider = mapProvider
    }

    /// Prepares the photo and, unless a newer show or `stop` came in meanwhile, fades it in over the current one
    /// and starts its Ken Burns move. Returns once the photo is on screen or discarded.
    @discardableResult
    public func show(_ item: PhotoItem, settings: SaverSettings) async -> ShowResult {
        generation += 1
        let current = generation
        switch await prepare(item, settings: settings) {
        case .discarded:
            return .discarded
        case .undecodable:
            return current == generation ? .undecodable : .discarded
        case .ready(let prepared):
            guard current == generation else {
                prepared.map?.task.cancel()
                return .discarded
            }
            return show(prepared)
        }
    }

    /// Decodes the photo off the main actor and requests its mini map, giving the map a short grace period, so
    /// that `show(_:timing:)` can put it on screen at once. Leaves the screen alone.
    public func prepare(_ item: PhotoItem, settings: SaverSettings) async -> Preparation {
        let epoch = stopEpoch
        preparedMapTask?.cancel()
        let map = requestMap(for: item.metadata, settings: settings)
        preparedMapTask = map?.task

        let image = await decoder(item.fileURL)
        guard epoch == stopEpoch, let image else {
            drop(map)
            return epoch == stopEpoch ? .undecodable : .discarded
        }
        if let map, map.slot.result == nil {
            _ = await Self.value(of: map.task, within: Self.mapGrace)
            guard epoch == stopEpoch else {
                drop(map)
                return .discarded
            }
        }
        return .ready(PreparedPhoto(item: item, image: image, settings: settings, map: map, epoch: epoch))
    }

    /// Cancels the map of a photo that will not be shown.
    private func drop(_ map: PendingMap?) {
        guard let map else { return }
        map.task.cancel()
        if preparedMapTask == map.task { preparedMapTask = nil }
    }

    /// Fades a prepared photo in over the current one and starts its Ken Burns move, timed by `timing` (by
    /// default the photo's settings). A photo prepared before the last `stop` is discarded. The mini map
    /// shows with the photo if it is ready, otherwise it is added when it arrives.
    @discardableResult
    public func show(_ prepared: PreparedPhoto, timing: SlideScheduler? = nil) -> ShowResult {
        guard prepared.epoch == stopEpoch else {
            prepared.map?.task.cancel()
            return .discarded
        }
        generation += 1
        let current = generation
        mapTask?.cancel()
        mapTask = nil
        lateMapTask?.cancel()
        lateMapTask = nil
        if let map = prepared.map, preparedMapTask == map.task { preparedMapTask = nil }

        let settings = prepared.settings
        let scheduler =
            timing ?? SlideScheduler(secondsPerPhoto: settings.secondsPerPhoto, crossfade: SaverSettings.crossfadeSeconds)
        commit(prepared.image, item: prepared.item, scheduler: scheduler)
        let text = infoText(for: prepared.item.metadata, settings: settings)
        let early = prepared.map?.slot.result
        updateOverlay(text: text, map: early ?? nil)
        didCommit?(prepared.item)

        guard let pendingMap = prepared.map?.task, early == nil else { return .shown }
        if text != nil {
            mapTask = pendingMap
            lateMapTask = Task { [weak self] in
                let map = await pendingMap.value
                guard !Task.isCancelled, let self, current == self.generation else { return }
                self.mapTask = nil
                self.overlayModel.map = map
            }
        } else {
            pendingMap.cancel()
        }
        return .shown
    }

    /// Shows a message over the slideshow; nil hides it.
    public func showMessage(_ text: String?) {
        overlayModel.message = text
        if text != nil { ensureHostingView() }
    }

    /// Removes all layers, animations and the overlay. Decodes still in flight are discarded.
    public func stop() {
        generation += 1
        stopEpoch += 1
        mapTask?.cancel()
        mapTask = nil
        preparedMapTask?.cancel()
        preparedMapTask = nil
        lateMapTask?.cancel()
        lateMapTask = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in imageLayers {
            layer.removeAllAnimations()
            layer.removeFromSuperlayer()
        }
        CATransaction.commit()
        imageLayers = []
        hostingView?.removeFromSuperview()
        hostingView = nil
        overlayModel.infoText = nil
        overlayModel.map = nil
        overlayModel.message = nil
    }

    // MARK: Layers

    private func commit(_ image: CGImage, item: PhotoItem, scheduler: SlideScheduler) {
        // Plan for the shape actually on screen (the preview, a resized view); the pixel size is the fallback.
        let bounds = hostLayer.bounds.size
        let screen = bounds.width > 0 && bounds.height > 0 ? bounds : screenPixelSize
        let photoSize = CGSize(width: image.width, height: image.height)
        let showsWhole = PhotoSizing.showsWhole(photo: photoSize, screen: screen)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // A photo that is still fading out when the next one arrives goes at once, so at most two layers remain.
        let previous = imageLayers.last
        for layer in imageLayers.dropLast() {
            layer.removeAllAnimations()
            layer.removeFromSuperlayer()
        }

        let layer = CALayer()
        layer.frame = hostLayer.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.contentsGravity = .resize
        let move: CAAnimation
        layer.contents = image
        if showsWhole {
            // A photo whose shape differs from the screen's is shown whole on black, growing gently until it
            // fits the screen exactly, so it still moves but is never cut off.
            layer.contentsGravity = .resizeAspect
            layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            move = Self.wholePhotoAnimation(planned: scheduler.plannedMoveDuration, total: scheduler.animationDuration)
        } else {
            let plan = planner(photoSize, screen, item.metadata.faces)
            let start = Self.contentsRectFromPlan(plan.start)
            let end = Self.contentsRectFromPlan(plan.end)
            layer.contentsRect = Self.lateTail(from: start, to: end, planned: scheduler.plannedMoveDuration,
                                               extra: scheduler.animationDuration - scheduler.plannedMoveDuration)
            move = Self.kenBurnsAnimation(
                from: start, to: end, planned: scheduler.plannedMoveDuration, total: scheduler.animationDuration)
        }
        layer.opacity = 1

        layer.add(move, forKey: Self.kenBurnsKey)

        // The fade gets its own transaction, so its completion block runs when the fade ends (or is removed),
        // not when the much longer Ken Burns move does. Then the photo underneath is no longer visible.
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak previous] in
            MainActor.assumeIsolated {
                guard let self, let previous else { return }
                self.retire(previous)
            }
        }
        layer.add(Self.fadeInAnimation(duration: scheduler.crossfade), forKey: Self.fadeKey)
        CATransaction.commit()

        // Image layers stay below anything else in the host layer (such as a hosted overlay view's layer).
        if let previous {
            hostLayer.insertSublayer(layer, above: previous)
        } else {
            hostLayer.insertSublayer(layer, at: 0)
        }
        CATransaction.commit()

        imageLayers = [previous, layer].compactMap { $0 }
        lastShownID = item.metadata.id
    }

    /// Pans and zooms `contentsRect` linearly and holds the end crop until the layer is removed.
    /// The Ken Burns move: the whole planned path from `start` to `end` over `planned` seconds (the photo's time
    /// on screen plus the fade), then a tail at the same speed until `total`, which only shows when the next photo
    /// is late. The full path is seen whenever the next photo comes on time.
    nonisolated static func kenBurnsAnimation(from start: CGRect, to end: CGRect, planned: Double, total: Double)
        -> CAKeyframeAnimation
    {
        let animation = CAKeyframeAnimation(keyPath: "contentsRect")
        let extra = max(total - planned, 0)
        let tail = lateTail(from: start, to: end, planned: planned, extra: extra)
        animation.values = [NSValue(rect: start), NSValue(rect: end), NSValue(rect: tail)]
        let split = total > 0 ? min(max(planned / total, 0), 1) : 1
        animation.keyTimes = [0, NSNumber(value: split), 1]
        animation.calculationMode = .linear
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.duration = total
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        return animation
    }

    /// How small a photo shown whole starts, relative to fitting the screen exactly.
    nonisolated static let wholePhotoStartScale = 0.94

    /// The move of a photo shown whole: it grows from `wholePhotoStartScale` to exactly fitting the screen over
    /// `planned` seconds, then holds (growing further would cut it off).
    nonisolated static func wholePhotoAnimation(planned: Double, total: Double) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "transform.scale")
        animation.values = [wholePhotoStartScale, 1.0, 1.0]
        let split = total > 0 ? min(max(planned / total, 0), 1) : 1
        animation.keyTimes = [0, NSNumber(value: split), 1]
        animation.calculationMode = .linear
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.duration = total
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        return animation
    }

    /// Where the move would be `extra` seconds past `end` at the planned speed, kept safe: it never zooms out past
    /// the widest planned crop (which is known to stay inside the photo), zooms in at most 3% more than planned
    /// (the photo was fetched with a little margin), and stays inside the photo.
    nonisolated static func lateTail(from start: CGRect, to end: CGRect, planned: Double, extra: Double) -> CGRect {
        guard planned > 0, extra > 0, end.width > 0, end.height > 0, start.width > 0 else { return end }
        let k = extra / planned
        // Size: continue the zoom, scaling width and height together so the crop keeps the screen's shape.
        let widest = max(start.width, end.width)
        var width = end.width + (end.width - start.width) * k
        width = min(max(width, end.width / 1.03), widest)
        let scale = width / end.width
        let size = CGSize(width: end.width * scale, height: end.height * scale)
        // Centre: continue the pan, then keep the whole crop inside the unit rect.
        let centre = CGPoint(x: end.midX + (end.midX - start.midX) * k, y: end.midY + (end.midY - start.midY) * k)
        let x = min(max(centre.x - size.width / 2, 0), max(1 - size.width, 0))
        let y = min(max(centre.y - size.height / 2, 0), max(1 - size.height, 0))
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    nonisolated static func fadeInAnimation(duration: Double) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 0
        animation.toValue = 1
        animation.duration = duration
        return animation
    }

    /// Removes a photo once the next one has faded in over it. A layer that a later commit or `stop` already
    /// removed, or that is the current photo, is left alone.
    private func retire(_ layer: CALayer) {
        guard imageLayers.contains(where: { $0 === layer }), imageLayers.last !== layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        layer.removeFromSuperlayer()
        CATransaction.commit()
        imageLayers.removeAll { $0 === layer }
    }

    /// Converts a Ken Burns crop (unit rect, origin top-left) to a `contentsRect` (unit rect, origin bottom-left).
    nonisolated static func contentsRectFromPlan(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: 1 - rect.minY - rect.height, width: rect.width, height: rect.height)
    }

    /// Decodes an image file into a bitmap on a background thread. Nil when the file is missing or unreadable.
    nonisolated static func decodeImage(at url: URL) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            return CGImageSourceCreateImageAtIndex(source, 0, options)
        }.value
    }

    /// The task's value if it finishes within `timeout`, otherwise nil. The task itself keeps running.
    nonisolated static func value<T: Sendable>(of task: Task<T, Never>, within timeout: Duration) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let gate = ResumeOnce(continuation)
            let timer = Task {
                try? await Task.sleep(for: timeout)
                gate.resume(with: nil)
            }
            Task {
                let value = await task.value
                // Hand the value over first: once cancelled, the timer races to report a timeout.
                gate.resume(with: value)
                timer.cancel()
            }
        }
    }

    // MARK: Overlay

    private func infoText(for metadata: PhotoMetadata, settings: SaverSettings) -> String? {
        guard showsOverlay, settings.showInfoLine else { return nil }
        return formatter.text(for: metadata, home: settings.home)
    }

    private func requestMap(for metadata: PhotoMetadata, settings: SaverSettings) -> PendingMap? {
        guard showsOverlay, settings.showInfoLine, settings.showMiniMap, let mapProvider,
            let latitude = metadata.latitude, let longitude = metadata.longitude
        else { return nil }
        let meters = settings.home.map {
            distanceMeters(
                fromLatitude: $0.latitude, longitude: $0.longitude, toLatitude: latitude, longitude: longitude)
        }
        let level = MapLevel.forDistance(meters: meters)
        let slot = MapSlot()
        let task = Task {
            let map = await mapProvider(metadata, level)
            slot.result = .some(map)
            return map
        }
        return PendingMap(task: task, slot: slot)
    }

    /// Called right after the new photo starts fading in, so the line changes with the photo.
    private func updateOverlay(text: String?, map: CGImage?) {
        overlayModel.infoText = text
        overlayModel.map = text == nil ? nil : map
        if text != nil { ensureHostingView() }
    }

    private func ensureHostingView() {
        guard hostingView == nil, let overlayHost else { return }
        let view = NSHostingView(rootView: OverlayRootView(model: overlayModel))
        attach(view, to: overlayHost)
        hostingView = view
    }

    private func attach(_ view: NSHostingView<OverlayRootView>, to host: NSView) {
        view.sizingOptions = []
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
    }
}

/// Resumes a continuation with the first value offered and ignores later ones.
private final class ResumeOnce<T: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<T?, Never>?>

    init(_ continuation: CheckedContinuation<T?, Never>) {
        self.continuation = Mutex(continuation)
    }

    func resume(with value: T?) {
        let pending = continuation.withLock { stored in
            defer { stored = nil }
            return stored
        }
        pending?.resume(returning: value)
    }
}
