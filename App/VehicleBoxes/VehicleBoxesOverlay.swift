#if DEBUG
import AVFoundation
import CamCore
import SwiftUI
import TrafficSpeed
import os

private let log = Logger(subsystem: "com.camerae.app", category: "vehicles")

/// Whether to box vehicles in live video. Remembered between launches; `-vehicleBoxes YES` turns it on.
enum VehicleBoxesSetting {
    static let key = "vehicleBoxes"
}

/// Watches the playing video and keeps the boxes for its latest frame.
@MainActor @Observable
final class VehicleWatcher {
    private(set) var boxes: [VehicleBox] = []
    /// Where in the video that frame was, in seconds.
    private(set) var time = 0.0
    /// The video's shape, once known.
    private(set) var videoSize = CGSize.zero
    private(set) var failed = false
    /// How fast each vehicle goes, in meters per second, by its box's id.
    private(set) var speeds: [Int: Double] = [:]
    /// Traffic speed each way, once enough cars have passed.
    private(set) var estimate: SpeedEstimate?
    /// Cars measured so far.
    private(set) var cars = 0
    /// The video's frames per second, once known.
    @ObservationIgnored private var frameRate = 0.0

    /// What's been measured in the video that's playing. Shared, so that turning the phone, which shows
    /// the same video in another view, doesn't start over.
    private final class Measured {
        weak var item: AVPlayerItem?
        let shape: Double
        let size: CGSize
        let meter: SpeedMeter
        var view = ViewWatch()
        var looked = -Double.infinity

        init(item: AVPlayerItem, shape: Double, size: CGSize) {
            (self.item, self.shape, self.size) = (item, shape, size)
            meter = SpeedMeter(width: size.width, height: size.height)
        }
    }

    private static var measured: Measured?

    /// The views watching now. A route's list stays in place under the full-screen camera, so there
    /// can be two of the same video. Only the one on top works.
    private static var watching: [(watcher: VehicleWatcher, isFullScreen: Bool)] = []

    private var isOnTop: Bool {
        (Self.watching.last { $0.isFullScreen } ?? Self.watching.last)?.watcher === self
    }

    /// Loaded once, the first time boxes are turned on.
    private static let detector = Task { try await VehicleDetector() }
    /// No more than about 15 frames a second: enough to follow cars, and easier on the battery.
    private static let interval: Duration = .milliseconds(66)

    /// Whether the speeds are little better than a guess.
    var isRough: Bool { estimate?.directions.allSatisfy { $0.confidence == .low } ?? true }

    /// From the boxes' frame to the one on screen. The clock runs on between frames; the picture doesn't.
    func secondsToFrame(at now: Double) -> Double {
        let seconds = now - time
        return frameRate > 0 ? (seconds * frameRate + 0.01).rounded(.down) / frameRate : seconds
    }

