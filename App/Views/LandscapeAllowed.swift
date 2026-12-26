import SwiftUI
import UIKit

/// Answers which way the app may turn. Every screen is portrait except an open camera, which
/// fills the screen in landscape. Info.plist lists portrait only, so launch is always upright;
/// this delegate's answer replaces it once the app is running.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        LandscapeRequests.shared.isEmpty ? .portrait : .allButUpsideDown
    }
}

/// The views currently allowing landscape.
@MainActor
private final class LandscapeRequests {
    static let shared = LandscapeRequests()
    private var ids: Set<UUID> = []

    var isEmpty: Bool { ids.isEmpty }

    func set(_ id: UUID, allowed: Bool) {
        let wasEmpty = ids.isEmpty
        if allowed { ids.insert(id) } else { ids.remove(id) }
        guard ids.isEmpty != wasEmpty else { return }
        // Turns the interface right away: to landscape if the phone is already held that way,
        // or back to portrait when landscape is no longer allowed.
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                var controller = window.rootViewController
                while let current = controller {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    controller = current.presentedViewController
                }
            }
        }
    }
}

extension View {
    /// Lets the interface turn to landscape while this view is on screen and `allowed` is true.
    func landscapeAllowed(_ allowed: Bool) -> some View {
        modifier(LandscapeAllowed(allowed: allowed))
    }
}

private struct LandscapeAllowed: ViewModifier {
    let allowed: Bool
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { LandscapeRequests.shared.set(id, allowed: allowed) }
            .onChange(of: allowed) { LandscapeRequests.shared.set(id, allowed: allowed) }
            .onDisappear { LandscapeRequests.shared.set(id, allowed: false) }
    }
}
