#if DEBUG
import CamCore
import Foundation
import os

private let log = Logger(subsystem: "com.camerae.app", category: "launch")

/// Development shortcut: `-openCamera ca-d3-83` opens that camera's card on the map at launch. With `-from … -to …`
/// it expands the camera's row on the route instead, and also takes a site's number there (`-openCamera 5`).
/// A camera that isn't there logs one line and opens nothing.
@MainActor
enum LaunchCamera {
    private static let argument = UserDefaults.standard.string(forKey: "openCamera")
    private static let hasTrip = UserDefaults.standard.string(forKey: "to") != nil
    /// Set once a camera has opened or a route has been searched, so later ones leave the screen as it is.
    private static var isDone = false
    private static var hasLoggedMissing = false

    /// Whether this launch opens a camera on the map, which then stays there instead of moving to the user.
    static var opensOnMap: Bool { argument != nil && !hasTrip }

    /// The camera to open on the map, once. A camera missing from the copy on the device may still come with the
    /// published catalog, so ask again when the catalog changes.
    static func take(from catalog: CameraCatalog?) -> Camera? {
        guard let argument, let catalog, opensOnMap, !isDone else { return nil }
        guard let camera = catalog.cameras.first(where: { $0.id == argument }) else {
            if !hasLoggedMissing { log.error("-openCamera: no camera \(argument, privacy: .public) in the catalog") }
            hasLoggedMissing = true
            return nil
        }
        isDone = true
        return camera
    }

    /// The site to expand on the route and the view to show in it, once. A number shows the site's best view.
    static func take(from sites: [RouteSite]) -> (site: RouteSite, view: RouteCamera)? {
        guard let argument, hasTrip, !isDone else { return nil }
        isDone = true
        if let number = Int(argument), sites.indices.contains(number - 1) {
            return (sites[number - 1], sites[number - 1].primary)
        }
        for site in sites {
            if let view = site.views.first(where: { $0.id == argument }) { return (site, view) }
        }
        log.error("-openCamera: no camera \(argument, privacy: .public) on the route")
        return nil
    }
}
#endif
