import Foundation

/// Notices when the camera has turned or zoomed, by comparing small gray pictures of the view.
/// Everything measured before then is about a different view.
public struct ViewWatch: Sendable {
    /// The pictures' width and height.
    public static let side = 192
    private static let reach = 4

    private var reference: [Float]?
    private var misses = 0

    public init() {}

    /// Whether the view has changed, given a picture of `side` x `side` gray values. Check every few
    /// seconds. One odd picture isn't enough: a glitch or a passing truck can cause that.
    public mutating func hasMoved(_ picture: [UInt8]) -> Bool {
        precondition(picture.count == Self.side * Self.side)
        let edges = Self.edges(picture)
        guard let reference else {
            reference = edges
            return false
        }
        let best = Self.bestShift(from: reference, to: edges)
        // Poles sway by a pixel or two, which averages out. On 35 cameras the same view is at least
        // 0.44 alike, and one turned well away at most 0.37.
        guard best.shift > 2 || best.likeness < 0.4 else {
            misses = 0
            return false
        }
        misses += 1
        guard misses >= 2 else { return false }
        self.reference = edges
        misses = 0
        return true
    }

    /// Edges stay put when clouds and headlights change the brightness.
    private static func edges(_ picture: [UInt8]) -> [Float] {
        var edges = [Float](repeating: 0, count: picture.count)
        for y in 1..<side - 1 {
            for x in 1..<side - 1 {
                let i = y * side + x
                let across = Float(picture[i + 1]) - Float(picture[i - 1]), down = Float(picture[i + side]) - Float(picture[i - side])
                edges[i] = min((across * across + down * down).squareRoot(), 80)
            }
        }
        return edges
    }

    /// The shift, in pixels, that lines the two up best, and how alike they then are, up to 1.
    static func bestShift(from a: [Float], to b: [Float]) -> (shift: Int, likeness: Float) {
        var best = (shift: 0, likeness: -Float.infinity), still = -Float.infinity
        for dy in -reach...reach {
            for dx in -reach...reach {
                var (n, sa, sb, saa, sbb, sab) = (Float(0), Float(0), Float(0), Float(0), Float(0), Float(0))
                for y in Swift.stride(from: 1 + reach, to: side - 1 - reach, by: 1) {
                    for x in (1 + reach)..<(side - 1 - reach) {
                        let p = a[y * side + x], q = b[(y + dy) * side + x + dx]
                        n += 1; sa += p; sb += q; saa += p * p; sbb += q * q; sab += p * q
                    }
                }
                let spread = ((saa - sa * sa / n) * (sbb - sb * sb / n)).squareRoot()
                let likeness = spread > 0 ? (sab - sa * sb / n) / spread : 0
                if dx == 0, dy == 0 { still = likeness }
                if likeness > best.likeness { best = (max(abs(dx), abs(dy)), likeness) }
            }
        }
        // A blurry or dark picture lines up about as well anywhere.
        return best.likeness > still + 0.02 ? best : (0, still)
    }
}
