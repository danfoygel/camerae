import Foundation
import Observation

/// Cameras whose latest snapshot was a DOT "camera unavailable" image rather than a frame, and
/// those whose snapshot couldn't be loaded, leaving nothing to show. Shared so a camera's badge, its collapsed thumbnail and its expanded view agree.
@MainActor @Observable
final class FeedHealth {
    private var offline: Set<String> = []

    /// The snapshot views with nothing to show, by camera. A camera can be on screen in two at once
    /// (the route row under the full-screen view), so each one's report ends with it.
    private var imageless: [String: Set<UUID>] = [:]

    /// True while a view's load has failed with no earlier image on screen.
    func hasNoImage(_ cameraID: String) -> Bool {
        imageless[cameraID]?.isEmpty == false
    }

    func recordNoImage(_ cameraID: String, in view: UUID) {
        imageless[cameraID, default: []].insert(view)
    }

    func viewDisappeared(_ view: UUID) {
        for cameraID in imageless.keys { imageless[cameraID]?.remove(view) }
    }

    func isOffline(_ cameraID: String) -> Bool {
        offline.contains(cameraID)
    }

    func record(_ cameraID: String, offline isOffline: Bool) {
        imageless[cameraID] = nil
        if isOffline {
            offline.insert(cameraID)
        } else {
            offline.remove(cameraID)
        }
    }
}
