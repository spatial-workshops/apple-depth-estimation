import CoreGraphics
import CoreML
import CoreVideo
import Foundation

/// A loaded Depth Pro 2 streaming model (from `python -m demo.export stream`), with its input buffers.
///
/// - Input `frame`: float16 (1, 3, H, W), RGB in [0, 1], the camera frame scaled to cover H×W and centre-cropped.
/// - Output `inverse_depth`: (1, H, W), inverse depth normalized by the focal length; 0 where infinitely far.
///   Depth in meters is `f_px / (W * inverse_depth)`, with `f_px` the focal length in pixels of the H×W frame.
/// - State: packages exported with a temporal window above 1 keep earlier frames in Core ML state.
///
/// Not thread-safe: use it from one queue.
final class DepthEngine {
    let width: Int
    let height: Int
    let window: Int
    let preset: String
    let function: String?
    let modelName: String

    /// The cropped and resized camera frame, BGRA at the model's size: what the model and body tracking see.
    let inputBuffer: CVPixelBuffer
    let inputArray: MLMultiArray

    private let model: MLModel
    private let features: MLFeatureProvider
    private let usesState: Bool
    private var state: MLState?

    var label: String {
        var text = "\(preset) · \(width)×\(height)"
        if window > 1 { text += " · window \(window)" }
        return text
    }

    init(model: MLModel, modelName: String, function: String?) throws {
        let description = model.modelDescription
        guard let shape = description.inputDescriptionsByName["frame"]?.multiArrayConstraint?.shape, shape.count == 4
        else { throw AppError("\(modelName) has no input “frame” of shape (1, 3, H, W); it is not a Depth Pro 2 stream package.") }
        guard description.outputDescriptionsByName["inverse_depth"] != nil else {
            throw AppError("\(modelName) has no output “inverse_depth”; it is not a Depth Pro 2 stream package.")
        }
        self.model = model
        self.modelName = modelName
        self.function = function
        height = shape[2].intValue
        width = shape[3].intValue

        let metadata = description.metadata[.creatorDefinedKey] as? [String: String] ?? [:]
        usesState = !description.stateDescriptionsByName.isEmpty
        window = metadata["demo.window"].flatMap(Int.init) ?? (usesState ? 0 : 1)
        preset = metadata["demo.preset"] ?? modelName.replacingOccurrences(of: ".mlpackage", with: "")

        inputBuffer = try makeBGRABuffer(width: width, height: height)
        inputArray = try MLMultiArray(shape: [1, 3, height, width].map { NSNumber(value: $0) }, dataType: .float16)
        features = try MLDictionaryFeatureProvider(dictionary: ["frame": MLFeatureValue(multiArray: inputArray)])
        reset()
    }

    /// Forgets earlier frames, as for a new camera.
    func reset() {
        state = usesState ? model.makeState() : nil
    }

    /// Runs the model on `inputArray`, returning the inverse depth.
    func predict() throws -> DepthMap {
        let output: MLFeatureProvider
        if let state {
            output = try model.prediction(from: features, using: state)
        } else {
            output = try model.prediction(from: features)
        }
        guard let inverse = output.featureValue(for: "inverse_depth")?.multiArrayValue else {
            throw AppError("The model returned no inverse_depth.")
        }
        return DepthMap(inverseDepth: inverse, width: width, height: height)
    }
}

/// Inverse depth at the model's resolution, and the scale that turns it into meters.
struct DepthMap: Sendable {
    let width: Int
    let height: Int
    /// Row-major, `width * height` values; 0 is infinitely far.
    var inverse: [Float]
    /// Meters = scale / inverse. Set once the focal length is known.
    var scale: Double = 0

    init(width: Int, height: Int, inverse: [Float]) {
        self.width = width
        self.height = height
        self.inverse = inverse
    }

