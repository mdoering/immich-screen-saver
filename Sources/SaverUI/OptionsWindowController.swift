import AppKit
import ImmichKit
import SaverCore
import SwiftUI

/// Builds the window that hosts the Options form: the screen saver's `configureSheet`, or a plain window in
/// DevHost.
@MainActor
public enum OptionsWindowController {
    /// Windows on screen. Nothing else owns them while a sheet is open, so they are kept here until closed.
    private static var shown: [ObjectIdentifier: NSWindow] = [:]

    /// A new window on every call (the saver's Options button is unreliable when a window is reused), sized
    /// about 520×640, showing the form for `model`. Cancel and Save end the sheet, or hide the window when it
    /// is not a sheet.
    public static func makeSheetWindow(model: OptionsModel) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 640),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Immich Screen Saver"
        window.isReleasedWhenClosed = false
        let id = ObjectIdentifier(window)
        window.contentView = NSHostingView(
            rootView: OptionsView(model: model) { [weak window] in
                shown[id] = nil
                guard let window else { return }
                end(window)
            })
        shown[id] = window
        return window
    }

    /// A sheet window for `engine`'s stores and the production client.
    public static func makeSheetWindow(for engine: SaverEngine) -> NSWindow {
        makeSheetWindow(
            model: OptionsModel(
                store: engine.settingsStore, secrets: engine.secretStore, cache: engine,
                clientFactory: { ImmichClient(endpoint: $0, apiKey: $1) }))
    }

    private static func end(_ window: NSWindow) {
        if let parent = window.sheetParent {
            parent.endSheet(window)
        } else {
            window.orderOut(nil)
        }
    }
}
