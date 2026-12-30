import Foundation

/// Traffic speed each way, worked out from the size and movement of the cars alone. Speeds are in
/// meters per second. How it works, and how far off it can be: prototypes/speed/README.md.
public struct SpeedEstimate: Sendable {
    public enum Heading: Sendable { case away, toward, right, left }
    /// A ranking, not a probability.
    public enum Confidence: Sendable { case low, medium, high }

    public struct Direction: Sendable {
        public var heading: Heading
        /// Cars measured, moving and stopped.
        public var cars: Int
        /// The middle car.
        public var speed: Double
        /// Where the true middle speed probably is. Narrows as cars pass.
        public var range: ClosedRange<Double>
        public var score: Double
        /// Cars, trucks and buses that came by, over the last few minutes. Rough: the detector misses some, and
        /// counts one again that was hidden for a moment. Nil at first.
        public var vehiclesPerMinute: Double?

        public var confidence: Confidence { score >= 0.5 ? .high : score < 0.2 ? .low : .medium }
    }

    /// The directions with enough cars to say something.
    public var directions: [Direction]
    let parameters: CameraPose.Parameters
    let misfit: Double
    private let width, height: Double

    /// Below this many cars there's nothing to fit, or no speed for a direction.
    public static let fewestCars = 8
    static let fewestOneWay = 5
    /// Below this, cars brake and stop, so don't expect steady speeds.
    private static let jam = 35 / 2.23694
    /// Watched for less than this many seconds, a vehicle more or less changes the count too much.
    static let shortestCount = 10.0

