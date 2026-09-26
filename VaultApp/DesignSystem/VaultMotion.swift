import SwiftUI

/// Small, tasteful motion primitives for Context. Every animation here is
/// interruptible, runs on the compositor (transform/opacity only), and honors
/// Reduce Motion. This is the single place that owns curve and duration.
enum VaultMotion {
    /// Fast, responsive feedback for a press. Feels like the interface heard
    /// the tap without any waiting.
    static let pressDuration: Double = 0.16
    /// Slightly slower, still-under-300ms settle for entering/changing values.
    static let settleDuration: Double = 0.24

    /// The curve Emil's design-eng philosophy favors: starts fast, ends
    /// gracefully (ease-out), never the sluggish ease-in.
    static let press: Animation = .easeOut(duration: pressDuration)
    static let settle: Animation = .easeOut(duration: settleDuration)
}

private struct VaultPressFeedback: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pressed = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed ? 0.975 : 1)
            .opacity(pressed ? 0.92 : 1)
            .animation(reduceMotion ? nil : VaultMotion.press as Animation?, value: pressed)
            // A raw DragGesture (even simultaneous, even minimumDistance 0)
            // claims the touch stream ahead of an ancestor ScrollView/List's
            // pan recognizer and silently breaks scrolling. onLongPressGesture
            // rides the same UILongPressGestureRecognizer family as our
            // .contextMenu long-presses, which already coexist with scrolling.
            .onLongPressGesture(minimumDuration: 0, maximumDistance: .infinity) { isPressing in
                pressed = isPressing
            } perform: {}
    }
}

extension View {
    /// Adds a subtle scale-on-press + slight dim, mirroring a real button's
    /// physical response. No-op under Reduce Motion.
    func vaultPressFeedback() -> some View {
        modifier(VaultPressFeedback())
    }
}
