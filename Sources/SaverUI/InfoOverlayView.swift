import CoreGraphics
import Observation
import SwiftUI

/// What the overlay shows; the slideshow controller updates it with each photo.
@MainActor @Observable
final class OverlayModel {
    var infoText: String?
    var map: CGImage?
    var message: String?
}

/// The info line in the bottom-left corner: the mini map (when there is one) above the text, both left-aligned.
public struct InfoOverlayView: View {
    static let padding = 24.0

    let text: String?
    let map: CGImage?

    public init(text: String?, map: CGImage?) {
        self.text = text
        self.map = map
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let text {
                if let map {
                    Image(decorative: map, scale: 1)
                        .resizable()
                        .frame(
                            width: MiniMapRenderer.defaultSize.width, height: MiniMapRenderer.defaultSize.height)
                        .shadow(color: .black.opacity(0.6), radius: 3)
                }
                Text(text)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.8), radius: 3, x: 0, y: 1)
                    .lineLimit(1)
            }
        }
        .padding(Self.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}

/// Root of the hosted overlay: the info line, covered by a message when there is one.
struct OverlayRootView: View {
    let model: OverlayModel

    var body: some View {
        ZStack {
            InfoOverlayView(text: model.infoText, map: model.map)
            if let message = model.message {
                MessageView(text: message)
            }
        }
        .allowsHitTesting(false)
    }
}