    /// Nil until enough cars have passed. Takes a moment, so not on the main thread. `previous`, from
    /// the same view, saves searching for the camera from scratch.
    public init?(_ tracker: VehicleTracker, previous: SpeedEstimate? = nil, resamples: Int = 12) {
        let (tracks, stopped) = tracker.measurable()
        guard tracks.count >= Self.fewestCars else { return nil }
        (width, height) = (tracker.width, tracker.height)
        let fit = CameraFit(width: width, height: height)
        let crossings = tracks.map(Crossing.init)
        var steady = [Double](repeating: 1, count: tracks.count)
        func sightings() -> [CameraFit.Sighting] { Array(zip(crossings, steady)).map { ($0.0, $0.1) } }

        var p = fit.solve(sightings())
        if let previous {
            // The last answer is one more place to start from, not one to be stuck with.
            let again = fit.solve(sightings(), from: previous.parameters)
            if fit.cost(again, sightings()) < fit.cost(p, sightings()) { p = again }
        }
        let size = (width, height)
        func measure(_ p: CameraPose.Parameters, _ car: CarShape = CarShape()) -> [Motion] {
            let pose = CameraPose(p, width: size.0, height: size.1)
            return tracks.map { Motion($0, pose: pose, car: car) }
        }
        var motions = measure(p)
        let (axis, crosses) = Self.axis(motions)
        let way = motions.map { cos($0.heading - axis) < 0 ? 1 : 0 }
        let flow = Self.flow(tracker, pose: CameraPose(p, width: width, height: height), axis: axis)
        let parked = stopped.map { Self.way(of: $0, among: tracks, way) }
        let newest = (tracks + stopped).compactMap(\.last?.time).max()!
        let current = tracks.map { newest - $0[$0.count - 1].time < VehicleTracker.recent }
        let halted = [0, 1].map { d in zip(parked, stopped).filter { $0 == d && newest - $1[$1.count - 1].time < VehicleTracker.recent }.count }

        /// The middle speed one way, with stopped cars counting as 0.
        func typical(_ speeds: [Double], _ way: [Int], _ current: [Bool], _ d: Int) -> Double {
            median(speeds.indices.filter { way[$0] == d && current[$0] }.map { speeds[$0] } + Array(repeating: 0, count: halted[d]))
        }
        let jammed = [0, 1].map { typical(motions.map(\.speed), way, current, $0) < Self.jam }
        if way.contains(where: { jammed[$0] }) {
            steady = way.map { jammed[$0] ? 0 : 1 }
            p = fit.solve(sightings())
            motions = measure(p)
        }
        parameters = p
        let cars = sightings()
        misfit = fit.misfit(p, cars)
        let speeds = motions.map(\.speed)

        // How much does the answer depend on which cars happened to pass?
        var random = SplitMix(state: 1), redone: [[Double]] = [[], []]
        for _ in 0..<resamples {
            let chosen = tracks.indices.map { _ in Int(random.next() % UInt64(tracks.count)) }
            let again = measure(fit.solve(chosen.map { cars[$0] }, from: p)).map(\.speed)
            for d in 0...1 {
                let value = typical(chosen.map { again[$0] }, chosen.map { way[$0] }, chosen.map { current[$0] }, d)
                if value.isFinite { redone[d].append(value) }
            }
        }
        // And on cars here being as tall as they are elsewhere? Seen from low down, a lot.
        let others = [0.95, 1.05].map { scale in
            let car = CarShape(height: 1.70 * scale)
            return measure(CameraFit(width: size.0, height: size.1, car: car).solve(cars, from: p), car).map(\.speed)
        }
        // Does only the speed limit keep the answer down?
        let unlimited = measure(CameraFit(width: size.0, height: size.1, isLimited: false).solve(cars, from: p)).map(\.speed)

        let (low, high) = (CameraPose.lowest, CameraPose.highest)
        let atLimit = [1, 3].contains { p[$0] < low[$0] + 0.01 } || [0, 1, 3].contains { p[$0] > high[$0] - 0.01 }
        let trend = median(zip(motions, way).filter { !jammed[$1] && $0.farOverNear.isFinite }.map(\.0.farOverNear))
        // Each check halves the score at its limit, costs little well inside it, and more beyond.
        func check(_ x: Double, _ sharpness: Double = 4) -> Double { 1 / (1 + pow(x, sharpness)) }
        let shared = check(4 * .pi / 180 / p[1])           // a flat view hides distance along the road
            * check(25 / Double(tracks.count))             // few cars can't average out the mix of models
            * check(misfit / 0.20)                         // boxes don't look like cars on a flat road
            * check(atLimit ? 1.25 : 0)                    // the camera makes no sense
            * check(trend.isFinite ? abs(log(trend)) / log(1.1) : 0) // cars seem to speed up as they cross

        directions = [0, 1].compactMap { d in
            let mine = speeds.indices.filter { way[$0] == d }
            let count = mine.filter { current[$0] }.count + halted[d]
            let speed = typical(speeds, way, current, d)
            guard count >= Self.fewestOneWay, !mine.isEmpty, speed.isFinite else { return nil }
            let middle = median(mine.map { speeds[$0] })
            let risk = others.map { other in abs(log(median(mine.map { other[$0] }) / middle)) }.max()!
            let held = abs(log(median(mine.map { unlimited[$0] }) / middle))
            let score = shared * check(risk / 0.20) * check(held / 0.20)
                * check(deviation(redone[d]) / max(speed, 2 / 0.15) / 0.15)
                * check(10 / Double(count))
                * check(speed / (90 / 2.23694), 12)        // no freeway flows faster
            // The checks catch errors that resampling can't see, so doubt widens the range too.
            let spread = deviation(redone[d].map { log(max($0, 0.2)) })
            let doubt = 0.08 + 0.25 * (1 - score)
            let width = 1.64 * (spread * spread + risk * risk + held * held / 4 + doubt * doubt).squareRoot()
            let heading: Heading = crosses ? (d == 0 ? .right : .left) : (d == 0 ? .away : .toward)
            return Direction(heading: heading, cars: count, speed: speed,
                             range: speed * exp(-width)...speed * exp(width), score: score,
                             vehiclesPerMinute: flow?[d])
        }
    }

    // MARK: One car

    /// How fast the vehicles on screen now are going, by their id, for those followed long enough.
    /// How far off the camera itself may be is in `directions`; it's the same for all of them.
    public func speeds(in tracker: VehicleTracker) -> [Int: Double] {
        let pose = CameraPose(parameters, width: width, height: height)
        var speeds: [Int: Double] = [:]
        for track in tracker.live {
            let end = track.rows[track.rows.count - 1].time
            let rows = track.rows.filter { $0.isClear && $0.time > end - 2 }
            guard rows.count >= 4, rows[rows.count - 1].time - rows[0].time >= 0.3 else { continue }
            let motion = Motion(rows, pose: pose, car: CarShape())
            // Too far away for its boxes to say much, or not driving like a car.
            guard motion.speedError < max(0.1 * motion.speed, 1.5), motion.speed < 120 / 2.23694 else { continue }
            speeds[track.id] = motion.speed
        }
        return speeds
    }

