import Foundation

/// A few moments of one car's crossing: enough to fit the camera to.
struct Crossing: Sendable {
    struct Moment: Sendable {
        var time: Double
        var box: PixelBox
        /// The box a little earlier and later, for the direction the car points.
        var before, after: PixelBox
    }

    let moments: [Moment]

    init(_ rows: [VehicleTrack.Row]) {
        let last = rows.count - 1
        var picked: [Int] = []
        for k in 0..<8 where picked.last != last * k / 7 { picked.append(last * k / 7) }
        moments = picked.map { i in
            // Half a second either side, or longer for a slow car, until it has clearly moved.
            let row = rows[i], far = 0.75 * max(row.box.width, row.box.height)
            func moved(_ j: Int) -> Bool { hypot(rows[j].box.x1 - row.box.x1, rows[j].box.y2 - row.box.y2) > far }
            var low = i, high = i
            while low > 0, rows[low - 1].time >= row.time - 0.5 || !moved(low) { low -= 1 }
            while high < last, rows[high + 1].time <= row.time + 0.5 || !moved(high) { high += 1 }
            let third = max(1, (high - low + 1) / 3)
            return Moment(time: row.time, box: row.box,
                          before: .mean(rows[low..<low + third].map(\.box)),
                          after: .mean(rows[high - third + 1...high].map(\.box)))
        }
    }
}

/// Finds the camera that makes typical-size cars match the boxes seen all over the image.
struct CameraFit {
    let width, height: Double
    var car = CarShape()
    /// Whether to rule out cameras that would make the traffic faster than it ever drives.
    var isLimited = true

    /// About as fast as freeway traffic averages. The limit only works one way, so it can't hide a slowdown.
    private static let fastest = 80 / 2.23694

    /// Each car, and how much to count on it holding its speed as it crosses the view.
    typealias Sighting = (crossing: Crossing, steady: Double)

    /// Residuals of a crossing with this many moments.
    private static func count(_ moments: Int) -> Int { moments * 2 + 2 }

    /// How much bigger than its box each modeled car is, as logs of width and height ratios, then how
    /// far each car's speed is over the limit, and the log of its speed in the second half of its
    /// crossing over the first.
    private func residuals(_ p: CameraPose.Parameters, _ cars: [Sighting], into out: inout [Double]) {
        out.removeAll(keepingCapacity: true)
        let pose = CameraPose(p, width: width, height: height)
        for (crossing, steady) in cars {
            let moments = crossing.moments, last = moments.count - 1, middle = last / 2
            var start = SIMD2<Double>.zero, halfway = start, end = start
            for (i, m) in moments.enumerated() {
                let placed = pose.place(m.box, heading: pose.heading(from: m.before, to: m.after), car: car)
                let trust = trust(m.box)
                out.append(trust * log(max(placed.box.width, 1e-3) / m.box.width))
                out.append(trust * log(max(placed.box.height, 1e-3) / m.box.height))
                if i == 0 { start = placed.position }
                if i == middle { halfway = placed.position }
                if i == last { end = placed.position }
            }
            func speed(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ seconds: Double) -> Double {
                max(hypot(b.x - a.x, b.y - a.y) / max(seconds, 1e-3), 0.1)
            }
            let overall = speed(start, end, moments[last].time - moments[0].time)
            out.append(isLimited ? max(0, log(overall / Self.fastest)) : 0)
            out.append(steady * log(speed(halfway, end, moments[last].time - moments[middle].time)
                                    / speed(start, halfway, moments[middle].time - moments[0].time)))
        }
        out.append(p[2] * 10) // these cameras are mounted close to level
    }

    /// Mismatches beyond this count for less than their square.
    private static let soft = 0.1

    private static func cost(_ r: [Double]) -> Double {
        r.reduce(0) { $0 + 2 * ((1 + ($1 / soft) * ($1 / soft)).squareRoot() - 1) }
    }

    func cost(_ p: CameraPose.Parameters, _ cars: [Sighting]) -> Double {
        var all: [Double] = []
        residuals(p, cars, into: &all)
        return Self.cost(all)
    }

    /// Distant vehicles count for less: their boxes are only a few of the detector's pixels, and the
    /// road there is more likely to have curved or climbed away from the flat one assumed here.
    private func trust(_ box: PixelBox) -> Double {
        let size = 384 * (box.width / width * box.height / height).squareRoot()
        return min(1, pow(size / 40, 1.5))
    }

    /// Typical size mismatch, robust to odd vehicles.
    func misfit(_ p: CameraPose.Parameters, _ cars: [Sighting]) -> Double {
        var all: [Double] = []
        residuals(p, cars, into: &all)
        var sizes: [Double] = [], i = 0
        for (crossing, _) in cars {
            for (n, moment) in crossing.moments.enumerated() {
                let trust = trust(moment.box)
                sizes += [abs(all[i + n * 2]) / trust, abs(all[i + n * 2 + 1]) / trust]
            }
            i += Self.count(crossing.moments.count)
        }
        return median(sizes) * 1.48
    }

