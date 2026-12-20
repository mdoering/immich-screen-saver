import AppKit
import ScreenSaver

/// Development host: shows the saver view in one window per screen so it can
/// be iterated on without installing the bundle.
@main
@MainActor
final class DevHostApp: NSObject, NSApplicationDelegate {
    private var windows: [NSWindow] = []

    static func main() {
        let app = NSApplication.shared
        let delegate = DevHostApp()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        for screen in NSScreen.screens {
            let size = NSSize(width: screen.frame.width / 2, height: screen.frame.height / 2)
            let origin = NSPoint(
                x: screen.frame.midX - size.width / 2,
                y: screen.frame.midY - size.height / 2)
            let window = NSWindow(
                contentRect: NSRect(origin: origin, size: size),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false,
                screen: screen)
            window.title = "Immich Screen Saver (dev)"
            guard let view = ImmichScreenSaverView(frame: NSRect(origin: .zero, size: size), isPreview: false) else {
                continue
            }
            view.autoresizingMask = [.width, .height]
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
            view.startAnimation()
            windows.append(window)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
