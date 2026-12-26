import Testing
@testable import CamCore

struct TrafficReadingTests {
    static let route = RouteMatcherTests.eastbound // 20 km due east

    static func east(_ c: Coordinate) -> Double {
        (c.lon + 121.5) * RouteMatcherTests.metersPerLon
    }

    @Test(arguments: [(10_000.0, 9_000.0), (300, 0), (19_900, 18_000), (2_000, 1_000)])
    func centersStretchAndKeepsItOnTheRoute(camera: Double, start: Double) throws {
        let stretch = try #require(Self.route.stretch(around: camera))
        #expect(abs(Self.east(stretch.start) - start) < 5)
        #expect(abs(Self.east(stretch.end) - start - 2_000) < 5)
        #expect(abs(stretch.length - 2_000) < 1)
    }

    @Test func shortRoutes() throws {
        func route(_ meters: Double) -> RouteGeometry {
            RouteGeometry(coordinates: [RouteMatcherTests.at(east: 0), RouteMatcherTests.at(east: meters)], expectedTravelTime: 60)
        }
        #expect(abs(try #require(route(1_000).stretch(around: 500)).length - 1_000) < 1)
        #expect(route(300).stretch(around: 100) == nil)
        #expect(RouteGeometry(coordinates: [], expectedTravelTime: 0).stretch(around: 0) == nil)
    }

    static func reading(now: Double, overnight: Double?, distance: Double = 2_000) -> TrafficReading? {
        let stretch = RouteStretch(start: RouteMatcherTests.at(east: 0), end: RouteMatcherTests.at(east: 2_000), length: 2_000)
        return TrafficReading(stretch: stretch, now: .init(distance: distance, travelTime: now),
                              overnight: overnight.map { .init(distance: distance, travelTime: $0) })
    }

    @Test func congestionIsRelativeToTheEmptyRoad() {
        #expect(Self.reading(now: 71, overnight: 65)?.congestion == .clear)
        #expect(Self.reading(now: 162, overnight: 105)?.congestion == .slow)
        #expect(Self.reading(now: 300, overnight: 65)?.congestion == .heavy)
        // A slow street that's always slow.
        #expect(Self.reading(now: 306, overnight: 300)?.congestion == .clear)
        #expect(Self.reading(now: 71, overnight: 65)?.milesPerHour == 63)
    }

    @Test func rejectsDetours() {
        #expect(Self.reading(now: 258, overnight: 200, distance: 2_625) == nil)
        #expect(Self.reading(now: 0, overnight: 60) == nil)
    }

    @Test func speedWithoutComparison() {
        let reading = Self.reading(now: 71, overnight: nil)
        #expect(reading?.milesPerHour == 63)
        #expect(reading?.congestion == nil)
    }
}
