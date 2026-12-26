import SwiftUI

// In-app bug reports (BugFiler), filed as issues in danfoygel/camerae-bugs.
// Debug builds only: Release builds, which go to the App Store, have no bug button and no token, and
// tools/bug-reports-build.sh removes BugFiler's resource bundles (its privacy manifests) from them.

#if DEBUG
import BugFilerUI
import CoreLocation

extension BugFiler {
    /// The token comes from the `BugReportToken` Info.plist key, which tools/bug-reports-build.sh fills in from the
    /// Mac's keychain; until it's there, reports wait on the device.
    @MainActor
    static func app() -> BugFiler {
        BugFiler(configuration: Configuration(
            repository: Repository("danfoygel/camerae-bugs")!,
            mode: .dedicated,
            appName: "Camerae",
            markerName: "camerae-fixed",
            // bugflow's labels.
            statusLabels: [.init("pr-open", "Fix in review"), .init("fixing", "Being fixed")])) {
            let token = Bundle.main.object(forInfoDictionaryKey: "BugReportToken") as? String
            return token?.isEmpty == false ? token : nil
        }
    }

    /// Launch with `-hideBugButton YES` for App Store screenshots, which need a Debug build.
    static let isButtonHidden = UserDefaults.standard.bool(forKey: "hideBugButton")
}

/// At the app's root: gives the screens below the filer, and files waiting reports at launch.
struct BugReportsRoot: ViewModifier {
    let catalog: CatalogStore
    let access: VideoAccess

    @State private var filer = BugFiler.app()

    func body(content: Content) -> some View {
        content
            .bugFiler(filer)
            .task {
                filer.details = { [catalog, access] _ in Self.details(catalog: catalog, access: access) }
                await filer.sync()
            }
    }

    /// The state that would help explain a bug. Never a place: not the location, Home or a route.
    private static func details(catalog: CatalogStore, access: VideoAccess) -> [Report.Detail] {
        let cameras = switch catalog.state {
        case .loading: "Loading"
        case .failed(let message): message
        case .ready(let catalog, _): "\(catalog.cameras.count) cameras, built \(catalog.generatedAt)"
        }
        let video = if access.isUnlocked { "Unlocked" } else if access.isSubscribed { "Subscribed" } else {
            switch access.trialPhase {
            case .notStarted: "Trial not started"
            case .active: "In trial"
            case .ended: "Trial ended"
            }
        }
        let location = switch CLLocationManager().authorizationStatus {
        case .notDetermined: "Not asked"
        case .restricted: "Restricted"
        case .denied: "Denied"
        case .authorizedAlways, .authorizedWhenInUse: "Allowed"
        @unknown default: "Unknown"
        }
        return [.init("Catalog", cameras), .init("Live video", video), .init("Location access", location)]
    }
}
#endif

extension View {
    /// The bug button, next to a screen's `navigationTitle`, in Debug builds; nothing in Release.
    @ViewBuilder
    func reportsBugs(file: String = #fileID, line: Int = #line) -> some View {
        #if DEBUG
        if BugFiler.isButtonHidden { self } else { bugButton(file: file, line: line) }
        #else
        self
        #endif
    }
}

/// The bug button for a screen with no navigation bar, in Debug builds; nothing in Release.
struct BugReportButton: View {
    /// Hide it with this rather than removing it: the open report belongs to the button, so a draft would go too.
    let isShown: Bool
    private let file: String
    private let line: Int

    #if DEBUG
    private struct Capture: Identifiable {
        let id = UUID()
        let image: CGImage?
    }

    @State private var capture: Capture?
    #endif

    /// `file` and `line` are defaulted here, not on the properties, so a report names the screen the button is on.
    init(isShown: Bool = true, file: String = #fileID, line: Int = #line) {
        self.isShown = isShown
        self.file = file
        self.line = line
    }

    var body: some View {
        #if DEBUG
        if !BugFiler.isButtonHidden {
            Button { capture = Capture(image: Self.captureScreen()) } label: {
                Image(systemName: "ladybug")
                    .font(.subheadline)
                    .frame(width: 36, height: 36)
                    .background(.regularMaterial, in: .circle)
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Report a problem")
            .opacity(isShown ? 1 : 0)
            .allowsHitTesting(isShown)
            .accessibilityHidden(!isShown)
            .sheet(item: $capture) { capture in
                NavigationStack {
                    ReportForm(screen: "\(file.split(separator: "/").last ?? ""):\(line)",
                               capture: capture.image, inSheet: true)
                }
            }
        }
        #endif
    }

    #if DEBUG
    /// The key window as it looks now, sheets included.
    private static func captureScreen() -> CGImage? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
        guard let window else { return nil }
        return UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }.cgImage
    }
    #endif
}
