import CamCore
import MapKit
import SwiftUI

struct RouteView: View {
    let plan: PlannedRoute

    @Environment(CatalogStore.self) private var catalog
    @Environment(LivePlayback.self) private var playback
    @Environment(VideoAccess.self) private var access
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var traffic = RouteTraffic()
    @State private var optionID = 0
    /// The expanded site.
    @State private var selectedID: String?
    /// The view picked in each site, by site id; other sites show their best view.
    @State private var chosenViews: [String: String] = [:]
    @State private var liveOnly = false
    @State private var position: MapCameraPosition = .automatic
    /// The chosen route's edges, drawn for the map's current zoom.
    @State private var casing: RouteCasing?

    private var option: PlannedRoute.Option { plan.options[optionID] }

    private var sites: [RouteSite] {
        liveOnly ? option.sites.compactMap { site in site.filter { $0.camera.hlsURL != nil } } : option.sites
    }

    private func view(of site: RouteSite) -> RouteCamera {
        site.views.first { $0.id == chosenViews[site.id] } ?? site.primary
    }

    /// The view playing in the expanded row.
    private var selectedView: RouteCamera? {
        sites.first { $0.id == selectedID }.map(view(of:))
    }

    /// Held sideways with a camera open: the camera covers the whole screen.
    private var isFullScreen: Bool { verticalSizeClass == .compact && selectedView != nil }

    /// Stable 1-based numbers in route order, shared by map pins and rows.
    private var numbers: [String: Int] {
        Dictionary(uniqueKeysWithValues: option.sites.enumerated().map { ($1.id, $0 + 1) })
    }