    init(inverseDepth array: MLMultiArray, width: Int, height: Int) {
        self.width = width
        self.height = height
        var values = [Float](repeating: 0, count: width * height)
        let shape = array.shape.map(\.intValue)
        let (rows, columns) = (min(height, shape[shape.count - 2]), min(width, shape[shape.count - 1]))
        values.withUnsafeMutableBufferPointer { out in
            // Unlike withUnsafeMutableBytes, MLMultiArray.withUnsafeBytes passes no strides.
            let strides = array.strides.map(\.intValue)
            array.withUnsafeBytes { raw in
                let rowStride = strides[strides.count - 2]
                let columnStride = strides[strides.count - 1]
                switch array.dataType {
                case .float16:
                    let p = raw.baseAddress!.assumingMemoryBound(to: Float16.self)
                    for y in 0..<rows {
                        for x in 0..<columns { out[y * width + x] = Float(p[y * rowStride + x * columnStride]) }
                    }
                case .float32:
                    let p = raw.baseAddress!.assumingMemoryBound(to: Float.self)
                    for y in 0..<rows {
                        for x in 0..<columns { out[y * width + x] = p[y * rowStride + x * columnStride] }
                    }
                default:
                    for y in 0..<rows {
                        for x in 0..<columns {
                            out[y * width + x] = array[[0, y, x].map { NSNumber(value: $0) }].floatValue
                        }
                    }
                }
            }
        }
        inverse = values
    }

    /// Depth in meters at normalized `point` (origin top-left), the median of a small neighbourhood.
    func meters(at point: CGPoint, radius: Int = 2) -> Double? {
        guard scale > 0 else { return nil }
        let cx = Int((point.x * Double(width)).rounded(.down))
        let cy = Int((point.y * Double(height)).rounded(.down))
        guard cx >= 0, cy >= 0, cx < width, cy < height else { return nil }
        var samples: [Float] = []
        for y in max(0, cy - radius)...min(height - 1, cy + radius) {
            for x in max(0, cx - radius)...min(width - 1, cx + radius) {
                let v = inverse[y * width + x]
                if v.isFinite && v > 0 { samples.append(v) }
            }
        }
        guard !samples.isEmpty else { return .infinity }
        samples.sort()
        return scale / Double(samples[samples.count / 2])
    }

    /// The 5th to 95th percentile of the depth in meters, from a subsample.
    func percentileRange(low: Double = 0.05, high: Double = 0.95, step: Int = 4) -> ClosedRange<Double>? {
        guard scale > 0 else { return nil }
        var meters: [Double] = []
        meters.reserveCapacity((width / step + 1) * (height / step + 1))
        for y in stride(from: 0, to: height, by: step) {
            for x in stride(from: 0, to: width, by: step) {
                let v = inverse[y * width + x]
                if v.isFinite && v > 0 { meters.append(scale / Double(v)) }
            }
        }
        guard meters.count > 16 else { return nil }
        meters.sort()
        let last = Double(meters.count - 1)
        let lower = meters[Int(low * last)]
        let upper = meters[Int(high * last)]
        return lower < upper ? lower...upper : lower...(lower * 1.01 + 0.01)
    }
}

/// Smooths the auto depth range over time, in log space.
struct DepthRangeSmoother {
    private static let timeConstant = 0.5
    private var smoothed: SIMD2<Double>?
    private var time = 0.0

    var range: ClosedRange<Double>? { smoothed.map { exp($0.x)...exp($0.y) } }

    mutating func reset() { smoothed = nil }

    mutating func update(with measured: ClosedRange<Double>, at now: Double) {
        let target = SIMD2(log(max(measured.lowerBound, 1e-3)), log(max(measured.upperBound, 1e-3)))
        let previous = smoothed ?? target
        let step = min(max(0, now - time), 0.1)
        let weight = smoothed == nil ? 1 : 1 - exp(-step / Self.timeConstant)
        smoothed = previous + weight * (target - previous)
        time = now
    }
}
