#if DEBUG
import Accelerate
import CamCore
import CoreML
import CoreVideo

/// Finds cars, buses and trucks in a video frame, on the device (VehicleDetector.mlpackage).
actor VehicleDetector {
    /// A frame nobody else writes to: the player hands out each pixel buffer once.
    struct Frame: @unchecked Sendable {
        let pixels: CVPixelBuffer // 32BGRA
    }

    private static let side = 384
    private let model: MLModel
    private let input: String
    private let boxes: String
    private let logits: String
    private let classes: Int
    private var small = [UInt8](repeating: 0, count: side * side * 4)

    init() async throws {
        guard let url = Bundle.main.url(forResource: "VehicleDetector", withExtension: "mlmodelc") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let configuration = MLModelConfiguration()
        #if targetEnvironment(simulator)
        configuration.computeUnits = .cpuOnly
        #else
        // Converted for the Neural Engine; the GPU can't compile the 8-bit weights.
        configuration.computeUnits = .cpuAndNeuralEngine
        #endif
        model = try await MLModel.load(contentsOf: url, configuration: configuration)
        // The converter names the outputs by number, so tell them apart by shape: 4 numbers a box.
        let outputs = model.modelDescription.outputDescriptionsByName
            .compactMapValues { $0.multiArrayConstraint?.shape.last?.intValue }
        guard let input = model.modelDescription.inputDescriptionsByName.keys.first,
              let boxes = outputs.first(where: { $0.value == 4 })?.key,
              let logits = outputs.first(where: { $0.value > 4 }) else { throw CocoaError(.fileReadCorruptFile) }
        self.input = input
        self.boxes = boxes
        self.logits = logits.key
        classes = logits.value
    }

    func vehicles(in frame: Frame) throws -> [VehicleBox] {
        let image = try MLMultiArray(prepare(frame.pixels))
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: [input: image]))
        guard let boxes = output.featureValue(for: boxes)?.multiArrayValue,
              let logits = output.featureValue(for: logits)?.multiArrayValue else { return [] }
        return VehicleBoxes.decode(boxes: MLShapedArray<Float>(converting: boxes).scalars,
                                   logits: MLShapedArray<Float>(converting: logits).scalars, classes: classes)
    }

    /// The last frame looked at as a small gray picture, `side` pixels wide and high.
    func picture(side: Int) -> [UInt8] {
        let step = Self.side / side
        return (0..<side * side).map { i in
            var sum = 0
            for y in 0..<step {
                for x in 0..<step { sum += Int(small[((i / side * step + y) * Self.side + i % side * step + x) * 4 + 1]) } // green
            }
            return UInt8(sum / (step * step))
        }
    }

    /// The whole frame squeezed to a square, as the model was trained: red, green and blue planes,
    /// normalized with ImageNet's means and deviations.
    private func prepare(_ pixels: CVPixelBuffer) throws -> MLShapedArray<Float> {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let side = Self.side
        var source = vImage_Buffer(data: CVPixelBufferGetBaseAddress(pixels),
                                   height: vImagePixelCount(CVPixelBufferGetHeight(pixels)),
                                   width: vImagePixelCount(CVPixelBufferGetWidth(pixels)),
                                   rowBytes: CVPixelBufferGetBytesPerRow(pixels))
        let status = small.withUnsafeMutableBytes { bytes in
            var target = vImage_Buffer(data: bytes.baseAddress, height: vImagePixelCount(side),
                                       width: vImagePixelCount(side), rowBytes: side * 4)
            return vImageScale_ARGB8888(&source, &target, nil, vImage_Flags(kvImageNoFlags))
        }
        guard status == kvImageNoError else { throw CocoaError(.fileReadCorruptFile) }
        let planes: [(offset: Int, mean: Float, deviation: Float)] = [(2, 0.485, 0.229), (1, 0.456, 0.224), (0, 0.406, 0.225)]
        return MLShapedArray(unsafeUninitializedShape: [1, 3, side, side]) { values, _ in
            for (plane, channel) in planes.enumerated() {
                for i in 0..<side * side {
                    (values.baseAddress! + plane * side * side + i)
                        .initialize(to: (Float(small[i * 4 + channel.offset]) / 255 - channel.mean) / channel.deviation)
                }
            }
        }
    }
}
#endif
