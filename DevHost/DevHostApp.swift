import AppKit
import SaverCore
import SaverUI
import ScreenSaver

/// Development host: shows the saver view in one window per screen so it can be iterated on without
/// installing the bundle.
///
/// Settings and the API key come from DevHost's own defaults domain (never the installed saver's). Edit them
/// in the Settings window (Cmd-,), which shows the same Options form as the saver.
@main
@MainActor
final class DevHostApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var windows: [NSWindow] = []
    private var isTerminating = false
    private var settingsWindow: NSWindow?

    static func main() {
        let app = NSApplication.shared
        let delegate = DevHostApp()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The app's standard defaults are the io.github.mdoering.ImmichScreenSaver.DevHost domain; a suite with
        // the app's own bundle id would not work. The plain defaults store stands in for the Keychain.
        let defaults = UserDefaults.standard
        SaverEngine.configureShared(
            settingsStore: DefaultsSettingsStore(defaults: defaults), secretStore: DefaultsSecretStore(defaults: defaults))

        installMenu()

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
            window.isReleasedWhenClosed = false
            guard let view = ImmichScreenSaverView(frame: NSRect(origin: .zero, size: size), isPreview: false) else {
                NSLog("DevHost: ImmichScreenSaverView failed to initialise for screen %@", screen.localizedName)
                continue
            }
            view.autoresizingMask = [.width, .height]
            window.contentView = view
            window.delegate = self
            window.makeKeyAndOrderFront(nil)
            view.startAnimation()
            windows.append(window)
        }
    }

    private func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        appMenu.addItem(
            NSMenuItem(title: "Quit DevHost", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        NSApp.mainMenu = main
    }

    /// The Options form in an ordinary window; saving applies to the running slideshows.
    @objc private func showSettings() {
        if let settingsWindow, settingsWindow.isVisible {
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }
        let window = OptionsWindowController.makeSheetWindow(for: .shared)
        window.styleMask = [.titled, .closable]
        window.center()
        window.makeKeyAndOrderFront(nil)
        settingsWindow = window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        (window.contentView as? ScreenSaverView)?.stopAnimation()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Stops every slideshow and lets the engine persist history and cache index before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateNow }
        isTerminating = true
        stopAll()
        Task {
            await SaverEngine.shared.waitUntilStopped()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopAll()
    }

    private func stopAll() {
        for window in windows {
            (window.contentView as? ScreenSaverView)?.stopAnimation()
        }
    }
}
