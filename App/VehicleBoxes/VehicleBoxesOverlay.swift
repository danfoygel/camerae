#if DEBUG
import AVFoundation
import CamCore
import SwiftUI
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
    /// The video's frames per second, once known.
    @ObservationIgnored private var frameRate = 0.0

    /// Loaded once, the first time boxes are turned on.
    private static let detector = Task { try await VehicleDetector() }
    /// No more than about 15 frames a second: enough to follow cars, and easier on the battery.
    private static let interval: Duration = .milliseconds(66)

    /// From the boxes' frame to the one on screen. The clock runs on between frames; the picture doesn't.
    func secondsToFrame(at now: Double) -> Double {
        let seconds = now - time
        return frameRate > 0 ? (seconds * frameRate + 0.01).rounded(.down) / frameRate : seconds
    }

    /// Runs until cancelled.
    func watch(_ player: AVPlayer) async {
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
            boxes = []
        }
        while !Task.isCancelled, player.currentItem === item {
            let started = ContinuousClock.now
            let now = item.currentTime()
            var frameTime = CMTime.invalid
            if output.hasNewPixelBuffer(forItemTime: now),
               let pixels = output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: &frameTime) {
                do {
                    let found = try await detector.vehicles(in: .init(pixels: pixels))
                    guard !Task.isCancelled else { return }
                    videoSize = item.presentationSize
                    frameRate = Double(item.tracks.map(\.currentVideoFrameRate).max() ?? 0)
                    let seconds = (frameTime.isNumeric ? frameTime : now).seconds
                    // After a jump in the video, or a stall, the old boxes say nothing about these.
                    let gap = seconds - time
                    boxes = VehicleBoxes.shown(found, after: (0..<1).contains(gap) ? boxes : [], seconds: gap)
                    time = seconds
                    log.debug("\(found.count) candidates in \((ContinuousClock.now - started) / .milliseconds(1), format: .fixed(precision: 0)) ms, \(self.frameRate, format: .fixed(precision: 1)) fps")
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

/// Boxes around the vehicles in the video, which fills the view without cropping: yellow for cars,
/// cyan for buses and trucks.
struct VehicleBoxesOverlay: View {
    let player: AVPlayer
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
                // A new box would trail behind its vehicle until its motion is known.
                for box in watcher.boxes where box.isFollowed || ahead <= 0 {
                    let part = box.rect(after: ahead)
                    let rect = CGRect(x: video.minX + part.minX * video.width, y: video.minY + part.minY * video.height,
                                      width: part.width * video.width, height: part.height * video.height)
                    context.stroke(Path(roundedRect: rect, cornerRadius: 2), with: .color(box.isCar ? .yellow : .cyan), lineWidth: 1.5)
                }
            }
        }
        .overlay {
            if watcher.failed {
                Text("Vehicle boxes unavailable").font(.caption2).padding(6)
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 6))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task { await watcher.watch(player) }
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
    @AppStorage(VehicleBoxesSetting.key) private var isOn = false

    var body: some View {
        ZStack(alignment: .trailing) {
            if isOn { VehicleBoxesOverlay(player: player) }
            VehicleBoxesButton()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
    }
}
#endif
