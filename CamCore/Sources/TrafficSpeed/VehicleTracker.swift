import Foundation

/// A vehicle the detector found in one frame.
public struct Detection: Sendable {
    public var box: PixelBox
    public var score: Double
    /// Not a truck or bus, whose sizes vary too much to measure by.
    public var isCar: Bool

    public init(box: PixelBox, score: Double, isCar: Bool) {
        (self.box, self.score, self.isCar) = (box, score, isCar)
    }

    /// From the app's detector, whose boxes are in fractions of the frame. It sees the frame squeezed
    /// to 384 x 384 and draws distant vehicles a little too big, which would skew their distance. The
    /// amounts, in its own pixels, come from comparing 40,000 of its boxes with a larger model's.
    public init(x: Double, y: Double, width: Double, height: Double, videoWidth: Double, videoHeight: Double,
                score: Double, isCar: Bool) {
        func excess(_ size: Double, _ small: (Double, Double), _ large: (Double, Double)) -> Double {
            small.1 + (large.1 - small.1) * min(max((size - small.0) / (large.0 - small.0), 0), 1)
        }
        var (left, top, right, bottom) = (x * 384, y * 384, (x + width) * 384, (y + height) * 384)
        let wide = excess(width * 384, (8, 0.27), (14, 0))
        let above = excess(height * 384, (12, 0.28), (30, 0.10)), below = excess(height * 384, (12, 0.32), (30, 0.03))
        if right - left > 2 * wide, bottom - top > 2 * (above + below) {
            left += wide / 2; right -= wide / 2
            top += above; bottom -= below
        }
        self.init(box: PixelBox(x1: left / 384 * videoWidth, y1: top / 384 * videoHeight,
                                x2: right / 384 * videoWidth, y2: bottom / 384 * videoHeight), score: score, isCar: isCar)
    }
}

/// One vehicle, followed from frame to frame.
struct VehicleTrack: Sendable {
    struct Row: Sendable {
        var time: Double
        var box: PixelBox
        /// Whole and clear of other vehicles, so its size can be trusted.
        var isClear: Bool
    }

    let id: Int
    var rows: [Row]
    fileprivate(set) var cars = 0
    fileprivate(set) var seen = 0
    fileprivate var velocity = SIMD2<Double>.zero

    /// The rows worth measuring, once there are enough of them.
    var clearRows: [Row]? {
        let clear = rows.filter(\.isClear)
        guard Double(cars) >= 0.7 * Double(seen), clear.count >= 6,
              clear[clear.count - 1].time - clear[0].time >= 0.5 else { return nil }
        return clear
    }

    /// Where it came from and got to, if it drove at least its own length. Any vehicle, measured or not.
    var passage: Passage? {
        let first = rows[0], last = rows[rows.count - 1]
        let size = median(rows.map { max($0.box.width, $0.box.height) })
        guard hypot(last.box.midX - first.box.midX, last.box.y2 - first.box.y2) > size else { return nil }
        return Passage(from: first.box, to: last.box, start: first.time)
    }

    struct Passage: Sendable {
        var from, to: PixelBox
        /// When it was first seen.
        var start: Double
    }
}

/// Follows vehicles between frames, and keeps the recent ones that are good for measuring speed.
public struct VehicleTracker: Sendable {
    /// Smaller boxes, in pixels, are mostly rounding error.
    static let smallest = 18.0
    /// A new vehicle needs this much confidence, and a box used for measuring this much.
    static let newScore = 0.5, clearScore = 0.4
    /// Vehicles kept for fitting. Older ones make way.
    static let kept = 250
    /// Seconds without being seen before a vehicle has gone.
    static let gone = 0.4
    /// Seconds it takes to find the vehicles that were there already when watching started.
    static let settling = 0.5
    /// Traffic changes, so only the last few minutes count.
    static let recent = 300.0

    public let width, height: Double
    private(set) var live: [VehicleTrack] = []
    private(set) var done: [VehicleTrack] = []
    private var nextID = 0
    /// Recent vehicles that have gone, for counting. Unlike `done`, trucks and partly hidden cars too.
    private var passed: [VehicleTrack.Passage] = []
    /// When frames came in. Between these, vehicles went by unseen.
    private var watched: [ClosedRange<Double>] = []

    public init(width: Double, height: Double) {
        (self.width, self.height) = (width, height)
    }

