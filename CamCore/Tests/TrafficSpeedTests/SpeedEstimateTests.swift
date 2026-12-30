import Foundation
import Testing
@testable import TrafficSpeed

private let mph = 1 / 2.23694

/// A made-up freeway seen by a known camera: what the detector would find, frame by frame.
private struct Road {
    let pose = CameraPose([log(1.4), 0.25, 0.01, log(11)], width: 1280, height: 720)
    var cars: [(x: Double, start: Double, speed: Double, stopped: Double)] = []

    /// Cars at the given speeds, one every `gap` seconds each way.
    init(away: Double, toward: Double, seconds: Double, gap: Double = 1.6) {
        for (n, t) in Swift.stride(from: 0, to: seconds, by: gap).enumerated() {
            let vary = 1 + 0.06 * sin(Double(n) * 2.3)
            cars.append((4 + 3.7 * Double(n % 3), t, away * vary, .nan))
            cars.append((-6 - 3.7 * Double(n % 3), t + 0.7, -toward * vary, .nan))
        }
    }

    func detections(at t: Double) -> [Detection] {
        cars.enumerated().compactMap { n, car in
            guard t >= car.start else { return nil }
            let distance = (car.speed > 0 ? 25 : 130) + car.speed * (t - car.start)
            guard (25...130).contains(distance) else { return nil }
            let at = SIMD2(car.x, distance)
            // Cars differ in size, and boxes jitter.
            let shape = CarShape(height: 1.70 * (1 + 0.06 * sin(Double(n) * 1.7)))
            var box = pose.box(at: at, heading: SIMD2(0, car.speed > 0 ? 1 : -1), car: shape)
            box.x1 += 0.4 * sin(t * 90 + Double(n)); box.y2 += 0.4 * sin(t * 70 + Double(n))
            guard box.x1 > 0, box.y1 > 0, box.x2 < 1280, box.y2 < 720 else { return nil }
            return Detection(box: box, score: 0.8, isCar: true)
        }
    }

    func watched(for seconds: Double) -> VehicleTracker {
        var tracker = VehicleTracker(width: 1280, height: 720)
        for frame in 0..<Int(seconds * 15) { _ = tracker.add(detections(at: Double(frame) / 15), at: Double(frame) / 15) }
        return tracker
    }
}

struct SpeedEstimateTests {
    @Test func measuresEachDirection() throws {
        let estimate = try #require(SpeedEstimate(Road(away: 65 * mph, toward: 45 * mph, seconds: 40).watched(for: 40)))
        #expect(estimate.directions.map(\.heading) == [.away, .toward])
        #expect(abs(estimate.directions[0].speed / mph - 65) < 6)
        #expect(abs(estimate.directions[1].speed / mph - 45) < 5)
        #expect(estimate.directions.allSatisfy { $0.range.contains($0.speed) && $0.confidence != .low })
    }

    @Test func moreCarsNarrowTheRange() throws {
        let road = Road(away: 65 * mph, toward: 60 * mph, seconds: 60)
        let early = try #require(SpeedEstimate(road.watched(for: 14))), late = try #require(SpeedEstimate(road.watched(for: 60)))
        func width(_ estimate: SpeedEstimate) -> Double { estimate.directions[0].range.upperBound / estimate.directions[0].speed }
        #expect(late.directions[0].cars > early.directions[0].cars)
        #expect(width(late) < width(early))
        #expect(late.directions[0].score > early.directions[0].score)
    }

    @Test func needsEnoughCars() {
        #expect(SpeedEstimate(Road(away: 60 * mph, toward: 60 * mph, seconds: 40).watched(for: 4)) == nil)
    }

    /// Slow traffic must read as slow: nothing may pull it toward normal speeds.
    @Test func slowTrafficReadsSlow() throws {
        let estimate = try #require(SpeedEstimate(Road(away: 20 * mph, toward: 65 * mph, seconds: 60).watched(for: 60)))
        #expect(abs(estimate.directions[0].speed / mph - 20) < 3)
        #expect(abs(estimate.directions[1].speed / mph - 65) < 7)
    }

    @Test func impossibleSpeedsAreDoubted() throws {
        let estimate = try #require(SpeedEstimate(Road(away: 130 * mph, toward: 130 * mph, seconds: 40).watched(for: 40)))
        #expect(estimate.directions.allSatisfy { $0.confidence != .high })
    }

