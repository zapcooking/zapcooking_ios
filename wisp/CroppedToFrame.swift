import SwiftUI

extension View {
    /// For a picture that fills its frame (`scaledToFill`). On its own it takes the size it's
    /// drawn at, and `.frame(maxWidth: .infinity)` and `.clipped()` don't limit that, so a wide
    /// one makes everything around it wider than the screen. This takes only the offered space,
    /// and draws and gets taps only there.
    func croppedToFrame() -> some View {
        Color.clear
            .overlay { self }
            .clipped()
            .contentShape(Rectangle())
    }
}
