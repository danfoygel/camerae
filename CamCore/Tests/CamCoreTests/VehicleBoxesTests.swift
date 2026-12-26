import CoreGraphics
import Testing
@testable import CamCore

struct VehicleBoxesTests {
    /// Detector output for candidates given as (box, class, logit).
    private func output(_ items: [([Float], Int, Float)], classes: Int = 91) -> [VehicleBox] {
        var logits = [Float](repeating: -9, count: items.count * classes)
        for (i, item) in items.enumerated() { logits[i * classes + item.1] = item.2 }
        return VehicleBoxes.decode(boxes: items.flatMap(\.0), logits: logits, classes: classes)
    }

    private func box(_ x: CGFloat, _ score: Float) -> VehicleBox {
        VehicleBox(rect: CGRect(x: x, y: 0.5, width: 0.1, height: 0.1), score: score)
    }

    @Test func keepsOnlyVehicles() {
        let found = output([
            ([0.5, 0.5, 0.2, 0.1], 3, 2),   // car
            ([0.2, 0.2, 0.1, 0.1], 1, 5),   // person
            ([0.8, 0.8, 0.1, 0.1], 8, 3),   // truck
            ([0.8, 0.2, 0.1, 0.1], 3, -3),  // too unsure
        ])
        #expect(found.count == 2)
        #expect(abs(found[0].rect.midX - 0.8) < 1e-6) // most confident first
        #expect(abs(found[1].rect.minX - 0.4) < 1e-6)
        #expect(abs(found[1].rect.height - 0.1) < 1e-6)
    }

    @Test func tellsCarsFromBusesAndTrucks() {
        let found = output([
            ([0.2, 0.5, 0.1, 0.1], 3, 3),  // car
            ([0.5, 0.5, 0.1, 0.1], 6, 2),  // bus
            ([0.8, 0.5, 0.1, 0.1], 8, 1),  // truck
        ])
        #expect(found.map(\.isCar) == [true, false, false])
    }

    @Test func clipsToTheFrame() {
        let found = output([([0.0, 0.5, 0.2, 0.1], 3, 2)])
        #expect(found.first?.rect.minX == 0)
        #expect(abs((found.first?.rect.width ?? 0) - 0.1) < 1e-6)
    }

    @Test func ignoresOutputOfAnotherShape() {
        #expect(VehicleBoxes.decode(boxes: [0, 0, 1, 1], logits: [1, 2, 3], classes: 91).isEmpty)
        #expect(VehicleBoxes.decode(boxes: [0, 0, 1, 1], logits: [1, 2, 3], classes: 3).isEmpty)
    }

    @Test func unsureBoxesStayButDontAppear() {
        #expect(VehicleBoxes.shown([box(0.1, 0.3)], after: [], seconds: 0.1).isEmpty)
        #expect(VehicleBoxes.shown([box(0.12, 0.3)], after: [box(0.1, 0.8)], seconds: 0.1).count == 1)
        #expect(VehicleBoxes.shown([box(0.5, 0.3)], after: [box(0.1, 0.8)], seconds: 0.1).isEmpty)
    }

    @Test func showsOneBoxPerVehicle() {
        let found = output([
            ([0.51, 0.5, 0.1, 0.1], 8, 1), // the same car, taken for a truck
            ([0.5, 0.5, 0.1, 0.1], 3, 3),
            ([0.8, 0.5, 0.1, 0.1], 8, 2),
        ])
        #expect(found.map(\.isCar) == [true, false])
        #expect(abs(found[1].rect.midX - 0.8) < 1e-6)
    }

    /// A car moving left while it grows: its velocity's size and origin have different signs.
    @Test func boxesFollowTheirVehicle() {
        var shown: [VehicleBox] = []
        func rect(_ t: CGFloat) -> CGRect { CGRect(x: 0.6 - 0.4 * t, y: 0.3 + 0.2 * t, width: 0.1 + 0.05 * t, height: 0.1 - 0.02 * t) }
        for step in 0..<6 {
            shown = VehicleBoxes.shown([VehicleBox(rect: rect(CGFloat(step) * 0.1), score: 0.9)], after: shown, seconds: 0.1)
        }
        let guess = shown[0].rect(after: 0.2), real = rect(0.7)
        #expect(abs(guess.minX - real.minX) < 1e-6)
        #expect(abs(guess.minY - real.minY) < 1e-6)
        #expect(abs(guess.width - real.width) < 1e-6)
        #expect(abs(guess.height - real.height) < 1e-6)
    }

    @Test func neighboursKeepTheirOwnMotion() {
        let first = [box(0.1, 0.9), box(0.3, 0.8)]
        let second = VehicleBoxes.shown([box(0.32, 0.9), box(0.08, 0.8)], after: first, seconds: 0.1)
        #expect(abs(second[0].rect(after: 0.1).minX - 0.34) < 1e-6)
        #expect(abs(second[1].rect(after: 0.1).minX - 0.06) < 1e-6)
    }

    @Test func guessesStopAfterHalfASecond() {
        let moved = VehicleBoxes.shown([box(0.2, 0.9)], after: [box(0.15, 0.9)], seconds: 0.1)[0]
        #expect(moved.rect(after: 10) == moved.rect(after: 0.5))
    }

    /// Driving in from the left: the box grows, but the vehicle doesn't.
    @Test func vehiclesEnteringTheFrameKeepTheirSize() {
        func entering(_ right: CGFloat) -> VehicleBox {
            VehicleBox(rect: CGRect(x: 0, y: 0.5, width: right, height: 0.1), score: 0.9)
        }
        let first = VehicleBoxes.shown([entering(0.1)], after: [], seconds: 0)
        #expect(!first[0].isFollowed)
        let second = VehicleBoxes.shown([entering(0.14)], after: first, seconds: 0.1)
        #expect(second[0].isFollowed)
        let guess = second[0].rect(after: 0.1)
        #expect(abs(guess.maxX - 0.18) < 1e-6)
        #expect(abs(guess.width - 0.14) < 1e-6)
    }
}
