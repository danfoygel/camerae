import Foundation

/// The outline of the band a route covers on the map: solid edges that leave its middle clear, so
/// what the map draws on the road itself still shows.
public enum RouteOutline {
    /// A closed line around `line` at `offset` from it, in the same flat units, with rounded ends
    /// (the last point joins the first). Empty when the line has no length.
    ///
    /// Where the line passes close beside itself the outline can cross into the middle, but it never
    /// strays more than a sliver past `offset`.
    public static func around(_ line: [SIMD2<Double>], offset: Double) -> [SIMD2<Double>] {
        // Detail much finer than the band can't be seen, and would only put kinks in its edges.
        let line = simplified(line, tolerance: offset / 8)
        guard line.count > 1, offset > 0 else { return [] }
        // Out along one side and back along the other, turning around at each end.
        let loop = line + line.dropFirst().dropLast().reversed()
        let outline = loop.indices.flatMap { i in
            corner(from: loop[(i + loop.count - 1) % loop.count], at: loop[i],
                   to: loop[(i + 1) % loop.count], offset: offset)
        }
        return withoutSmallLoops(outline, upTo: 8 * offset)
    }

    /// Cuts off the loops, up to a given length, that a closed outline makes inside bends tighter
    /// than its offset.
    private static func withoutSmallLoops(_ outline: [SIMD2<Double>], upTo limit: Double) -> [SIMD2<Double>] {
        // Starting from a point on the very outside, so that no loop runs past the start.
        guard let start = outline.indices.min(by: { outline[$0].x < outline[$1].x }) else { return [] }
        var result: [SIMD2<Double>] = []
        for point in outline[start...] + outline[...start] {
            if let last = result.last {
                var looped = 0.0
                var i = result.count - 2
                while i > 0, looped < limit {
                    looped += length(result[i + 1] - result[i])
                    // The closing segment only meets the first one where they join.
                    if result[i - 1] != point, let crossing = crossing(result[i - 1], result[i], last, point) {
                        result.removeSubrange(i...)
                        result.append(crossing)
                        break
                    }
                    i -= 1
                }
            }
            result.append(point)
        }
        return result.dropLast()
    }

    /// Where segment a–b crosses segment c–d.
    private static func crossing(_ a: SIMD2<Double>, _ b: SIMD2<Double>,
                                 _ c: SIMD2<Double>, _ d: SIMD2<Double>) -> SIMD2<Double>? {
        let (ab, cd, ac) = (b - a, d - c, c - a)
        let cross = ab.x * cd.y - ab.y * cd.x
        guard cross != 0 else { return nil }
        let t = (ac.x * cd.y - ac.y * cd.x) / cross, u = (ac.x * ab.y - ac.y * ab.x) / cross
        return (0...1).contains(t) && (0...1).contains(u) ? a + ab * t : nil
    }

    /// The outline's points where the line turns at `point`, on the side a quarter turn (x toward y)
    /// from the way it's going.
    private static func corner(from previous: SIMD2<Double>, at point: SIMD2<Double>, to next: SIMD2<Double>,
                               offset: Double) -> [SIMD2<Double>] {
        let (before, after) = (point - previous, next - point)
        let (a, b) = (before / length(before), after / length(after))
        let normal = SIMD2(-a.y, a.x)
        var turn = atan2(a.x * b.y - a.y * b.x, a.x * b.x + a.y * b.y)
        // Turning straight back goes around the outside.
        if turn > .pi - 1e-6 { turn = -.pi }

        if turn > 0 {
            // Inside the bend the two edges meet early, unless the line is too short for them to.
            let shortened = offset * tan(turn / 2)
            if shortened <= min(length(before), length(after)) / 2 {
                return [point + rotated(normal, by: turn / 2) * (offset / cos(turn / 2))]
            }
            return [point + normal * offset, point + rotated(normal, by: turn) * offset]
        }
        // Around the outside, an arc.
        if turn > -0.2 { return [point + rotated(normal, by: turn / 2) * offset] }
        let steps = Int((-turn / (.pi / 6)).rounded(.up))
        return (0...steps).map { point + rotated(normal, by: turn * Double($0) / Double(steps)) * offset }
    }

    /// The line without the points that are within `tolerance` of the line through the others
    /// (Douglas–Peucker), or that repeat the one before.
    static func simplified(_ line: [SIMD2<Double>], tolerance: Double) -> [SIMD2<Double>] {
        guard line.count > 1 else { return line }
        var keep = [Bool](repeating: false, count: line.count)
        keep[0] = true
        keep[line.count - 1] = true
        var spans = [(0, line.count - 1)]
        while let (first, last) = spans.popLast() {
            guard last - first > 1 else { continue }
            var farthest = (index: first, distance: tolerance)
            for i in first + 1 ..< last {
                let distance = distance(from: line[i], toSegment: line[first], line[last])
                if distance > farthest.distance { farthest = (i, distance) }
            }
            guard farthest.index != first else { continue }
            keep[farthest.index] = true
            spans.append((first, farthest.index))
            spans.append((farthest.index, last))
        }
        var result: [SIMD2<Double>] = []
        for (point, keep) in zip(line, keep) where keep && point != result.last { result.append(point) }
        return result
    }

    static func distance(from p: SIMD2<Double>, toSegment a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let along = b - a, lengthSquared = (along * along).sum()
        let t = lengthSquared == 0 ? 0 : max(0, min(1, ((p - a) * along).sum() / lengthSquared))
        return length(p - (a + along * t))
    }

    private static func length(_ v: SIMD2<Double>) -> Double { (v * v).sum().squareRoot() }

    private static func rotated(_ v: SIMD2<Double>, by angle: Double) -> SIMD2<Double> {
        SIMD2(v.x * cos(angle) - v.y * sin(angle), v.x * sin(angle) + v.y * cos(angle))
    }
}
