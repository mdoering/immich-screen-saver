import AppKit
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore
import SaverCore
import SwiftUI

/// Renders one screen's slideshow into a layer: each photo gets its own image layer whose `contentsRect`
/// pans and zooms (Ken Burns) on the GPU, fading in over the previous photo.
@MainActor
public final class SlideshowController {
    public typealias MapProvider = @Sendable (PhotoMetadata, MapLevel) async -> CGImage?

    static let kenBurnsKey = "kenBurns"
    static let fadeKey = "crossfade"

    private let hostLayer: CALayer
    private let screenPixelSize: CGSize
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

    /// Bumped by every `show` and by `stop`; a decode that finishes under an older value is discarded.
    private var generation = 0
    /// Image layers on screen, oldest first: at most the fading-out photo and the current one.
    private var imageLayers: [CALayer] = []
    private var retireTask: Task<Void, Never>?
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
    public func show(_ item: PhotoItem, settings: SaverSettings) async {
        generation += 1
        let current = generation
        mapTask?.cancel()
        let pendingMap = requestMap(for: item.metadata, settings: settings)
        mapTask = pendingMap

        let image = await decoder(item.fileURL)
        guard current == generation, let image else {
            pendingMap?.cancel()
            return
        }
        let map = await pendingMap?.value
        guard current == generation else { return }
        mapTask = nil

        commit(image, item: item, settings: settings)
        updateOverlay(text: infoText(for: item.metadata, settings: settings), map: map)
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
        retireTask?.cancel()
        retireTask = nil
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
        var rng = SystemRandomNumberGenerator()
        let plan = KenBurnsPlanner.plan(
            imageSize: CGSize(width: image.width, height: image.height), screenSize: screenPixelSize,
            faces: item.metadata.faces, rng: &rng)
        let start = Self.contentsRectFromPlan(plan.start)
        let end = Self.contentsRectFromPlan(plan.end)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // A photo that is still fading out when the next one arrives goes at once, so at most two layers remain.
        retireTask?.cancel()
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

        let kenBurns = CABasicAnimation(keyPath: "contentsRect")
        kenBurns.fromValue = NSValue(rect: start)
        kenBurns.toValue = NSValue(rect: end)
        kenBurns.duration = scheduler.animationDuration
        kenBurns.timingFunction = CAMediaTimingFunction(name: .linear)
        kenBurns.fillMode = .forwards
        kenBurns.isRemovedOnCompletion = false
        layer.add(kenBurns, forKey: Self.kenBurnsKey)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = scheduler.crossfade
        layer.add(fade, forKey: Self.fadeKey)

        // Image layers stay below anything else in the host layer (such as a hosted overlay view's layer).
        if let previous {
            hostLayer.insertSublayer(layer, above: previous)
        } else {
            hostLayer.insertSublayer(layer, at: 0)
        }
        CATransaction.commit()

        imageLayers = [previous, layer].compactMap { $0 }
        lastShownID = item.metadata.id
        if let previous { retire(previous, after: scheduler.crossfade) }
    }

    /// Removes the previous photo once the new one has faded in over it.
    private func retire(_ layer: CALayer, after seconds: Double) {
        retireTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAllAnimations()
            layer.removeFromSuperlayer()
            CATransaction.commit()
            imageLayers.removeAll { $0 === layer }
        }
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
