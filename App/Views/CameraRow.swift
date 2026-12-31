import AVKit
import CamCore
import SwiftUI

/// One camera site in the route list. Collapsed rows show a refreshing snapshot; the selected
/// row expands to the shared live player, with the snapshot as its poster, and lets you switch
/// between the site's views when it has more than one. Swiping the expanded row left or right
/// asks for the next or previous site.
struct CameraRow: View {
    let site: RouteSite
    /// The view shown for this site.
    let view: RouteCamera
    let number: Int
    let traffic: TrafficReading?
    let isSelected: Bool
    let onTap: () -> Void
    let onChooseView: (String) -> Void
    /// Called with +1 (swiped left: next camera) or -1 (swiped right: previous camera).
    let onStep: (Int) -> Void

    private var camera: Camera { view.camera }

    var body: some View {
        Group {
            if isSelected {
                // Tapping the media or details collapses the row; the picker keeps its own taps.
                VStack(alignment: .leading, spacing: 10) {
                    ExpandedMedia(camera: camera)
                        .onTapGesture(perform: onTap)
                    if site.views.count > 1 { RouteViewPicker(site: site, view: view, onChoose: onChooseView) }
                    details
                        .contentShape(.rect)
                        .onTapGesture(perform: onTap)
                }
                .cameraSwipe(onStep: onStep)
            } else {
                HStack(alignment: .top, spacing: 12) {
                    SnapshotView(camera: camera, refreshSeconds: max(camera.snapshotRefreshSeconds, 60))
                        .frame(width: 128, height: 72)
                        .clipShape(.rect(cornerRadius: 6))
                    details
                }
                .contentShape(.rect)
                .onTapGesture(perform: onTap)
            }
        }
        .padding(.horizontal).padding(.vertical, 10)
        .background(isSelected ? Color.accentColor.opacity(0.08) : .clear)
    }

    private var details: some View {
        RouteCameraDetails(site: site, view: view, number: number, traffic: traffic)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Switches between the views at a route site.
struct RouteViewPicker: View {
    let site: RouteSite
    let view: RouteCamera
    let onChoose: (String) -> Void

    var body: some View {
        Picker("View", selection: Binding(get: { view.id }, set: onChoose)) {
            ForEach(Array(site.views.enumerated()), id: \.element.id) { index, view in
                Text(Self.label(view, index: index)).tag(view.id)
            }
        }
        .pickerStyle(.segmented)
    }

    private static func label(_ view: RouteCamera, index: Int) -> String {
        switch view.facing {
        case .ahead: "Ahead"
        case .behind: "Behind"
        case .side: "Looking \(view.viewCompass ?? "")"
        case nil: "View \(index + 1)"
        }
    }
}

/// A route camera's number, name, place along the route and status.
struct RouteCameraDetails: View {
    let site: RouteSite
    let view: RouteCamera
    let number: Int
    let traffic: TrafficReading?

    private var camera: Camera { view.camera }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(number)").font(.caption.bold().monospacedDigit()).foregroundStyle(.secondary)
                Text(camera.displayName).font(.subheadline.weight(.semibold)).lineLimit(2)
            }
            Text(metadata).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack(spacing: 6) {
                StatusBadge(camera: camera)
                if site.views.count > 1 {
                    Badge(text: "\(site.views.count) VIEWS", color: .blue)
                }
            }
            Text(direction).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            if let traffic { TrafficLabel(reading: traffic) }
        }
    }

    private var metadata: String {
        var parts = [Format.distance(view.distanceAlong), "~\(Format.duration(view.eta))"]
        if let place = camera.place { parts.append(place) }
        return parts.joined(separator: " · ")
    }

    /// Where to find your side of the road in the picture. Traffic keeps right, so your lanes are
    /// on the right when the camera looks the way you're going, and on the left when it looks back.
    private var direction: String {
        switch view.facing {
        case .ahead: "Your lanes: right side, moving away"
        case .behind: "Your lanes: left side, coming toward you"
        case .side: "Looking \(view.viewCompass ?? "")"
        case nil: "Camera direction unknown"
        }
    }
}

/// The estimated traffic speed at a camera: "~36 mph · Slow".
struct TrafficLabel: View {
    let reading: TrafficReading

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "car.fill").foregroundStyle(reading.congestion?.color ?? .secondary)
            Text(["~\(reading.milesPerHour) mph", reading.congestion?.label].compactMap { $0 }.joined(separator: " · "))
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Traffic")
        .accessibilityValue(["about \(reading.milesPerHour) miles per hour", reading.congestion?.label]
            .compactMap { $0 }.joined(separator: ", "))
    }
}

extension TrafficReading.Congestion {
    var label: String {
        switch self {
        case .clear: "Clear"
        case .slow: "Slow"
        case .heavy: "Heavy"
        }
    }

