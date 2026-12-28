import AVFoundation
import SwiftUI

@main
struct CameraeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var catalog = CatalogStore()
    @State private var playback = LivePlayback()
    @State private var health = FeedHealth()
    @State private var access = VideoAccess()
    @Environment(\.scenePhase) private var scenePhase
    @State private var wasInBackground = false

    init() {
        // Muted camera video should never interrupt the user's own audio.
        try? AVAudioSession.sharedInstance().setCategory(.ambient, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            NearbyMapView()
                .environment(catalog)
                .environment(playback)
                .environment(health)
                .environment(access)
                .sheet(isPresented: $access.isPaywallPresented) {
                    PaywallView().environment(access)
                }
                #if DEBUG
                .modifier(BugReportsRoot(catalog: catalog, access: access))
                #endif
                .task { await catalog.load() }
                .task { await access.refreshSubscription() }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .background { wasInBackground = true }
            guard scenePhase == .active else { return }
            // Not after a mere glance at Control Center, which leaves the video playing.
            let isReturning = wasInBackground
            wasInBackground = false
            Task { await catalog.refresh() }
            Task {
                await access.refresh()
                // Only now: the trial or the subscription may have run out in the meantime.
                if isReturning, access.hasVideo { playback.restart() }
            }
        }
    }
}