    @Test func givesEachCarItsOwnSpeed() throws {
        let road = Road(away: 70 * mph, toward: 40 * mph, seconds: 40), tracker = road.watched(for: 30)
        let speeds = try #require(SpeedEstimate(tracker)).speeds(in: tracker)
        #expect(speeds.count >= 3)
        #expect(speeds.values.allSatisfy { v in [70.0, 40].contains { abs(v / mph / $0 - 1) < 0.2 } })
    }

    /// Two views of one video can hand over the same frames, or slightly older ones.
    @Test func repeatedFramesDoNotLoseTheCars() async {
        let road = Road(away: 60 * mph, toward: 60 * mph, seconds: 20)
        let once = SpeedMeter(width: 1280, height: 720), twice = SpeedMeter(width: 1280, height: 720)
        var cars = (once: 0, twice: 0)
        for frame in 0..<150 {
            let t = Double(frame) / 15, found = road.detections(at: t)
            cars.once = await once.add(found, at: t).cars
            _ = await twice.add(found, at: t)
            _ = await twice.add(found, at: t)
            cars.twice = await twice.add(road.detections(at: t - 1 / 15), at: t - 1 / 15).cars
        }
        #expect(cars.once > 5 && cars.twice == cars.once)
    }

    @Test func meterReportsAsItGoesAndStartsOver() async throws {
        let road = Road(away: 60 * mph, toward: 60 * mph, seconds: 30)
        let meter = SpeedMeter(width: 1280, height: 720)
        var reading = await meter.add([], at: 0)
        #expect(reading.estimate == nil)
        for frame in 1..<450 {
            reading = await meter.add(road.detections(at: Double(frame) / 15), at: Double(frame) / 15)
            if frame % 45 == 0 { try await Task.sleep(for: .milliseconds(150)) } // time to solve in
        }
        for _ in 0..<100 where reading.estimate == nil {
            try await Task.sleep(for: .milliseconds(100))
            reading = await meter.add([], at: 30)
        }
        #expect(reading.estimate != nil)
        await meter.reset()
        reading = await meter.add([], at: 31)
        #expect(reading.estimate == nil && reading.cars == 0)
    }
}

struct VehicleCountTests {
    /// One every 1.6 seconds each way is 37.5 a minute, wherever the count starts.
    @Test func countsEachDirection() throws {
        let estimate = try #require(SpeedEstimate(Road(away: 65 * mph, toward: 45 * mph, seconds: 60).watched(for: 60)))
        let rates = try estimate.directions.map { try #require($0.vehiclesPerMinute) }
        #expect(rates.count == 2)
        #expect(rates.allSatisfy { abs($0 - 37.5) < 5 })
    }

    @Test func tellsABusyWayFromAQuietOne() throws {
        var road = Road(away: 65 * mph, toward: 60 * mph, seconds: 60)
        // Two of three gone from one side.
        road.cars = road.cars.enumerated().filter { $1.speed > 0 || $0 % 3 == 0 }.map(\.element)
        let estimate = try #require(SpeedEstimate(road.watched(for: 60)))
        #expect(estimate.directions.map(\.heading) == [.away, .toward])
        #expect(abs(try #require(estimate.directions[0].vehiclesPerMinute) - 37.5) < 5)
        #expect(abs(try #require(estimate.directions[1].vehiclesPerMinute) - 12.5) < 3)
    }

    @Test func saysNothingAtFirst() throws {
        let estimate = try #require(SpeedEstimate(Road(away: 65 * mph, toward: 65 * mph, seconds: 40, gap: 0.8).watched(for: 8)))
        #expect(!estimate.directions.isEmpty && estimate.directions.allSatisfy { $0.vehiclesPerMinute == nil })
    }

    /// A vehicle that crosses the picture in 2 seconds, starting at each of the given times.
    private func tracker(_ starts: [Double], frames: some Sequence<Double>, isCar: Bool = true) -> VehicleTracker {
        var tracker = VehicleTracker(width: 1280, height: 720)
        for t in frames {
            let found = starts.filter { (0..<2).contains(t - $0) }.map { start in
                let x = 50 + 500 * (t - start)
                return Detection(box: PixelBox(x1: x, y1: 300, x2: x + 60, y2: 350), score: 0.8, isCar: isCar)
            }
            _ = tracker.add(found, at: t)
        }
        return tracker
    }

    private func frames(_ from: Double, _ to: Double) -> [Double] { Array(stride(from: from, to: to, by: 1.0 / 15)) }

    @Test func countsTrucks() {
        #expect(tracker([3, 6, 9], frames: frames(0, 12), isCar: false).arrivals().vehicles.count == 3)
    }

    @Test func leavesOutThoseThereAtTheStart() {
        #expect(tracker([-0.5, 3], frames: frames(0, 6)).arrivals().vehicles.count == 1)
    }

    /// While nobody watched, no time passed, and those in view on coming back aren't new.
    @Test func leavesOutTheTimeNotWatched() {
        let (vehicles, seconds) = tracker([3, 20, 59, 63], frames: frames(0, 10) + frames(60, 70)).arrivals()
        #expect(vehicles.count == 2)
        #expect(abs(seconds - 20) < 0.5)
    }

    @Test func forgetsOldOnes() {
        let (vehicles, seconds) = tracker([3, 90, 110, 390], frames: frames(0, 400)).arrivals()
        #expect(vehicles.count == 2)
        #expect(abs(seconds - 300) < 0.1)
    }

    @Test func aJumpBackStartsTheCountOver() {
        let (vehicles, seconds) = tracker([3, 6], frames: frames(50, 60) + frames(0, 5)).arrivals()
        #expect(vehicles.count == 1)
        #expect(abs(seconds - 5) < 0.1)
    }
}

struct VehicleTrackerTests {
    private func car(_ x: Double, score: Double = 0.8, isCar: Bool = true) -> Detection {
        Detection(box: PixelBox(x1: x, y1: 300, x2: x + 60, y2: 350), score: score, isCar: isCar)
    }