    /// Runs until cancelled.
    func watch(_ player: AVPlayer, isFullScreen: Bool) async {
        Self.watching.append((self, isFullScreen))
        defer { Self.watching.removeAll { $0.watcher === self } }
        let detector: VehicleDetector
        do {
            detector = try await Self.detector.value
        } catch {
            log.error("vehicle detector didn't load: \(error, privacy: .public)")
            failed = true
            return
        }
        guard !Task.isCancelled, let item = player.currentItem else { return }
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        item.add(output)
        defer {
            item.remove(output)
            (boxes, speeds, estimate, cars) = ([], [:], nil, 0)
        }
        if Self.measured?.item !== item { Self.measured = nil }
        while !Task.isCancelled, player.currentItem === item {
            let started = ContinuousClock.now
            guard isOnTop else {
                if !boxes.isEmpty { boxes = [] }
                try? await Task.sleep(for: .milliseconds(200))
                continue
            }
            let now = item.currentTime()
            var frameTime = CMTime.invalid
            if output.hasNewPixelBuffer(forItemTime: now),
               let pixels = output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: &frameTime) {
                do {
                    var found = try await detector.vehicles(in: .init(pixels: pixels))
                    guard !Task.isCancelled else { return }
                    guard isOnTop else { continue }
                    videoSize = item.presentationSize
                    frameRate = Double(item.tracks.map(\.currentVideoFrameRate).max() ?? 0)
                    let seconds = (frameTime.isNumeric ? frameTime : now).seconds
                    if videoSize.width > 0, videoSize.height > 0 {
                        // The stream's quality may change, but another shape is another picture.
                        let shape = videoSize.width / videoSize.height
                        let measured: Measured
                        if let last = Self.measured, last.item === item, abs(last.shape / shape - 1) < 0.01 {
                            measured = last
                        } else {
                            measured = Measured(item: item, shape: shape, size: videoSize)
                            Self.measured = measured
                        }
                        if !(0..<3).contains(seconds - measured.looked) {
                            measured.looked = seconds
                            if measured.view.hasMoved(await detector.picture(side: ViewWatch.side)) {
                                log.debug("the camera moved; measuring again")
                                await measured.meter.reset()
                            }
                        }
                        let reading = await measured.meter.add(found.map { Detection($0, in: measured.size) }, at: seconds)
                        guard !Task.isCancelled else { return }
                        for (i, id) in reading.ids.enumerated() { found[i].id = id }
                        (speeds, estimate, cars) = (reading.speeds, reading.estimate, reading.cars)
                    }
                    // After a jump in the video, or a stall, the old boxes say nothing about these.
                    let gap = seconds - time
                    boxes = VehicleBoxes.shown(found, after: (0..<1).contains(gap) ? boxes : [], seconds: gap)
                    time = seconds
                    log.debug("\(found.count) candidates in \((ContinuousClock.now - started) / .milliseconds(1), format: .fixed(precision: 0)) ms, \(self.cars) cars, full screen \(isFullScreen), \(self.frameRate, format: .fixed(precision: 1)) fps")
                } catch {
                    log.error("vehicle detection failed: \(error, privacy: .public)")
                    failed = true
                    return
                }
            }
            try? await Task.sleep(until: started + Self.interval)
        }
    }
}

private extension Detection {
    init(_ box: VehicleBox, in video: CGSize) {
        self.init(x: box.rect.minX, y: box.rect.minY, width: box.rect.width, height: box.rect.height,
                  videoWidth: video.width, videoHeight: video.height, score: Double(box.score), isCar: box.isCar)
    }
}

/// Boxes around the vehicles in the video, which fills the view without cropping: yellow for cars,
/// cyan for buses and trucks.
struct VehicleBoxesOverlay: View {
    let player: AVPlayer
    let isFullScreen: Bool
    @State private var watcher = VehicleWatcher()

    var body: some View {
        TimelineView(.animation) { timeline in
            // The date only makes this redraw with the screen; boxes go by the video's own clock.
            let _ = timeline.date
            let ahead = watcher.secondsToFrame(at: player.currentTime().seconds)
            Canvas { context, size in
                guard watcher.videoSize.width > 0, watcher.videoSize.height > 0 else { return }
                let video = AVMakeRect(aspectRatio: watcher.videoSize, insideRect: CGRect(origin: .zero, size: size))
                context.clip(to: Path(video))
                var taken: [CGRect] = []
                // A new box would trail behind its vehicle until its motion is known.
                for box in watcher.boxes.sorted(by: { $0.rect.maxY > $1.rect.maxY }) where box.isFollowed || ahead <= 0 {
                    let part = box.rect(after: ahead)
                    let rect = CGRect(x: video.minX + part.minX * video.width, y: video.minY + part.minY * video.height,
                                      width: part.width * video.width, height: part.height * video.height)
                    let color: Color = box.isCar ? .yellow : .cyan
                    context.stroke(Path(roundedRect: rect, cornerRadius: 2), with: .color(color), lineWidth: 1.5)
                    // The nearest vehicles come first: where labels would overlap, theirs win.
                    guard let id = box.id, let speed = watcher.speeds[id] else { continue }
                    let text = context.resolve(Text("~\(speed.milesPerHour)").font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(.black))
                    let textSize = text.measure(in: size)
                    let above = rect.minY - textSize.height - 1
                    let label = CGRect(x: min(max(rect.midX - textSize.width / 2 - 3, video.minX), video.maxX - textSize.width - 6),
                                       y: above > video.minY ? above : rect.maxY + 1, width: textSize.width + 6, height: textSize.height)
                    guard !taken.contains(where: { $0.intersects(label) }) else { continue }
                    taken.append(label)
                    context.fill(Path(roundedRect: label, cornerRadius: 3), with: .color(watcher.isRough ? .gray : color))
                    context.draw(text, in: label.insetBy(dx: 3, dy: 0))
                }
            }
        }
        .overlay {
            if !watcher.failed, watcher.videoSize.width > 0 {
                TrafficSpeedBadge(estimate: watcher.estimate, cars: watcher.cars)
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .aspectRatio(watcher.videoSize, contentMode: .fit)
            }
        }
        .overlay {
            if watcher.failed {
                Text("Vehicle boxes unavailable").font(.caption2).padding(6)
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 6))
            }
        }
        .allowsHitTesting(false)
        .task { await watcher.watch(player, isFullScreen: isFullScreen) }
    }
}