    /// The best camera, starting from a known one or from scratch.
    func solve(_ cars: [Sighting], from start: CameraPose.Parameters? = nil) -> CameraPose.Parameters {
        if let start { return refine(start, cars).parameters }
        // Try many starting points on some of the cars, then finish on all of them.
        let few = Swift.stride(from: 0, to: cars.count, by: max(1, cars.count / 40)).map { cars[$0] }
        var best: (parameters: CameraPose.Parameters, cost: Double)?
        for zoom in [0.8, 1.6, 3.5] {
            for tilt in [0.1, 0.25, 0.5] {
                let found = refine([log(zoom), tilt, 0, log(12)], few)
                if found.cost < best?.cost ?? .infinity { best = found }
            }
        }
        return refine(best!.parameters, cars).parameters
    }

    /// Levenberg-Marquardt within the allowed ranges.
    private func refine(_ start: CameraPose.Parameters, _ cars: [Sighting]) -> (parameters: CameraPose.Parameters, cost: Double) {
        let soft = Self.soft, scale = SIMD4(0.3, 0.05, 0.02, 0.3)
        let (low, high) = (CameraPose.lowest, CameraPose.highest)
        var p = start.clamped(lowerBound: low, upperBound: high)
        var r: [Double] = [], trial: [Double] = []
        residuals(p, cars, into: &r)
        var now = Self.cost(r), damping = 1e-2
        var slopes = [[Double]](repeating: [], count: 4)
        for _ in 0..<60 {
            for k in 0..<4 {
                let step = scale[k] * (p[k] + scale[k] * 1e-5 > high[k] ? -1e-5 : 1e-5)
                var q = p
                q[k] += step
                residuals(q, cars, into: &slopes[k])
                for i in r.indices { slopes[k][i] = (slopes[k][i] - r[i]) / step * scale[k] }
            }
            var normal = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
            var gradient = [Double](repeating: 0, count: 4)
            for i in r.indices {
                let weight = 1 / (1 + (r[i] / soft) * (r[i] / soft)).squareRoot()
                for a in 0..<4 {
                    gradient[a] += weight * slopes[a][i] * r[i]
                    for b in a..<4 { normal[a][b] += weight * slopes[a][i] * slopes[b][i] }
                }
            }
            for a in 0..<4 { for b in 0..<a { normal[a][b] = normal[b][a] } }
            // A parameter pushing against its limit stays there.
            let free = (0..<4).filter { !(p[$0] <= low[$0] && gradient[$0] > 0) && !(p[$0] >= high[$0] && gradient[$0] < 0) }
            var improved = false
            while damping < 1e8 {
                let step = solveLinear(free.map { a in free.map { b in normal[a][b] + (a == b ? damping * max(normal[a][a], 1e-9) : 0) } },
                                       free.map { -gradient[$0] })
                var q = p
                for (n, k) in free.enumerated() { q[k] += step[n] * scale[k] }
                q.clamp(lowerBound: low, upperBound: high)
                residuals(q, cars, into: &trial)
                let next = Self.cost(trial)
                if next < now {
                    improved = now - next > 1e-8 * now
                    (p, now) = (q, next)
                    swap(&r, &trial)
                    damping = max(damping / 5, 1e-9)
                    break
                }
                damping *= 4
            }
            if !improved { break }
        }
        return (p, now)
    }
}

/// Gaussian elimination, for the handful of equations above.
private func solveLinear(_ matrix: [[Double]], _ right: [Double]) -> [Double] {
    var m = matrix, x = right
    let n = right.count
    for i in 0..<n {
        let pivot = (i..<n).max { abs(m[$0][i]) < abs(m[$1][i]) }!
        m.swapAt(i, pivot)
        x.swapAt(i, pivot)
        guard abs(m[i][i]) > 1e-300 else { continue }
        for j in i + 1..<max(n, i + 1) {
            let factor = m[j][i] / m[i][i]
            for k in i..<n { m[j][k] -= factor * m[i][k] }
            x[j] -= factor * x[i]
        }
    }
    for i in (0..<n).reversed() {
        for k in i + 1..<max(n, i + 1) { x[i] -= m[i][k] * x[k] }
        x[i] = abs(m[i][i]) > 1e-300 ? x[i] / m[i][i] : 0
    }
    return x
}

func median(_ values: [Double]) -> Double {
    percentile(values, 0.5)
}

func percentile(_ values: [Double], _ part: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted(), at = part * Double(sorted.count - 1), low = Int(at)
    return sorted[low] + (sorted[min(low + 1, sorted.count - 1)] - sorted[low]) * (at - Double(low))
}