    /// Adds a frame's detections. Returns each one's vehicle, if it belongs to one.
    public mutating func add(_ found: [Detection], at time: Double) -> [Int?] {
        // A jump back in time starts over; vehicles unseen for a while have gone.
        let gone = live.filter { time - $0.rows.last!.time > Self.gone || time <= $0.rows.last!.time }
        live.removeAll { track in gone.contains { $0.id == track.id } }
        done += gone.filter { $0.clearRows != nil }
        if done.count > Self.kept { done.removeFirst(done.count - Self.kept) }
        passed += gone.compactMap(\.passage)
        watch(at: time)

        var pairs: [(cost: Double, track: Int, found: Int)] = []
        for (n, track) in live.enumerated() {
            let last = track.rows.last!, w = last.box.width, h = last.box.height
            let expected = SIMD2(last.box.midX, last.box.midY) + track.velocity * (time - last.time)
            let limit = track.rows.count < 3 ? 1.3 : 0.7
            for (m, item) in found.enumerated() {
                let cost = hypot((expected.x - item.box.midX) / w, (expected.y - item.box.midY) / h)
                    + abs(log(item.box.width / w)) + abs(log(item.box.height / h))
                if cost < limit { pairs.append((cost, n, m)) }
            }
        }
        var ids = [Int?](repeating: nil, count: found.count)
        var taken = Set<Int>()
        for pair in pairs.sorted(by: { $0.cost < $1.cost }) where ids[pair.found] == nil && !taken.contains(pair.track) {
            taken.insert(pair.track)
            let last = live[pair.track].rows.last!, box = found[pair.found].box
            let moved = SIMD2(box.midX - last.box.midX, box.midY - last.box.midY) / max(time - last.time, 1e-3)
            let blend = live[pair.track].rows.count < 2 ? 1 : 0.4
            live[pair.track].velocity = blend * moved + (1 - blend) * live[pair.track].velocity
            append(found, pair.found, at: time, to: &live[pair.track])
            ids[pair.found] = live[pair.track].id
        }
        for m in found.indices where ids[m] == nil && found[m].score >= Self.newScore {
            var track = VehicleTrack(id: nextID, rows: [])
            nextID += 1
            append(found, m, at: time, to: &track)
            live.append(track)
            ids[m] = track.id
        }
        return ids
    }

    private mutating func watch(at time: Double) {
        if let last = watched.last, time < last.upperBound { (watched, passed) = ([], []) }
        if let last = watched.last, time - last.upperBound <= Self.gone {
            watched[watched.count - 1] = last.lowerBound...time
        } else {
            watched.append(time...time)
        }
        watched.removeAll { $0.upperBound < time - Self.recent }
        passed.removeAll { $0.start < time - Self.recent }
    }

    /// Vehicles that came into view in the last few minutes, and how many seconds of that time were watched.
    func arrivals() -> (vehicles: [VehicleTrack.Passage], seconds: Double) {
        let start = (watched.last?.upperBound ?? 0) - Self.recent
        let vehicles = (passed + live.compactMap(\.passage)).filter { vehicle in
            vehicle.start >= start && !watched.contains { (0...Self.settling).contains(vehicle.start - $0.lowerBound) }
        }
        return (vehicles, watched.reduce(0) { $0 + $1.upperBound - max($1.lowerBound, start) })
    }

    private func append(_ found: [Detection], _ index: Int, at time: Double, to track: inout VehicleTrack) {
        track.seen += 1
        if found[index].isCar { track.cars += 1 }
        track.rows.append(.init(time: time, box: found[index].box, isClear: isClear(found, index)))
        // A car stopped for minutes doesn't need every frame, but does need its first: that's when it came.
        if track.rows.count > 600 { track.rows = Swift.stride(from: 0, to: track.rows.count, by: 2).map { track.rows[$0] } }
    }

    private func isClear(_ found: [Detection], _ index: Int) -> Bool {
        let b = found[index].box
        guard found[index].score > Self.clearScore, b.x1 > 4, b.y1 > 4, b.x2 < width - 4, b.y2 < height - 4,
              min(b.width, b.height) >= Self.smallest * 0.6, max(b.width, b.height) >= Self.smallest else { return false }
        return !found.indices.contains { other in
            guard other != index else { return false }
            let o = found[other].box
            let shared = max(0, min(o.x2, b.x2) - max(o.x1, b.x1)) * max(0, min(o.y2, b.y2) - max(o.y1, b.y1))
            return shared > 0.05 * b.width * b.height
        }
    }

    /// Cars that crossed part of the view, and cars that sat still somewhere a moving car also
    /// drove, so not parked ones.
    func measurable() -> (moving: [[VehicleTrack.Row]], stopped: [[VehicleTrack.Row]]) {
        var moving: [[VehicleTrack.Row]] = [], still: [[VehicleTrack.Row]] = []
        for track in done + live {
            guard let rows = track.clearRows else { continue }
            let first = rows[0], last = rows[rows.count - 1], seconds = last.time - first.time
            let size = median(track.rows.map { max($0.box.width, $0.box.height) })
            let travelled = hypot(last.box.x1 - first.box.x1, last.box.y2 - first.box.y2)
            if travelled > size {
                moving.append(rows)
            } else if seconds > 2, travelled / seconds < 0.3 * size {
                still.append(rows)
            }
        }
        let stopped = still.filter { rows in
            let spot = Self.spot(rows)
            return moving.contains { $0.contains { spot.contains($0.box) } }
        }
        return (moving, stopped)
    }

    static func spot(_ rows: [VehicleTrack.Row]) -> PixelBox {
        PixelBox(x1: median(rows.map(\.box.x1)), y1: median(rows.map(\.box.y1)),
                 x2: median(rows.map(\.box.x2)), y2: median(rows.map(\.box.y2)))
    }
}

extension PixelBox {
    /// Whether another box's center is inside.
    func contains(_ other: PixelBox) -> Bool {
        other.midX > x1 && other.midX < x2 && other.midY > y1 && other.midY < y2
    }
}
