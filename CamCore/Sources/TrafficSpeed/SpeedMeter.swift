import Foundation

/// Measures traffic speed from one camera's vehicles as they're found, for as long as it's watched.
/// The more cars pass, the better it gets.
public actor SpeedMeter {
    public struct Reading: Sendable {
        /// Each vehicle's id, in the order they were given.
        public var ids: [Int?]
        /// Meters per second, by vehicle id.
        public var speeds: [Int: Double]
        public var estimate: SpeedEstimate?
        /// Cars that can be measured so far, for while there's no estimate.
        public var cars: Int
    }

    private var tracker: VehicleTracker
    private var estimate: SpeedEstimate?
    private var fitting: Task<Void, Never>?
    private var generation = 0
    private var lastFit: (time: Double, cars: Int)?
    private var speeds: [Int: Double] = [:]
    private var cars = 0
    private var refreshed = -Double.infinity
    private var newest = -Double.infinity

    /// The video's size only sets the units; it needn't change when the stream's quality does.
    public init(width: Double, height: Double) {
        tracker = VehicleTracker(width: width, height: height)
    }

    /// Forgets everything, for when the camera has turned or zoomed.
    public func reset() {
        tracker = VehicleTracker(width: tracker.width, height: tracker.height)
        fitting?.cancel()
        fitting = nil
        generation += 1
        (estimate, lastFit, speeds, cars, refreshed, newest) = (nil, nil, [:], 0, -.infinity, -.infinity)
    }

    public func add(_ found: [Detection], at time: Double) -> Reading {
        // A frame that's been here already would look like a jump back, and lose every car.
        guard !(0..<1).contains(newest - time) else {
            return Reading(ids: found.map { _ in nil }, speeds: speeds, estimate: estimate, cars: cars)
        }
        newest = time
        let ids = tracker.add(found, at: time)
        // Twice a second is as fast as anyone can read, and much less work.
        if !(0..<0.5).contains(time - refreshed) {
            refreshed = time
            cars = tracker.measurable().moving.count
            if let estimate {
                // A car keeps its last speed while something is in front of it.
                let here = Set(tracker.live.map(\.id))
                speeds = speeds.filter { here.contains($0.key) }.merging(estimate.speeds(in: tracker)) { $1 }
            }
            fitIfWorthwhile(at: time)
        }
        return Reading(ids: ids, speeds: speeds, estimate: estimate, cars: cars)
    }

    /// Solves again when a fifth more cars have come by, but at most every 3 seconds and at least
    /// every 20, since traffic changes too.
    private func fitIfWorthwhile(at time: Double) {
        guard fitting == nil, cars >= SpeedEstimate.fewestCars else { return }
        if let lastFit, time > lastFit.time {
            let waited = time - lastFit.time
            guard waited > 20 || waited > 3 && Double(cars) > Double(lastFit.cars) * 1.2 else { return }
        }
        lastFit = (time, cars)
        let (tracker, previous, generation) = (tracker, estimate, generation)
        fitting = Task {
            let found = await Task.detached(priority: .utility) { SpeedEstimate(tracker, previous: previous) }.value
            guard generation == self.generation else { return }
            if let found { estimate = found }
            fitting = nil
        }
    }
}
