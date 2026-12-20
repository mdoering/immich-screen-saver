import AppKit
import SaverCore
import SaverUI
import ScreenSaver

/// Principal class of the saver bundle; also compiled into DevHost. All slideshow logic lives in SaverUI:
/// this view hosts one screen's `SlideshowController` and attaches it to `SaverEngine.shared` while animating.
@objc(ImmichScreenSaverView)
final class ImmichScreenSaverView: ScreenSaverView {
    /// Screen ids for views without a display number (the preview, or no window yet). Negative, so they never
    /// collide with a `CGDirectDisplayID`.
    private static var nextFallbackID = -1

    private var controller: SlideshowController?
    private var lifecycle: LifecycleGuard?
    private var attachedScreen: ScreenID?

    override init?(frame: NSRect, isPreview: Bool) {
        // macOS 26's host keeps stale instances alive in a lingering process that even keeps a previously
        // selected saver loaded (docs/host-findings.md): end the full-screen process after willstop. Only in
        // the .saver bundle, never in DevHost.
        LifecycleGuard.exitAfterWillStop = Bundle(for: ImmichScreenSaverView.self).bundleURL.pathExtension == "saver"
        super.init(frame: frame, isPreview: isPreview)
        wantsLayer = true
        // Animation is layer-driven; animateOneFrame does nothing.
        animationTimeInterval = 1.0 / 2
        layer?.backgroundColor = NSColor.black.cgColor

        // Photos go into a layer-hosting subview whose layer tree AppKit leaves alone. Sublayers added straight
        // to this view's own AppKit-managed layer end up hidden behind its drawn black background on macOS 26,
        // while the overlay (a later subview) stays visible above.
        let photoView = NSView(frame: NSRect(origin: .zero, size: frame.size))
        let photoLayer = CALayer()
        photoLayer.backgroundColor = NSColor.black.cgColor
        photoView.layer = photoLayer
        photoView.wantsLayer = true
        photoView.autoresizingMask = [.width, .height]
        addSubview(photoView)

        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let controller = SlideshowController(
            hostLayer: photoLayer,
            screenPixelSize: CGSize(width: frame.width * scale, height: frame.height * scale),
            showsOverlay: !isPreview,
            mapProvider: SaverEngine.shared.mapProvider { [weak self] in
                self?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            })
        controller.overlayHost = self
        self.controller = controller
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var hasConfigureSheet: Bool { true }

    /// A fresh Options window on every call.
    override var configureSheet: NSWindow? { OptionsWindowController.makeSheetWindow(for: .shared) }

    override func animateOneFrame() {}

    /// Nothing to draw: the layers show the photos, and ScreenSaverView's own black fill is not needed.
    override func draw(_ rect: NSRect) {}

    override func startAnimation() {
        super.startAnimation()
        guard let controller else { return }
        detach()

        // Photos are fetched for what is on screen: the whole display, or just the preview's thumbnail.
        let screen = window?.screen
        if let screen {
            let scale = screen.backingScaleFactor
            let size = isPreview ? bounds.size : screen.frame.size
            controller.screenPixelSize = CGSize(width: size.width * scale, height: size.height * scale)
        }
        let id = Self.screenID(of: isPreview ? nil : screen)
        attachedScreen = id

        if lifecycle == nil {
            // Stopping through stopAnimation also halts ScreenSaverView's own animation timer.
            lifecycle = LifecycleGuard(isPreview: isPreview) { [weak self] in self?.stopAnimation() }
        }
        lifecycle?.cancelPendingExit()
        SaverEngine.shared.attach(screen: id, controller: controller, isPreview: isPreview)
    }

    override func stopAnimation() {
        super.stopAnimation()
        detach()
    }

    private func detach() {
        guard let attachedScreen else { return }
        self.attachedScreen = nil
        // Owner-checked: if a newer view took over this screen, its slideshow keeps running.
        SaverEngine.shared.detach(screen: attachedScreen, controller: controller)
    }

    /// The display number of `screen`, or a fresh negative id without one.
    private static func screenID(of screen: NSScreen?) -> ScreenID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        if let number = screen?.deviceDescription[key] as? NSNumber {
            return ScreenID(raw: number.intValue)
        }
        defer { nextFallbackID -= 1 }
        return ScreenID(raw: nextFallbackID)
    }
}
