import SwiftUI

extension View {
    /// Swiping left or right follows the finger, then calls `onStep` with +1 (swiped left: next
    /// camera) or -1 (swiped right: previous camera).
    func cameraSwipe(onStep: @escaping (Int) -> Void) -> some View {
        modifier(CameraSwipe(onStep: onStep))
    }
}

private struct CameraSwipe: ViewModifier {
    let onStep: (Int) -> Void
    @State private var dragOffset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .offset(x: dragOffset)
            // Simultaneous so vertical drags still scroll the list.
            .simultaneousGesture(swipe)
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                let t = value.translation
                // Follow the finger (damped) only for clearly horizontal drags.
                dragOffset = abs(t.width) > abs(t.height) * 1.5 ? t.width * 0.4 : 0
            }
            .onEnded { value in
                let t = value.translation
                let flick = value.predictedEndTranslation.width
                let horizontal = abs(t.width) > abs(t.height) * 1.5
                withAnimation(.spring(duration: 0.3)) { dragOffset = 0 }
                guard horizontal, abs(t.width) > 60 || abs(flick) > 200 else { return }
                onStep(t.width < 0 ? 1 : -1)
            }
    }
}