    var body: some View {
        VStack(spacing: 0) {
            map.frame(height: 240)
            if plan.options.count > 1 { routePicker }
            summary
            Divider()
            cameraList
        }
        .accessibilityHidden(isFullScreen)
        .overlay { if isFullScreen { fullScreenCamera } }
        .overlay(alignment: .topTrailing) { BugReportButton(isShown: isFullScreen).padding(.top, 12) }
        .toolbar(isFullScreen ? .hidden : .automatic, for: .navigationBar)
        .landscapeAllowed(selectedView != nil)
        .navigationTitle(plan.to)
        .reportsBugs()
        .navigationBarTitleDisplayMode(.inline)
        // Horizontal swipes on the expanded camera step through cameras; don't let them pop the screen.
        .swipeBackDisabled()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Toggle(isOn: $liveOnly) { Label("Live only", systemImage: "video.fill") }
                    .toggleStyle(.button)
            }
        }
        .onChange(of: selectedID) { _, id in
            guard id != nil, let selected = selectedView else { return }
            withAnimation {
                position = .camera(MapCamera(centerCoordinate: selected.camera.clLocation, distance: 12_000))
            }
        }
        .onChange(of: selectedView?.id, updatePlayback)
        .onChange(of: access.hasVideo, updatePlayback)
        .onDisappear { playback.stop() }
        .task { await traffic.removeExpired() }
        // The open camera's row may be off screen while it's full screen.
        .task(id: TrafficTask(option: optionID, site: selectedID)) {
            guard let site = option.sites.first(where: { $0.id == selectedID }) else { return }
            await traffic.keepUpdated(site, on: option)
        }
        // For the blue dot; a no-op once the user has answered the prompt.
        .task { try? await CurrentLocation.shared.ensureAuthorized() }
    }

    @ViewBuilder private var fullScreenCamera: some View {
        if let site = sites.first(where: { $0.id == selectedID }) {
            let view = view(of: site)
            FullScreenCamera(camera: view.camera, onStep: { step(by: $0) }) {
                RouteCameraDetails(site: site, view: view, number: numbers[site.id] ?? 0,
                                   traffic: traffic.reading(for: site, on: option))
            } viewPicker: {
                if site.views.count > 1 {
                    RouteViewPicker(site: site, view: view) { chosenViews[site.id] = $0 }
                }
            }
        }
    }

    private var routeLines: [RouteLine] {
        plan.options
            .map { RouteLine(option: $0, selected: $0.id == optionID) }
            .sorted { !$0.selected && $1.selected }
    }

    private var map: some View {
        let numbers = numbers
        return MapReader { proxy in
            Map(position: $position) {
                // The chosen route draws last, on top. Keying on selection too makes MapKit replace
                // lines whose style changed; it doesn't reliably restyle an existing overlay.
                // MapKit has no per-segment congestion for a route, so the lines are translucent
                // bands that let the map's own traffic coloring show through on the road beneath.
                ForEach(routeLines) { line in
                    MapPolyline(line.option.route.polyline)
                        .stroke(line.selected ? .blue.opacity(0.35) : .gray.opacity(0.2),
                                style: StrokeStyle(lineWidth: line.selected ? 2 * RouteCasing.offset : 7,
                                                   lineCap: .round, lineJoin: .round))
                        .mapOverlayLevel(level: .aboveRoads)
                }
                // Solid edges make the chosen route stand out from the map and its traffic. A wider
                // line under the band would show through it and hide the traffic.
                if let casing, casing.option == optionID {
                    ForEach([casing]) { casing in
                        MapPolyline(points: casing.points)
                            .stroke(.blue, style: StrokeStyle(lineWidth: RouteCasing.lineWidth,
                                                              lineCap: .round, lineJoin: .round))
                            .mapOverlayLevel(level: .aboveRoads)
                    }
                }
                ForEach(sites) { site in
                    Annotation("", coordinate: view(of: site).camera.clLocation, anchor: .center) {
                        RouteCameraPin(site: site, option: option, number: numbers[site.id] ?? 0,
                                       selected: site.id == selectedID, traffic: traffic)
                            .onTapGesture { select(site.id) }
                    }
                    .annotationTitles(.hidden)
                }
                UserAnnotation()
            }
            .mapStyle(.standard(pointsOfInterest: .excludingAll, showsTraffic: true))
            .mapControls {
                MapUserLocationButton()
                MapCompass()
            }
            .onTapGesture { point in
                if let tapped = alternative(near: point, proxy: proxy) { choose(tapped) }
            }
            .onMapCameraChange(frequency: .continuous) { hideOutgrownCasing(proxy) }
            .onMapCameraChange(frequency: .onEnd) { updateCasing(proxy) }
            .onChange(of: optionID) { updateCasing(proxy) }
        }
        .overlay(alignment: .bottomTrailing) {
            Button { withAnimation { position = .automatic } } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").padding(8)
            }
            .buttonStyle(.bordered).background(.thinMaterial, in: .rect(cornerRadius: 8)).padding(8)
        }
    }

    private var routePicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(plan.options) { option in
                    RouteChip(option: option, selected: option.id == optionID) { choose(option.id) }
                }
            }
            .padding(.horizontal).padding(.top, 8)
        }
    }

    private var summary: some View {
        let live = option.sites.filter { site in site.views.contains { $0.camera.hlsURL != nil } }.count
        return HStack {
            Text("\(option.sites.count) \(option.sites.count == 1 ? "camera" : "cameras") · \(live) live")
                .font(.subheadline.bold())
            Spacer()
            Text("\(Format.distance(option.route.distance)) · \(Format.duration(option.route.expectedTravelTime))")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.horizontal).padding(.vertical, 8)
    }

    private var cameraList: some View {
        let numbers = numbers
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if sites.isEmpty {
                        ContentUnavailableView(
                            "No cameras on this route",
                            systemImage: "video.slash",
                            description: Text(catalog.catalog.map { "Coverage: \($0.coverageDescription)." } ?? "")
                        )
                        .padding(.top, 40)
                    }
                    ForEach(sites) { site in
                        CameraRow(site: site,
                                  view: view(of: site),
                                  number: numbers[site.id] ?? 0,
                                  traffic: traffic.reading(for: site, on: option),
                                  // Collapsed behind the full-screen camera, which has the player.
                                  isSelected: site.id == selectedID && !isFullScreen,
                                  onTap: { select(site.id == selectedID ? nil : site.id) },
                                  onChooseView: { chosenViews[site.id] = $0 },
                                  onStep: { step(by: $0) })
                        .id(site.id)
                        .task(id: TrafficTask(option: optionID, site: site.id)) {
                            await traffic.keepUpdated(site, on: option)
                        }
                        Divider().padding(.leading)
                    }
                    attribution
                }
            }
            .onChange(of: selectedID) { _, id in
                guard let id else { return }
                withAnimation { proxy.scrollTo(id, anchor: .top) }
            }
            // Back upright, possibly several swipes later: show the row for the open camera.
            .onChange(of: isFullScreen) {
                guard !isFullScreen, let selectedID else { return }
                proxy.scrollTo(selectedID, anchor: .top)
            }
        }
    }

    private var attribution: some View {
        let sourceIDs = Set(option.sites.flatMap(\.views).map(\.camera.source))
        let lines = catalog.catalog?.sources.filter { sourceIDs.contains($0.id) }.map(\.attribution) ?? []
        return VStack(spacing: 2) {
            ForEach(lines, id: \.self) { Text($0) }
            Text("Speeds are estimates from Apple Maps, averaged over about a mile around each camera.")
            Text(SearchView.drivingNotice).padding(.top, 6)
        }
        .multilineTextAlignment(.center)
        .font(.caption2).foregroundStyle(.secondary)
        .padding()
    }

    /// Plays the expanded row when live video is unlocked; otherwise it shows the snapshot and
    /// a play button.
    private func updatePlayback() {
        if let selected = selectedView, access.hasVideo { playback.play(selected.camera) } else { playback.stop() }
    }

    private func select(_ id: String?) {
        selectedID = id
    }

    /// Moves the selection to the neighboring site in the visible list, stopping at either end.
    private func step(by offset: Int) {
        guard let index = sites.firstIndex(where: { $0.id == selectedID }),
              sites.indices.contains(index + offset) else { return }
        select(sites[index + offset].id)
    }

    private func choose(_ id: Int) {
        guard id != optionID else { return }
        optionID = id
        selectedID = nil
        withAnimation { position = .automatic }
    }

    /// Takes the chosen route's edges off the map while it zooms well away from the zoom they were
    /// drawn for. MapKit takes a moment to draw a line, so redrawing them all the way through a quick
    /// zoom would leave them trailing far from the route; they come back once the map settles.
    private func hideOutgrownCasing(_ proxy: MapProxy) {
        guard let casing, let scale = mapScale(proxy), abs(log2(scale / casing.scale)) > 0.6 else { return }
        self.casing = nil
    }

    /// Draws the chosen route's edges for the current zoom, unless they're already close to it.
    private func updateCasing(_ proxy: MapProxy) {
        guard let scale = mapScale(proxy) else { return }
        if let casing, casing.option == optionID, abs(log2(scale / casing.scale)) < 0.1 { return }
        casing = RouteCasing(option: option, scale: scale)
    }

    /// Map points per screen point, measured across the middle of the map.
    private func mapScale(_ proxy: MapProxy) -> Double? {
        guard let a = proxy.convert(CGPoint(x: 100, y: 120), from: .local).map(MKMapPoint.init),
              let b = proxy.convert(CGPoint(x: 200, y: 120), from: .local).map(MKMapPoint.init) else { return nil }
        let scale = hypot(b.x - a.x, b.y - a.y) / 100
        return scale > 0 ? scale : nil
    }

    /// The unselected route whose line passes within a finger's width of a map tap, if any.
    private func alternative(near point: CGPoint, proxy: MapProxy) -> Int? {
        let tolerance: CGFloat = 22
        var best: (id: Int, distance: CGFloat)?
        for alternative in plan.options where alternative.id != optionID {
            let screen = alternative.route.polyline.clCoordinates.compactMap { proxy.convert($0, to: .local) }
            for (a, b) in zip(screen, screen.dropFirst()) {
                let distance = point.distance(toSegment: a, b)
                if distance <= tolerance, distance < best?.distance ?? .infinity {
                    best = (alternative.id, distance)
                }
            }
        }
        return best?.id
    }
}

