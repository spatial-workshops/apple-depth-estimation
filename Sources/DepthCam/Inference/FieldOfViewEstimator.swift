import CoreImage
import CoreML
import CoreVideo
import Foundation

/// The Depth Pro 2 field-of-view package (`python -m demo.export fov`, e.g. depthpro2-fov_512x896.mlpackage).
///
/// Input `frame`: float16 (1, 3, H, W), the camera frame's centred 16:9 crop resized to H×W, RGB in [0, 1].
/// Output `fov`: (1, 2), horizontal and vertical field of view in degrees of that crop.
/// Not thread-safe: use it from one queue.
final class FieldOfViewEstimator {
    static let sampleCount = 8

    private let model: MLModel
    private let buffer: CVPixelBuffer
    private let array: MLMultiArray
    private let features: MLFeatureProvider
    private var samples: [Double] = []
    /// The vertical field of view in degrees, once enough frames are in.
    private(set) var verticalDegrees: Double?

    var progress: (done: Int, total: Int) { (samples.count, Self.sampleCount) }

    init(model: MLModel) throws {
        guard let shape = model.modelDescription.inputDescriptionsByName["frame"]?.multiArrayConstraint?.shape,
              shape.count == 4
        else { throw AppError("The field-of-view package has no input “frame” of shape (1, 3, H, W).") }
        guard model.modelDescription.outputDescriptionsByName["fov"] != nil else {
            throw AppError("The field-of-view package has no output “fov”.")
        }
        self.model = model
        let (height, width) = (shape[2].intValue, shape[3].intValue)
        buffer = try makeBGRABuffer(width: width, height: height)
        array = try MLMultiArray(shape: [1, 3, height, width].map { NSNumber(value: $0) }, dataType: .float16)
        features = try MLDictionaryFeatureProvider(dictionary: ["frame": MLFeatureValue(multiArray: array)])
    }

    func reset() {
        samples = []
        verticalDegrees = nil
    }

    /// Adds `frame` (BGRA) to the estimate, unless it is black or the estimate is complete.
    func addSample(_ frame: CVPixelBuffer, preparer: ImagePreparer) {
        guard verticalDegrees == nil, !ImagePreparer.isNearlyBlack(frame) else { return }
        let (width, height) = (CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame))
        let crop = ImagePreparer.centerCrop(width: width, height: height, aspect: 16.0 / 9.0)
        preparer.render(CIImage(cvPixelBuffer: frame), crop: crop, into: buffer)
        preparer.fillPlanar(from: buffer, into: array)
        guard let output = try? model.prediction(from: features),
              let fov = output.featureValue(for: "fov")?.multiArrayValue, fov.count == 2
        else { return }
        let vertical = fov[1].doubleValue
        guard vertical.isFinite, vertical > 1, vertical < 179 else { return }
        samples.append(vertical)
        if samples.count >= Self.sampleCount {
            verticalDegrees = samples.sorted()[(samples.count - 1) / 2]
        }
    }

    /// The focal length in pixels of a `width` × `height` frame, from the estimated field of view of its 16:9 crop.
    func focalPixels(width: Int, height: Int) -> Double? {
        guard let verticalDegrees else { return nil }
        let cropHeight = Double(min(height, width * 9 / 16))
        return 0.5 * cropHeight / tan(verticalDegrees * .pi / 360)
    }
}