    // MARK: Pieces

    /// How one car moves over the road.
    struct Motion {
        var speed: Double
        /// Standard error of the speed from the boxes' jitter alone.
        var speedError: Double
        /// Radians; 90 degrees is straight away from the camera.
        var heading: Double
        /// Speed in the farther half of the crossing over the nearer, whichever way it drives.
        var farOverNear = Double.nan

        init(_ rows: [VehicleTrack.Row], pose: CameraPose, car: CarShape) {
            let first = rows[0].time, last = rows[rows.count - 1].time
            let direction = pose.heading(from: .mean(rows.filter { $0.time <= first + 0.25 }.map(\.box)),
                                         to: .mean(rows.filter { $0.time >= last - 0.25 }.map(\.box)))
            heading = atan2(direction.y, direction.x)
            let places = rows.map { (time: $0.time - first, at: pose.place($0.box, heading: direction, car: car).position) }
            (speed, speedError) = Self.slope(places[...])
            let half = places.firstIndex { $0.time >= (last - first) / 2 } ?? 0
            if min(half, places.count - half) >= 5, last - first > 1.5 {
                let ratio = max(Self.slope(places[half...]).speed, 1e-3) / max(Self.slope(places[..<half]).speed, 1e-3)
                farOverNear = direction.y > 0 ? ratio : 1 / ratio
            }
        }

        private static func slope(_ places: ArraySlice<(time: Double, at: SIMD2<Double>)>) -> (speed: Double, error: Double) {
            let n = Double(places.count)
            let time = places.reduce(0) { $0 + $1.time } / n
            let at = places.reduce(SIMD2<Double>.zero) { $0 + $1.at } / n
            let spread = places.reduce(0) { $0 + ($1.time - time) * ($1.time - time) }
            guard spread > 0, n > 2 else { return (0, .infinity) }
            let v = places.reduce(SIMD2<Double>.zero) { $0 + ($1.at - at) * ($1.time - time) } / spread
            let left = places.reduce(0) { sum, place in
                let d = place.at - at - v * (place.time - time)
                return sum + (d * d).sum()
            }
            return (hypot(v.x, v.y), (left / (n - 2) / spread).squareRoot())
        }
    }

    private static func axis(_ motions: [Motion]) -> (angle: Double, crosses: Bool) {
        let x = motions.reduce(0) { $0 + cos(2 * $1.heading) }, y = motions.reduce(0) { $0 + sin(2 * $1.heading) }
        let angle = atan2(y, x) / 2
        if abs(sin(angle)) > 0.35 { return (sin(angle) > 0 ? angle : angle + .pi, false) }
        return (cos(angle) > 0 ? angle : angle + .pi, true)
    }

    /// Vehicles a minute each way: along `axis`, a direction on the road, and against it.
    static func flow(_ tracker: VehicleTracker, pose: CameraPose, axis: Double) -> [Double]? {
        let (vehicles, seconds) = tracker.arrivals()
        guard seconds >= shortestCount else { return nil }
        let along = vehicles.count { (pose.heading(from: $0.from, to: $0.to) * SIMD2(cos(axis), sin(axis))).sum() >= 0 }
        return [along, vehicles.count - along].map { Double($0) * 60 / seconds }
    }

    /// Which way a stopped car faces: the way most cars drive where it stands.
    private static func way(of stopped: [VehicleTrack.Row], among tracks: [[VehicleTrack.Row]], _ way: [Int]) -> Int {
        let spot = VehicleTracker.spot(stopped)
        var counts = [0, 0]
        for (rows, d) in zip(tracks, way) { counts[d] += rows.count { spot.contains($0.box) } }
        return counts[1] > counts[0] ? 1 : 0
    }
}

private func deviation(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return 0 }
    let mean = values.reduce(0, +) / Double(values.count)
    return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
}

/// Repeatable random numbers, so the same cars always give the same answer.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