extension Double {
    /// From meters per second.
    var milesPerHour: Int { Int((self * 3_600 / 1_609.344).rounded()) }
}

/// Traffic speed and vehicles a minute each way, from the cars seen so far.
struct TrafficSpeedBadge: View {
    let estimate: SpeedEstimate?
    let cars: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let estimate, !estimate.directions.isEmpty {
                ForEach(estimate.directions, id: \.heading) { DirectionLine(direction: $0) }
            } else {
                Text(cars < SpeedEstimate.fewestCars ? "Measuring speed: \(cars) of \(SpeedEstimate.fewestCars) cars" : "Measuring speed…")
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.white)
        .padding(.horizontal, 7).padding(.vertical, 5)
        .background(.black.opacity(0.6), in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }

    private struct DirectionLine: View {
        let direction: SpeedEstimate.Direction

        var body: some View {
            let range = "\(direction.range.lowerBound.milesPerHour)–\(direction.range.upperBound.milesPerHour)"
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.caption2.weight(.bold)).accessibilityLabel(name)
                Text("~\(direction.speed.milesPerHour) mph\(direction.confidence == .low ? "?" : "")")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(direction.confidence == .low ? 0.6 : 1))
                Text(range).foregroundStyle(.white.opacity(0.85))
                Text("\(direction.cars) cars").foregroundStyle(.white.opacity(0.65))
                if let rate = direction.vehiclesPerMinute.map({ Int($0.rounded()) }) {
                    Text("~\(rate)/min").accessibilityLabel("About \(rate) vehicles a minute")
                }
                Circle().fill(color).frame(width: 6, height: 6).accessibilityLabel(confidence)
            }
        }

        private var symbol: String {
            switch direction.heading {
            case .away: "arrow.up"
            case .toward: "arrow.down"
            case .right: "arrow.right"
            case .left: "arrow.left"
            }
        }

        private var name: String {
            switch direction.heading {
            case .away: "Away from the camera"
            case .toward: "Toward the camera"
            case .right: "To the right"
            case .left: "To the left"
            }
        }

        private var color: Color {
            switch direction.confidence {
            case .high: .green
            case .medium: .yellow
            case .low: .gray
            }
        }

        private var confidence: String {
            switch direction.confidence {
            case .high: "High confidence"
            case .medium: "Medium confidence"
            case .low: "Low confidence"
            }
        }
    }
}

/// Turns the boxes on and off.
struct VehicleBoxesButton: View {
    @AppStorage(VehicleBoxesSetting.key) private var isOn = false

    var body: some View {
        Button { isOn.toggle() } label: {
            Image(systemName: isOn ? "car.fill" : "car")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(isOn ? .yellow : .white)
                .frame(width: 34, height: 34)
                .background(.black.opacity(0.55), in: .circle)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Vehicle boxes")
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

/// The boxes, when they're on, and their button over a playing video.
struct VehicleBoxesLayer: View {
    let player: AVPlayer
    let isFullScreen: Bool
    @AppStorage(VehicleBoxesSetting.key) private var isOn = false

    var body: some View {
        ZStack(alignment: .trailing) {
            if isOn { VehicleBoxesOverlay(player: player, isFullScreen: isFullScreen) }
            VehicleBoxesButton()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }
}
#endif
