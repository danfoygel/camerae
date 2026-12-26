import Foundation

/// A box in square pixels of the video, from its top left.
public struct PixelBox: Sendable, Equatable {
    public var x1, y1, x2, y2: Double

    public init(x1: Double, y1: Double, x2: Double, y2: Double) {
        (self.x1, self.y1, self.x2, self.y2) = (x1, y1, x2, y2)
    }

    var width: Double { x2 - x1 }
    var height: Double { y2 - y1 }
    var midX: Double { (x1 + x2) / 2 }
    var midY: Double { (y1 + y2) / 2 }

    static func mean(_ boxes: some Collection<PixelBox>) -> PixelBox {
        var sum = PixelBox(x1: 0, y1: 0, x2: 0, y2: 0)
        for b in boxes { sum.x1 += b.x1; sum.y1 += b.y1; sum.x2 += b.x2; sum.y2 += b.y2 }
        let n = Double(boxes.count)
        return PixelBox(x1: sum.x1 / n, y1: sum.y1 / n, x2: sum.x2 / n, y2: sum.y2 / n)
    }
}

/// Where the camera is and how it's zoomed, for a flat road. Positions on the road are in meters,
/// x to the right of the camera and y ahead of it.
struct CameraPose: Sendable {
    /// Log zoom (focal length over image width), downward tilt, roll, log height.
    typealias Parameters = SIMD4<Double>

    /// Zoom 0.75 is a 67 degree wide view, about the widest a traffic camera lens goes.
    static let lowest = Parameters(log(0.75), 0.02, -0.12, log(3))
    static let highest = Parameters(log(8), 1.2, 0.12, log(80))

    let parameters: Parameters
    private let focal, sinTilt, cosTilt, sinRoll, cosRoll, height, centerX, centerY: Double

    init(_ p: Parameters, width: Double, height imageHeight: Double) {
        parameters = p
        focal = exp(p[0]) * width
        (sinTilt, cosTilt, sinRoll, cosRoll) = (sin(p[1]), cos(p[1]), sin(p[2]), cos(p[2]))
        height = exp(p[3])
        (centerX, centerY) = (width / 2, imageHeight / 2)
    }

    /// Road position under a pixel. Pixels at or above the horizon land far away.
    func ground(_ u: Double, _ v: Double) -> SIMD2<Double> {
        let a = (u - centerX) / focal, b = (v - centerY) / focal
        let x = cosRoll * a - sinRoll * b, y = sinRoll * a + cosRoll * b
        let distance = height / max(sinTilt + y * cosTilt, 1e-3)
        return SIMD2(x * distance, (cosTilt - y * sinTilt) * distance)
    }

    /// Direction of travel on the road between two boxes, as a unit vector.
    func heading(from a: PixelBox, to b: PixelBox) -> SIMD2<Double> {
        let d = ground(b.midX, b.y2) - ground(a.midX, a.y2)
        let length = (d * d).sum().squareRoot()
        return length > 0 ? d / length : SIMD2(1, 0)
    }

    /// The image box of a car at a road position.
    func box(at p: SIMD2<Double>, heading h: SIMD2<Double>, car: CarShape) -> PixelBox {
        var box = PixelBox(x1: .infinity, y1: .infinity, x2: -.infinity, y2: -.infinity)
        for point in car.points {
            let x = p.x + point.x * h.x - point.y * h.y, y = p.y + point.x * h.y + point.y * h.x
            let dz = point.z - height
            let depth = max(y * cosTilt - dz * sinTilt, 0.5)
            let a = x / depth, b = (-y * sinTilt - dz * cosTilt) / depth
            let u = cosRoll * a + sinRoll * b, v = cosRoll * b - sinRoll * a
            box.x1 = min(box.x1, u); box.x2 = max(box.x2, u)
            box.y1 = min(box.y1, v); box.y2 = max(box.y2, v)
        }
        return PixelBox(x1: box.x1 * focal + centerX, y1: box.y1 * focal + centerY,
                        x2: box.x2 * focal + centerX, y2: box.y2 * focal + centerY)
    }

    /// The road position whose car sits at the box's bottom center, and that car's own box.
    func place(_ seen: PixelBox, heading: SIMD2<Double>, car: CarShape) -> (position: SIMD2<Double>, box: PixelBox) {
        var u = seen.midX, v = seen.y2 - 0.25 * seen.height
        var position = SIMD2<Double>.zero, got = seen
        for _ in 0..<4 {
            position = ground(u, v)
            got = box(at: position, heading: heading, car: car)
            u += min(max(seen.midX - got.midX, -50), 50)
            v += min(max(seen.y2 - got.y2, -50), 50)
        }
        return (position, got)
    }
}

/// The outline of a typical US passenger vehicle (cars, SUVs and pickups together), in meters.
/// Every speed scales with it. A plain cuboid won't do: a real roof is shorter than the car and set
/// back from both bumpers, and the road would come out too long. See prototypes/speed.
struct CarShape: Sendable {
    /// Forward, to the left, up.
    let points: [SIMD3<Double>]

    init(height: Double = 1.70) {
        let length = 4.8, width = 1.88
        var points: [SIMD3<Double>] = []
        for side in [-1.0, 1] {
            for end in [-1.0, 1] {
                points.append([0.30 * end, 0.48 * side, 0]) // tires
                for up in [0.12, 0.58] { // bumpers to beltline
                    points.append([0.50 * end, 0.33 * side, up])
                    points.append([0.44 * end, 0.50 * side, up])
                }
            }
            points.append([-0.33, 0.36 * side, 1]) // roof
            points.append([0.10, 0.36 * side, 1])
        }
        self.points = points.map { $0 * SIMD3(length, width, height) }
    }
}
