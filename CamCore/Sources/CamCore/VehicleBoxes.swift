import CoreGraphics
import Foundation

/// A vehicle found in a video frame. The rectangle is in fractions of the frame, from its top left.
public struct VehicleBox: Equatable, Sendable {
    public var rect: CGRect
    public var score: Float
    /// A car, rather than a bus or a truck, as this frame has it: a followed box doesn't keep an earlier call.
    public var isCar: Bool
    /// Which vehicle this is, when something follows them.
    public var id: Int?
    /// Whether the frame before had it too, so its motion is known.
    public internal(set) var isFollowed = false
    /// How fast the box's origin moves and its size grows, per second.
    var velocity = CGRect.zero

    public init(rect: CGRect, score: Float, isCar: Bool = true) {
        self.rect = rect
        self.score = score
        self.isCar = isCar
    }

    /// Where the box should be this many seconds after its frame, if the vehicle keeps going. Finding
    /// vehicles takes a moment, and the video has moved on by the time it's done.
    public func rect(after seconds: Double) -> CGRect {
        let t = CGFloat(min(max(seconds, 0), 0.5)) // a longer guess would drift off
        return CGRect(x: rect.minX + velocity.origin.x * t, y: rect.minY + velocity.origin.y * t,
                      width: max(rect.width + velocity.size.width * t, 0), height: max(rect.height + velocity.size.height * t, 0))
    }
}

/// Turns the vehicle detector's raw output into boxes worth drawing.
public enum VehicleBoxes {
    /// COCO's ids for car, bus and truck, as the detector numbers its classes.
    static let vehicleClasses = [3, 6, 8]
    static let carClass = 3
    /// A new box needs this much confidence...
    static let appears: Float = 0.4
    /// ...and one already on screen keeps showing down to this, so boxes don't flicker.
    static let stays: Float = 0.25

    /// `boxes` holds center x, center y, width and height per candidate, in fractions of the frame;
    /// `logits` holds `classes` values per candidate. One box per vehicle, the most confident first.
    public static func decode(boxes: [Float], logits: [Float], classes: Int) -> [VehicleBox] {
        guard classes > vehicleClasses.max()!, boxes.count / 4 == logits.count / classes else { return [] }
        var found: [VehicleBox] = []
        for i in 0..<boxes.count / 4 {
            let best = vehicleClasses.max { logits[i * classes + $0] < logits[i * classes + $1] }!
            let logit = logits[i * classes + best]
            let score = 1 / (1 + exp(-logit))
            guard score >= stays else { continue }
            let (x, y, w, h) = (boxes[i * 4], boxes[i * 4 + 1], boxes[i * 4 + 2], boxes[i * 4 + 3])
            let rect = CGRect(x: CGFloat(x - w / 2), y: CGFloat(y - h / 2), width: CGFloat(w), height: CGFloat(h))
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            if !rect.isEmpty { found.append(VehicleBox(rect: rect, score: score, isCar: best == carClass)) }
        }
        var kept: [VehicleBox] = []
        for box in found.sorted(by: { $0.score > $1.score }) where !kept.contains(where: { overlap($0.rect, box.rect) > 0.6 }) {
            kept.append(box)
        }
        return kept
    }

    /// The boxes to show, from one per vehicle: unsure ones only where `previous`, `seconds` earlier,
    /// already had one. Each learns how it moves from the box it had before.
    public static func shown(_ found: [VehicleBox], after previous: [VehicleBox], seconds: Double) -> [VehicleBox] {
        var kept: [VehicleBox] = []
        var earlier = previous
        for var box in found {
            let match = earlier.indices
                .map { (index: $0, distance: distance(from: earlier[$0].rect(after: seconds), to: box.rect)) }
                .filter { $0.distance < 1 }
                .min { $0.distance < $1.distance }?.index
            guard box.score >= appears || match != nil else { continue }
            if let match {
                let old = earlier.remove(at: match)
                box.isFollowed = true
                if seconds > 0 { box.velocity = velocity(from: old, to: box, seconds: seconds) }
            }
            kept.append(box)
        }
        return kept
    }

    /// Averaged with the last one, since boxes jitter a little from frame to frame.
    private static func velocity(from old: VehicleBox, to new: VehicleBox, seconds: Double) -> CGRect {
        let x = change(from: old.rect.minX...old.rect.maxX, to: new.rect.minX...new.rect.maxX)
        let y = change(from: old.rect.minY...old.rect.maxY, to: new.rect.minY...new.rect.maxY)
        let t = CGFloat(seconds), blend: CGFloat = old.velocity == .zero ? 1 : 0.5
        func mix(_ change: CGFloat, _ before: CGFloat) -> CGFloat { change / t * blend + before * (1 - blend) }
        return CGRect(x: mix(x.start, old.velocity.origin.x), y: mix(y.start, old.velocity.origin.y),
                      width: mix(x.length, old.velocity.size.width), height: mix(y.length, old.velocity.size.height))
    }

    /// How a box's start and length changed along one side of the frame. A vehicle cut off by the
    /// frame's edge seems to grow or shrink there, so only its other end says how it moves.
    private static func change(from old: ClosedRange<CGFloat>, to new: ClosedRange<CGFloat>) -> (start: CGFloat, length: CGFloat) {
        let edge: CGFloat = 0.005
        if min(old.lowerBound, new.lowerBound) < edge { return (new.upperBound - old.upperBound, 0) }
        if max(old.upperBound, new.upperBound) > 1 - edge { return (new.lowerBound - old.lowerBound, 0) }
        let start = new.lowerBound - old.lowerBound
        return (start, new.upperBound - old.upperBound - start)
    }

    /// Between the boxes' centers, in box sizes; infinite when they're too different in size to be one vehicle.
    private static func distance(from a: CGRect, to b: CGRect) -> CGFloat {
        guard a.width > 0, a.height > 0, max(a.width / b.width, b.width / a.width) < 1.6,
              max(a.height / b.height, b.height / a.height) < 1.6 else { return .infinity }
        return hypot((a.midX - b.midX) / max(a.width, b.width), (a.midY - b.midY) / max(a.height, b.height))
    }

    /// Shared area over combined area.
    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let shared = a.intersection(b)
        guard !shared.isEmpty else { return 0 }
        let area = shared.width * shared.height
        return area / (a.width * a.height + b.width * b.height - area)
    }
}
