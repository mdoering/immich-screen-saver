import Foundation

/// Locates the SwiftPM resource bundle of this module without `Bundle.module`.
///
/// In the screen saver, `Bundle.main` is the host (legacyScreenSaver), and the generated `Bundle.module`
/// accessor traps when it does not find the bundle there. So the lookup starts at the bundle that contains
/// this code (the `.saver`, the app, or the xctest bundle) and returns nil instead of crashing.
enum SaverUIResources {
    private final class Anchor {}

    static let bundleName = "ImmichScreenSaver_SaverUI.bundle"

    static let bundle: Bundle? = {
        let own = Bundle(for: Anchor.self)
        let candidates: [URL?] = [
            own.resourceURL,  // .saver / .app: Contents/Resources
            own.bundleURL.deletingLastPathComponent(),  // swift test: next to the .xctest bundle
            Bundle.main.resourceURL,
            Bundle.main.bundleURL.deletingLastPathComponent(),
        ]
        for case let directory? in candidates {
            if let found = Bundle(url: directory.appendingPathComponent(bundleName)) { return found }
        }
        return nil
    }()

    static func url(forResource name: String, withExtension ext: String) -> URL? {
        bundle?.url(forResource: name, withExtension: ext)
    }
}
