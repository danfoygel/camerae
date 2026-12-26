import AVFoundation
import CamCore
import SwiftUI

/// The open camera filling the screen, shown while the phone is held sideways. Swiping steps
/// through cameras; a tap hides or shows the details and view picker over the picture.
struct FullScreenCamera<Details: View, ViewPicker: View>: View {
    let camera: Camera
    /// Called with +1 (swiped left: next) or -1 (swiped right: previous).
    let onStep: (Int) -> Void
    @ViewBuilder let details: Details
    @ViewBuilder let viewPicker: ViewPicker

    @State private var showsDetails = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ExpandedMedia(camera: camera, fullScreen: true)
                .id(camera.id) // a new camera never shows the last one's snapshot
                .ignoresSafeArea(edges: .vertical)
                .contentShape(.rect)
                .onTapGesture { withAnimation(.easeInOut(duration: 0.2)) { showsDetails.toggle() } }
                .cameraSwipe(onStep: onStep)
            if showsDetails {
                VStack {
                    details
                        .padding(10)
                        .background(.ultraThinMaterial, in: .rect(cornerRadius: 10))
                        .frame(maxWidth: 340, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .allowsHitTesting(false) // swipes and taps go to the picture
                    Spacer()
                    viewPicker
                        .background(.ultraThinMaterial, in: .capsule)
                        .frame(maxWidth: 380)
                }
                .padding(.vertical, 12)
                .transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }
}

/// The bare picture from a player, without AVKit's controls: they would compete with the
/// full-screen view's own taps and swipes.
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        view.playerLayer.player = player
    }

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
