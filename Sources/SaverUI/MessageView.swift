import SwiftUI

/// A status message (not configured, server unreachable, no photos) centred on black, filling the view.
public struct MessageView: View {
    let text: String

    public init(text: String) {
        self.text = text
    }

    public var body: some View {
        ZStack {
            Color.black
            Text(text)
                .font(.title3)
                .foregroundStyle(.white.secondary)
                .multilineTextAlignment(.center)
                .padding(48)
        }
    }
}
