import AppKit
import ScreenSaver

/// Principal class of the saver bundle. Placeholder rendering until the
/// slideshow is wired in.
@objc(ImmichScreenSaverView)
final class ImmichScreenSaverView: ScreenSaverView {
    override func draw(_ rect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()

        let text = "Immich Screen Saver" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 32),
            .foregroundColor: NSColor.white,
        ]
        let size = text.size(withAttributes: attributes)
        let origin = NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2)
        text.draw(at: origin, withAttributes: attributes)
    }
}
