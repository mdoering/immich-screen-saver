import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import SaverCore
import SwiftUI
import Synchronization

/// Renders one screen's slideshow into a layer: each photo gets its own image layer whose `contentsRect`
/// pans and zooms (Ken Burns) on the GPU, fading in over the previous photo.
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

    /// Bumped by every `show` and by `stop`; a decode that finishes under an older value is discarded.
    private var generation = 0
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

    /// Decodes the photo off the main actor and, unless a newer `show` or `stop` came in meanwhile, fades it in
    /// over the current one and starts its Ken Burns move. Returns once the photo is on screen or discarded.
    /// The mini map gets a short grace period; if it is not ready by then, it is added when it arrives.
    public func show(_ item: PhotoItem, settings: SaverSettings) async {
        generation += 1
        let current = generation
        mapTask?.cancel()
        lateMapTask?.cancel()
        lateMapTask = nil
        let pendingMap = requestMap(for: item.metadata, settings: settings)
        mapTask = pendingMap

        let image = await decoder(item.fileURL)
        guard current == generation, let image else {
            pendingMap?.cancel()
            return
        }
        let early: CGImage?? = if let pendingMap { await Self.value(of: pendingMap, within: Self.mapGrace) } else { nil }
        guard current == generation else { return }

        commit(image, item: item, settings: settings)
        let text = infoText(for: item.metadata, settings: settings)
        updateOverlay(text: text, map: early ?? nil)

        guard let pendingMap else { return }
        if early != nil {
            mapTask = nil
        } else if text != nil {
            lateMapTask = Task { [weak self] in
                let map = await pendingMap.value
                guard !Task.isCancelled, let self, current == self.generation else { return }
                self.mapTask = nil
                self.overlayModel.map = map
            }
        } else {
            pendingMap.cancel()
            mapTask = nil
        }
    }

    /// Shows a message over the slideshow; nil hides it.
    public func showMessage(_ text: String?) {
        overlayModel.message = text
        if text != nil { ensureHostingView() }
    }

    /// Removes all layers, animations and the overlay. Decodes still in flight are discarded.
    public func stop() {
        generation += 1
        mapTask?.cancel()
        mapTask = nil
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

    private func commit(_ image: CGImage, item: PhotoItem, settings: SaverSettings) {
        let scheduler = SlideScheduler(
            secondsPerPhoto: settings.secondsPerPhoto, crossfade: SaverSettings.crossfadeSeconds)
        // Plan for the shape actually on screen (the preview, a resized view); the pixel size is the fallback.
        let bounds = hostLayer.bounds.size
        let screen = bounds.width > 0 && bounds.height > 0 ? bounds : screenPixelSize
        let plan = planner(CGSize(width: image.width, height: image.height), screen, item.metadata.faces)
        let start = Self.contentsRectFromPlan(plan.start)
        let end = Self.contentsRectFromPlan(plan.end)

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
        layer.contents = image
        layer.contentsRect = end
        layer.opacity = 1

        layer.add(
            Self.kenBurnsAnimation(from: start, to: end, duration: scheduler.animationDuration),
            forKey: Self.kenBurnsKey)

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
    nonisolated static func kenBurnsAnimation(from start: CGRect, to end: CGRect, duration: Double)
        -> CABasicAnimation
    {
        let animation = CABasicAnimation(keyPath: "contentsRect")
        animation.fromValue = NSValue(rect: start)
        animation.toValue = NSValue(rect: end)
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        return animation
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
                timer.cancel()
                gate.resume(with: value)
            }
        }
    }

    // MARK: Overlay

    private func infoText(for metadata: PhotoMetadata, settings: SaverSettings) -> String? {
        guard showsOverlay, settings.showInfoLine else { return nil }
        return formatter.text(for: metadata, home: settings.home)
    }

    private func requestMap(for metadata: PhotoMetadata, settings: SaverSettings) -> Task<CGImage?, Never>? {
        guard showsOverlay, settings.showInfoLine, settings.showMiniMap, let mapProvider,
            let latitude = metadata.latitude, let longitude = metadata.longitude
        else { return nil }
        let meters = settings.home.map {
            distanceMeters(
                fromLatitude: $0.latitude, longitude: $0.longitude, toLatitude: latitude, longitude: longitude)
        }
        let level = MapLevel.forDistance(meters: meters)
        return Task { await mapProvider(metadata, level) }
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
