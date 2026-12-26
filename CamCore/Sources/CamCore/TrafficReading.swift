import Foundation

/// The part of a route around a camera, whose travel time gives the traffic speed there.
public struct RouteStretch: Sendable, Hashable {
    public var start: Coordinate
    public var end: Coordinate
    /// Meters along the route from start to end.
    public var length: Double
}

extension RouteGeometry {
    /// The `length` meters of route centered on `distance`, shifted to stay on the route near
    /// its ends. Nil on a route too short to measure.
    public func stretch(around distance: Double, length: Double = 2_000) -> RouteStretch? {
        guard coordinates.count >= 2 else { return nil }
        var cumulative = [0.0]
        for (a, b) in zip(coordinates, coordinates.dropFirst()) {
            cumulative.append(cumulative[cumulative.count - 1] + Geo.distance(a, b))
        }
        let total = cumulative[cumulative.count - 1]
        let length = min(length, total)
        guard length >= 500 else { return nil }
        let start = max(0, min(distance - length / 2, total - length))
        return RouteStretch(start: point(at: start, cumulative: cumulative),
                            end: point(at: start + length, cumulative: cumulative),
                            length: length)
    }

    private func point(at distance: Double, cumulative: [Double]) -> Coordinate {
        let next = max(1, cumulative.firstIndex { $0 >= distance } ?? cumulative.count - 1)
        let a = coordinates[next - 1], b = coordinates[next]
        let segment = cumulative[next] - cumulative[next - 1]
        let t = segment > 0 ? min(1, (distance - cumulative[next - 1]) / segment) : 0
        return Coordinate(lat: a.lat + (b.lat - a.lat) * t, lon: a.lon + (b.lon - a.lon) * t)
    }
}

/// The average speed over a stretch of route, and how that compares with the empty road.
public struct TrafficReading: Sendable, Equatable {
    public enum Congestion: Sendable {
        case clear, slow, heavy
    }

    /// A distance and drive time reported for a stretch.
    public struct Estimate: Sendable {
        public var distance: Double
        public var travelTime: TimeInterval

        public init(distance: Double, travelTime: TimeInterval) {
            self.distance = distance
            self.travelTime = travelTime
        }

        /// Whether this drives the stretch itself. An endpoint that snaps to the opposite
        /// carriageway or a ramp turns into a detour, which shows up as a different distance.
        func follows(_ stretch: RouteStretch) -> Bool {
            travelTime > 0 && abs(distance - stretch.length) <= stretch.length * 0.05
        }
    }

    /// Meters per second.
    public var speed: Double
    /// Nil when there's no empty-road time to compare with.
    public var congestion: Congestion?

    public var milesPerHour: Int { Int((speed * 3_600 / 1_609.344).rounded()) }

    /// Nil when `now` isn't a drive along the stretch.
    ///
    /// Congestion is relative to `overnight`, the same drive with empty roads, so a street
    /// that is always 25 mph isn't called slow.
    public init?(stretch: RouteStretch, now: Estimate, overnight: Estimate?) {
        guard now.follows(stretch) else { return nil }
        speed = now.distance / now.travelTime
        guard let overnight, overnight.follows(stretch) else { return }
        congestion = switch speed / (overnight.distance / overnight.travelTime) {
        case 0.75...: .clear
        case 0.45...: .slow
        default: .heavy
        }
    }
}