    @Test func followsEachVehicle() {
        var tracker = VehicleTracker(width: 1280, height: 720)
        let first = tracker.add([car(100), car(500)], at: 0)
        for frame in 1..<10 {
            let step = Double(frame) * 15 // toward each other
            let ids = tracker.add([car(500 - step), car(100 + step)], at: Double(frame) / 15)
            #expect(ids == first.reversed())
        }
    }

    @Test func unsureBoxesStartNothing() {
        var tracker = VehicleTracker(width: 1280, height: 720)
        let ids = tracker.add([car(100, score: 0.3)], at: 0)
        #expect(ids == [nil])
    }

    @Test func trucksAreNotRulers() {
        var tracker = VehicleTracker(width: 1280, height: 720)
        for frame in 0..<20 { _ = tracker.add([car(100 + Double(frame) * 20, isCar: false)], at: Double(frame) / 15) }
        #expect(tracker.measurable().moving.isEmpty)
    }

    @Test func aJumpBackStartsOver() {
        var tracker = VehicleTracker(width: 1280, height: 720)
        let before = tracker.add([car(100)], at: 5), after = tracker.add([car(100)], at: 2)
        #expect(before != after)
    }

    @Test func trimsSmallBoxes() {
        let box = Detection(x: 0.5, y: 0.5, width: 10 / 384, height: 10 / 384, videoWidth: 768, videoHeight: 384, score: 1, isCar: true).box
        #expect(abs(box.height - 9.4) < 1e-9 && box.width < 20 && box.width > 19)
        let large = Detection(x: 0.1, y: 0.1, width: 0.5, height: 0.5, videoWidth: 768, videoHeight: 384, score: 1, isCar: true).box
        #expect(abs(large.height - 192) < 0.2 && abs(large.width - 384) < 1e-9)
    }
}

struct ViewWatchTests {
    /// Blocks of gray, moved right by `shift`, with some noise.
    private func picture(shift: Int = 0, seed: Int = 1, brightness: Int = 0) -> [UInt8] {
        (0..<ViewWatch.side * ViewWatch.side).map { i in
            let x = (i % ViewWatch.side - shift + 960) / (10 + seed), y = i / ViewWatch.side / (8 + seed)
            return UInt8(40 + (x * 7 + y * 13 + x * y * 5) % 120 + brightness + i % 3)
        }
    }

    /// The macro can't call mutating functions itself.
    private func moved(_ watch: inout ViewWatch, _ picture: [UInt8]) -> Bool { watch.hasMoved(picture) }

    @Test func noticesATurn() {
        var watch = ViewWatch()
        #expect(moved(&watch, picture()) == false)
        #expect(moved(&watch, picture(shift: 4)) == false)
        #expect(moved(&watch, picture(shift: 4)) == true)
        #expect(moved(&watch, picture(shift: 4)) == false)
    }

    @Test func noticesAnotherView() {
        var watch = ViewWatch()
        _ = watch.hasMoved(picture())
        #expect(moved(&watch, picture(seed: 3)) == false)
        #expect(moved(&watch, picture(seed: 3)) == true)
    }

    @Test func ignoresLightAndSway() {
        var watch = ViewWatch()
        for step in 0..<6 { #expect(moved(&watch, picture(shift: step % 2, brightness: step * 10)) == false) }
    }
}