    var color: Color {
        switch self {
        case .clear: .green
        case .slow: .orange
        case .heavy: .red
        }
    }
}

/// The live player for a camera, with its refreshing snapshot as poster and fallback. Without
/// a subscription or a running trial, a live camera shows its snapshot and a play button.
struct ExpandedMedia: View {
    let camera: Camera
    /// Fills the space offered, uncropped and without AVKit's controls, instead of a 16:9 card.
    var fullScreen = false
    @Environment(FeedHealth.self) private var health
    @Environment(LivePlayback.self) private var playback
    @Environment(VideoAccess.self) private var access

    var body: some View {
        let isActive = playback.cameraID == camera.id
        ZStack {
            // Faster refresh while expanded; also the fallback when video can't play.
            SnapshotView(camera: camera, refreshSeconds: 30, showsOfflineText: true, fullScreen: fullScreen)
            if camera.hlsURL != nil {
                if !access.hasVideo {
                    playButton
                } else if isActive, playback.status != .failed {
                    video
                        .opacity(playback.status == .playing ? 1 : 0)
                        // The player appears under the finger that pressed play; untouchable
                        // while loading, that press can't reach its own pause control.
                        .allowsHitTesting(playback.status == .playing)
                    #if DEBUG
                    if playback.status == .playing { VehicleBoxesLayer(player: playback.player, isFullScreen: fullScreen) }
                    #endif
                    if playback.status == .loading {
                        ProgressView().tint(.white).padding(8).background(.black.opacity(0.5), in: .circle)
                    }
                }
            }
        }
        .modifier(MediaFrame(fullScreen: fullScreen))
        .overlay(alignment: .topTrailing) {
            if camera.hlsURL != nil, let end = access.trialEndsAt {
                trialBadge(end: end)
            }
        }
        .overlay(alignment: .bottomLeading) {
            // An offline snapshot already says so; this is for a dead stream beside a working camera.
            if camera.hlsURL != nil && isActive && playback.status == .failed && !health.isOffline(camera.id)
                && camera.snapshotURL != nil && !health.hasNoImage(camera.id) {
                Label("Live video unavailable — showing latest image", systemImage: "exclamationmark.triangle")
                    .font(.caption2).padding(6)
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 6)).padding(6)
            }
        }
    }

    @ViewBuilder private var video: some View {
        if fullScreen {
            // Opaque, so a snapshot of another shape doesn't show around the video.
            PlayerLayerView(player: playback.player).background(.black)
        } else {
            VideoPlayer(player: playback.player)
        }
    }

    /// Starts the free trial the first time; after it, opens the paywall. Playback itself
    /// starts from the screen that owns the selection, once `hasVideo` turns true.
    private var playButton: some View {
        Button(action: access.requestVideo) {
            VStack(spacing: 8) {
                Image(systemName: "play.fill")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 60, height: 60)
                    .background(.black.opacity(0.55), in: .circle)
                if access.trialPhase == .notStarted {
                    Text("Live video free for 72 hours")
                        .font(.caption.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.55), in: .capsule)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play live video")
    }

    /// Time left on the trial; tapping it offers the subscription early.
    private func trialBadge(end: Date) -> some View {
        Button { access.isPaywallPresented = true } label: {
            TimelineView(.everyMinute) { context in
                Text("Free trial · \(Format.remaining(end.timeIntervalSince(context.date))) left")
            }
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.ultraThinMaterial, in: .capsule)
            .padding(6)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows subscription options")
    }
}

/// A rounded 16:9 card, or all the space offered.
private struct MediaFrame: ViewModifier {
    let fullScreen: Bool

    func body(content: Content) -> some View {
        if fullScreen {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            content
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(.rect(cornerRadius: 8))
        }
    }
}

/// What a camera can show now: LIVE, SNAPSHOT (also for a stream that failed) or OFFLINE.
struct StatusBadge: View {
    let camera: Camera

    @Environment(FeedHealth.self) private var health
    @Environment(LivePlayback.self) private var playback

    var body: some View {
        let isActive = playback.cameraID == camera.id
        let hasFailed = isActive && playback.status == .failed
        // A stream that is actually playing outranks a stale error snapshot.
        let isOffline = health.isOffline(camera.id) && !(isActive && playback.status == .playing)
        // With the stream dead, a snapshot that can't be had leaves nothing to show.
        let hasNothing = hasFailed && (camera.snapshotURL == nil || health.hasNoImage(camera.id))
        if isOffline || hasNothing {
            Badge(text: "OFFLINE", color: .orange)
        } else if camera.hlsURL != nil && !hasFailed {
            Badge(text: "LIVE", color: .red)
        } else {
            Badge(text: "SNAPSHOT", color: .gray)
        }
    }
}

struct Badge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(color, in: .capsule)
    }
}
