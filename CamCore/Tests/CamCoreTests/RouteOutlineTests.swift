import Foundation
import Testing
@testable import CamCore

struct RouteOutlineTests {
    private func distance(_ p: SIMD2<Double>, to line: [SIMD2<Double>]) -> Double {
        zip(line, line.dropFirst()).map { RouteOutline.distance(from: p, toSegment: $0, $1) }.min()!
    }

    /// Points along the closed outline, close together.
    private func sampled(_ outline: [SIMD2<Double>]) -> [SIMD2<Double>] {
        zip(outline, outline.dropFirst() + outline.prefix(1)).flatMap { a, b in
            (0..<20).map { a + (b - a) * (Double($0) / 20) }
        }
    }

    @Test func runsAlongBothSidesOfAStraightLine() {
        let outline = RouteOutline.around([[0, 0], [100, 0]], offset: 5)
        for corner in [SIMD2(0.0, 5.0), [100, 5], [100, -5], [0, -5]] {
            #expect(outline.contains { RouteOutline.distance(from: $0, toSegment: corner, corner) < 1e-9 })
        }
        // Rounded at the ends.
        #expect(abs(outline.map(\.x).max()! - 105) < 1e-9)
        #expect(abs(outline.map(\.x).min()! + 5) < 1e-9)
    }

    @Test func leavesTheMiddleClearAroundBends() {
        // Bends of 45, 90 and 135 degrees, each way, with room for the band.
        let line: [SIMD2<Double>] = [[0, 0], [100, 0], [200, 100], [300, 0], [300, -100], [400, -100], [330, -30]]
        for p in sampled(RouteOutline.around(line, offset: 5)) {
            let distance = distance(p, to: line)
            #expect(distance > 4.7 && distance < 5.01)
        }
    }

    @Test func leavesTheMiddleClearInsideTightBends() {
        // Right and U-turns made in steps much shorter than the band is wide.
        for line: [SIMD2<Double>] in [[[0, 0], [100, 0], [102, 1], [103, 3], [103, 100]],
                                      [[0, 0], [100, 0], [103, 3], [103, 6], [100, 9], [0, 40]],
                                      // Right at the start.
                                      [[0, 0], [2, 0], [2, -100]],
                                      [[0, 0], [8, 0], [9, 3], [-60, 40]]] {
            // Whichever way the route runs, and whichever side the bend is on.
            let mirrored = line.map { SIMD2($0.x, -$0.y) }
            for line in [line, line.reversed(), mirrored, mirrored.reversed()] {
                let outline = RouteOutline.around(line, offset: 5)
                for p in sampled(outline) { #expect(distance(p, to: line) > 4.3) }
                // Nothing but the loops is gone.
                for x in [line[0], line[line.count - 1]] {
                    #expect(zip(outline, outline.dropFirst() + outline.prefix(1)).contains {
                        RouteOutline.distance(from: x, toSegment: $0, $1) < 5.01
                    })
                }
            }
        }
    }

    @Test func staysInTheBandWhereBendsAreTighterThanIt() {
        let switchbacks = (0..<40).map { SIMD2(Double($0 % 2) * 3, Double($0) * 1.5) }
        for line in [switchbacks, [[0, 0], [50, 0], [0, 0]], [[0, 0], [50, 0], [50, 2], [0, 2]]] {
            let outline = RouteOutline.around(line, offset: 5)
            #expect(!outline.isEmpty)
            // Up to an eighth of the offset comes from leaving out detail.
            for p in sampled(outline) { #expect(distance(p, to: line) < 5 * 1.125 + 0.01) }
        }
    }

    @Test func goesAllTheWayAroundAShortLine() {
        let outline = RouteOutline.around([[0, 0], [1, 0]], offset: 5)
        #expect(abs(outline.map(\.x).max()! - 6) < 1e-9 && abs(outline.map(\.x).min()! + 5) < 1e-9)
        #expect(abs(outline.map(\.y).max()! - 5) < 1e-9 && abs(outline.map(\.y).min()! + 5) < 1e-9)
    }

    @Test func dropsDetailTooFineToSee() {
        let wobbly = (0...1000).map { SIMD2(Double($0), $0 % 2 == 0 ? 0 : 0.1) }
        #expect(RouteOutline.simplified(wobbly, tolerance: 0.5) == [[0, 0], [1000, 0]])
        #expect(RouteOutline.simplified(wobbly, tolerance: 0.05).count > 900)
    }

    @Test func needsALineWithLength() {
        #expect(RouteOutline.around([], offset: 5).isEmpty)
        #expect(RouteOutline.around([[1, 1]], offset: 5).isEmpty)
        #expect(RouteOutline.around([[1, 1], [1, 1], [1, 1]], offset: 5).isEmpty)
        #expect(RouteOutline.around([[0, 0], [1, 1]], offset: 0).isEmpty)
    }

    @Test func isQuickEnoughToRedoAfterEachZoom() {
        // A cross-country route's worth of points.
        let line = (0..<20_000).map { SIMD2(Double($0), 200 * sin(Double($0) / 90)) }
        let elapsed = ContinuousClock().measure { _ = RouteOutline.around(line, offset: 5) }
        #expect(elapsed < .seconds(1)) // generous: this is an unoptimized build
    }
}
