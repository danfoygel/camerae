import CamCore
import Foundation
import MapKit

/// Traffic speeds at the camera sites on a planned route.
///
/// MapKit draws traffic but has no API for reading it, so a speed comes from the drive time over
/// the stretch of route around the camera, compared with the same drive in the middle of the
/// night. Speeds load only for sites on screen, and are kept only in memory.
@MainActor @Observable
final class RouteTraffic {
    private struct Key: Hashable { let option: Int; let site: String }

    /// Meters of route to measure. The longer one is for when the first starts or ends where
    /// MapKit picks another road, such as beside a ramp, and gets a detour.
    private static let stretchLengths = [2_000.0, 3_000]

    private static let maxAge: TimeInterval = 5 * 60
    /// Past this age a speed is hidden rather than shown as current: its camera is off screen, or
    /// refreshing it keeps failing.
    private static let expiry: TimeInterval = 10 * 60

    private var readings: [Key: TrafficReading] = [:]
    /// When each site's drive time was measured, including those that gave no speed.
    @ObservationIgnored private var updated: [Key: Date] = [:]
    /// Recent drive times, shared so planning the same trip again doesn't ask for them again.
    private static var current = EstimateCache(maxAge: maxAge)
    private static var overnight = EstimateCache(maxAge: 60 * 60)
    @ObservationIgnored private var loading: Set<Key> = []

    func reading(for site: RouteSite, on option: PlannedRoute.Option) -> TrafficReading? {
        let key = Key(option: option.id, site: site.id)
        guard let reading = readings[key], !isExpired(key) else { return nil }
        return reading
    }

    /// Removes old speeds until the task is cancelled. Time passing doesn't redraw a view, so
    /// this is what takes them off the pins and rows.
    func removeExpired() async {
        while (try? await Task.sleep(for: .seconds(30))) != nil {
            for key in readings.keys where isExpired(key) { readings[key] = nil }
        }
    }

    private func isExpired(_ key: Key) -> Bool {
        updated[key].map { Date.now.timeIntervalSince($0) >= Self.expiry } ?? true
    }

    /// Loads the site's speed and refreshes it until the task is cancelled, which SwiftUI does
    /// when the row scrolls away.
    func keepUpdated(_ site: RouteSite, on option: PlannedRoute.Option) async {
        // Rows scrolled straight past never cost a request.
        guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
        let stretches = Self.stretchLengths.compactMap {
            option.geometry.stretch(around: site.primary.distanceAlong, length: $0)
        }
        guard !stretches.isEmpty else { return }
        let key = Key(option: option.id, site: site.id)
        while !Task.isCancelled {
            let age = updated[key].map { Date.now.timeIntervalSince($0) } ?? .infinity
            var wait = Self.maxAge - age
            if wait <= 0 {
                // The expanded camera can be loading from its row as well.
                if !loading.contains(key) {
                    loading.insert(key)
                    await load(stretches, key: key)
                    loading.remove(key)
                }
                wait = updated[key].map { Self.maxAge - Date.now.timeIntervalSince($0) } ?? 0
            }
            // At least a minute between attempts when requests fail.
            guard (try? await Task.sleep(for: .seconds(wait > 0 ? wait : 60))) != nil else { return }
        }
    }

    private func load(_ stretches: [RouteStretch], key: Key) async {
        do {
            var reading: TrafficReading?
            var measured = Date.now
            for stretch in stretches {
                let now: TrafficReading.Estimate
                if let recent = Self.current[stretch] {
                    now = recent.estimate
                    measured = recent.date
                } else {
                    now = try await Self.estimate(stretch, departing: nil)
                    measured = .now
                    Self.current[stretch] = .init(estimate: now, date: measured)
                }
                guard TrafficReading(stretch: stretch, now: now, overnight: nil) != nil else { continue }
                // A failure here still leaves a speed to show.
                if Self.overnight[stretch] == nil {
                    Self.overnight[stretch] = (try? await Self.estimate(stretch, departing: Self.nextNight))
                        .map { .init(estimate: $0, date: .now) }
                }
                reading = TrafficReading(stretch: stretch, now: now, overnight: Self.overnight[stretch]?.estimate)
                break
            }
            readings[key] = reading
            updated[key] = measured
        } catch {
            // The last speed stays until it expires.
        }
    }

    private static func estimate(_ stretch: RouteStretch, departing date: Date?) async throws -> TrafficReading.Estimate {
        try await RequestBudget.wait()
        let request = MKDirections.Request()
        request.source = .at(stretch.start.clLocation, name: "")
        request.destination = .at(stretch.end.clLocation, name: "")
        request.transportType = .automobile
        request.departureDate = date
        let response = try await MKDirections(request: request).calculateETA()
        return .init(distance: response.distance, travelTime: response.expectedTravelTime)
    }

    /// 3 a.m., when roads are as empty as they get.
    private static var nextNight: Date? {
        Calendar.current.nextDate(after: .now, matching: DateComponents(hour: 3), matchingPolicy: .nextTime)
    }
}

/// Drive times by stretch, in memory only, dropped once they reach `maxAge`.
private struct EstimateCache {
    struct Entry {
        let estimate: TrafficReading.Estimate
        let date: Date
    }

    let maxAge: TimeInterval
    private var entries: [RouteStretch: Entry] = [:]

    init(maxAge: TimeInterval) { self.maxAge = maxAge }

    subscript(stretch: RouteStretch) -> Entry? {
        get { entries[stretch].flatMap { Date.now.timeIntervalSince($0.date) < maxAge ? $0 : nil } }
        set {
            entries = entries.filter { Date.now.timeIntervalSince($0.value.date) < maxAge }
            entries[stretch] = newValue
        }
    }
}

/// Keeps speed requests under MapKit's limit (about 50 a minute for the whole app), leaving
/// room for planning routes.
@MainActor
private enum RequestBudget {
    private static let perMinute = 30
    private static var recent: [Date] = []

    /// Returns when a request may be sent; throws if the task is cancelled first.
    static func wait() async throws {
        while true {
            try Task.checkCancellation()
            recent.removeAll { Date.now.timeIntervalSince($0) >= 60 }
            if recent.count < perMinute { break }
            try await Task.sleep(for: .seconds(1))
        }
        recent.append(.now)
    }
}

private extension Coordinate {
    var clLocation: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: lat, longitude: lon) }
}