/// Restarts a site's speed updates when the route choice or the site changes.
private struct TrafficTask: Equatable {
    let option: Int
    let site: String?
}

private struct RouteLine: Identifiable {
    let option: PlannedRoute.Option
    let selected: Bool
    var id: String { "\(option.id)-\(selected)" }
}

/// The solid edges of the chosen route's band. MapKit can't offset a line by screen points, so they
/// are worked out in map points for one zoom.
private struct RouteCasing: Identifiable {
    /// Screen points from the route to the middle of each edge.
    static let offset: CGFloat = 5
    static let lineWidth: CGFloat = 3

    /// New for each drawing, so MapKit replaces the line.
    let id = UUID()
    let option: Int
    /// Map points per screen point.
    let scale: Double
    let points: [MKMapPoint]

    init(option: PlannedRoute.Option, scale: Double) {
        self.option = option.id
        self.scale = scale
        let polyline = option.route.polyline
        let line = UnsafeBufferPointer(start: polyline.points(), count: polyline.pointCount).map { SIMD2($0.x, $0.y) }
        let outline = RouteOutline.around(line, offset: Self.offset * scale)
        points = (outline + outline.prefix(1)).map { MKMapPoint(x: $0.x, y: $0.y) }
    }
}

/// One route choice: travel time, distance, and how many cameras it passes.
private struct RouteChip: View {
    let option: PlannedRoute.Option
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Format.duration(option.route.expectedTravelTime)).font(.subheadline.bold())
                Text(option.route.name.isEmpty ? Format.distance(option.route.distance)
                                               : "via \(option.route.name)")
                    .font(.caption).lineLimit(1)
                Label("\(option.sites.count)", systemImage: "video.fill")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .frame(minWidth: 96, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(selected ? Color.accentColor.opacity(0.15) : Color(.secondarySystemBackground),
                        in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .stroke(selected ? Color.accentColor : .clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private extension CGPoint {
    func distance(toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        let t = lengthSquared == 0 ? 0 : max(0, min(1, ((x - a.x) * dx + (y - a.y) * dy) / lengthSquared))
        return hypot(x - (a.x + t * dx), y - (a.y + t * dy))
    }
}

/// A site's pin with its traffic. It reads the speed itself because MapKit doesn't redraw an
/// annotation when only an observed value used by the surrounding map changes.
private struct RouteCameraPin: View {
    let site: RouteSite
    let option: PlannedRoute.Option
    let number: Int
    let selected: Bool
    let traffic: RouteTraffic

    var body: some View {
        CameraPin(number: number,
                  live: site.views.contains { $0.camera.hlsURL != nil },
                  selected: selected,
                  congestion: traffic.reading(for: site, on: option)?.congestion)
    }
}

struct CameraPin: View {
    /// Route order, shown on the selected pin; without one it shows a camera icon.
    var number: Int?
    let live: Bool
    let selected: Bool
    /// Traffic at the camera, shown as a ring outside the white one.
    var congestion: TrafficReading.Congestion?

    var body: some View {
        // Unselected cameras are dots so a long route stays legible; the selected one shows its number.
        Group {
            if !selected {
                Text("")
            } else if let number {
                Text("\(number)")
            } else {
                Image(systemName: "video.fill").font(.system(size: 11, weight: .bold))
            }
        }
        .font(.system(size: 13, weight: .bold))
        .foregroundStyle(.white)
        .frame(width: selected ? 28 : 11, height: selected ? 28 : 11)
        .background(Circle().fill(live ? Color.red : Color.gray))
        .overlay(Circle().stroke(.white, lineWidth: selected ? 3 : 1.5))
        .background {
            if let congestion {
                Circle().fill(congestion.color).padding(selected ? -5 : -4)
            }
        }
        .shadow(radius: selected ? 4 : 1)
        .padding(selected ? 0 : 8) // keeps small dots tappable
        .contentShape(.circle)
    }
}

extension Camera {
    var clLocation: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }
}
