import Observation

/// Cameras whose latest snapshot was a DOT "camera unavailable" image rather than a frame, and
/// those whose snapshot couldn't be loaded, leaving nothing to show. Shared so a camera's badge, its collapsed thumbnail and its expanded view agree.
@MainActor @Observable
final class FeedHealth {
    private var offline: Set<String> = []

    private var imageless: Set<String> = []

    /// True after a load failed with no earlier image on screen.
    func hasNoImage(_ cameraID: String) -> Bool {
        imageless.contains(cameraID)
    }

    func recordNoImage(_ cameraID: String) {
        imageless.insert(cameraID)
    }

    func isOffline(_ cameraID: String) -> Bool {
        offline.contains(cameraID)
    }

    func record(_ cameraID: String, offline isOffline: Bool) {
        imageless.remove(cameraID)
        if isOffline {
            offline.insert(cameraID)
        } else {
            offline.remove(cameraID)
        }
    }
}
