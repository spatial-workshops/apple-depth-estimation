import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import QuartzCore

enum FocalMode: String, CaseIterable, Identifiable, Sendable {
    case automatic = "Automatic"
    case manual = "Manual"
    var id: String { rawValue }
}

enum FocalSource: String, Sendable {
    case camera = "reported by the camera"
    case estimated = "estimated by the field-of-view model"
    case estimating = "assumed while estimating"
    case manual = "set manually"
    case assumed = "assumed (no report, no field-of-view model)"
}

/// What the UI controls in the pipeline.
struct PipelineSettings: Sendable {
    var bodyTracking = true
    var autoRange = true
    var nearMeters = 0.3
    var farMeters = 6.0
    var focalMode = FocalMode.automatic
    /// Horizontal field of view used for manual mode, and assumed in automatic mode when nothing better is known.
    var horizontalFOV = 70.0
}

/// One processed frame, for the UI.
struct FrameResult: @unchecked Sendable {
    let camera: CGImage?
    let depthImage: CGImage?
    let depth: DepthMap?
    let bodies: [BodyPose]
    let range: ClosedRange<Double>?
    let focalPixels: Double?
    let focalSource: FocalSource?
    let fovProgress: (done: Int, total: Int)?
    let inferenceSeconds: Double
    let totalSeconds: Double
    let cameraSize: CGSize
    let error: String?
}

/// Runs the depth model, the field-of-view model and body tracking on camera frames, one at a time on its own
/// queue, dropping frames that arrive while it is busy.
final class DepthPipeline: @unchecked Sendable {
    private let queue = DispatchQueue(label: "DepthCam.pipeline", qos: .userInitiated)
    private let lock = NSLock()
    private var busy = false
    private var settings = PipelineSettings()

    // Confined to `queue`.
    private var engine: DepthEngine?
    private var fieldOfView: FieldOfViewEstimator?
    private var generation = -1
    private let preparer = ImagePreparer()
    private let colorizer = DepthColorizer()
    private let tracker = BodyTracker()
    private var smoother = DepthRangeSmoother()

    /// Called on the pipeline queue.
    var onResult: (@Sendable (FrameResult) -> Void)?

    func update(settings newValue: PipelineSettings) {
        lock.withLock { settings = newValue }
    }

    /// Replaces the depth model; nil releases it.
    func setEngine(_ newEngine: DepthEngine?) {
        queue.async { [self] in
            engine = newEngine
            smoother.reset()
        }
    }

    /// Waits until the pipeline has released its model, so that a new one can be loaded in its memory.
    func releaseEngine() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                engine = nil
                continuation.resume()
            }
        }
    }

    func setFieldOfView(_ estimator: FieldOfViewEstimator?) {
        queue.async { [self] in fieldOfView = estimator }
    }

    /// Starts over: new temporal state, new focal length estimate, new depth range.
    func resetStream() {
        queue.async { [self] in
            engine?.reset()
            fieldOfView?.reset()
            smoother.reset()
        }
    }

    func submit(_ frame: CameraFrame) {
        let accepted = lock.withLock { () -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard accepted else { return }
        queue.async { [self] in
            defer { lock.withLock { busy = false } }
            autoreleasepool { process(frame) }
        }
    }

    private func process(_ frame: CameraFrame) {
        let start = CACurrentMediaTime()
        let settings = lock.withLock { self.settings }
        if frame.generation != generation {
            generation = frame.generation
            engine?.reset()
            fieldOfView?.reset()
            smoother.reset()
        }
        let pixelBuffer = frame.pixelBuffer
        let (cameraWidth, cameraHeight) = (CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer))
        let cameraSize = CGSize(width: cameraWidth, height: cameraHeight)

        guard let engine else {
            // No model yet: show the camera on its own.
            let bodies = settings.bodyTracking ? tracker.detect(in: pixelBuffer, depth: nil) : []
            onResult?(FrameResult(
                camera: preparer.cgImage(of: pixelBuffer), depthImage: nil, depth: nil, bodies: bodies, range: nil,
                focalPixels: nil, focalSource: nil, fovProgress: nil, inferenceSeconds: 0,
                totalSeconds: CACurrentMediaTime() - start, cameraSize: cameraSize, error: nil))
            return
        }

        // Crop the camera frame to the model's aspect ratio and scale it to the model's size.
        let crop = ImagePreparer.centerCrop(
            width: cameraWidth, height: cameraHeight, aspect: Double(engine.width) / Double(engine.height))
        preparer.render(CIImage(cvPixelBuffer: pixelBuffer), crop: crop, into: engine.inputBuffer)
        preparer.fillPlanar(from: engine.inputBuffer, into: engine.inputArray)

        let inferenceStart = CACurrentMediaTime()
        var depth: DepthMap
        do {
            depth = try engine.predict()
        } catch {
            onResult?(FrameResult(
                camera: preparer.cgImage(of: engine.inputBuffer), depthImage: nil, depth: nil, bodies: [], range: nil,
                focalPixels: nil, focalSource: nil, fovProgress: nil, inferenceSeconds: 0,
                totalSeconds: CACurrentMediaTime() - start, cameraSize: cameraSize,
                error: "Prediction failed: \(error.localizedDescription)"))
            return
        }
        let inferenceSeconds = CACurrentMediaTime() - inferenceStart

        // Focal length in pixels of the camera frame, then of the model's frame (cropping keeps it, scaling scales it).
        let (focalPixels, focalSource) = focalLength(of: frame, width: cameraWidth, height: cameraHeight, settings: settings)
        let modelFocal = focalPixels * Double(engine.width) / crop.width
        depth.scale = modelFocal / Double(engine.width)

        let range: ClosedRange<Double>?
        if settings.autoRange {
            if let measured = depth.percentileRange() { smoother.update(with: measured, at: start) }
            range = smoother.range
        } else {
            range = settings.nearMeters...max(settings.farMeters, settings.nearMeters + 0.01)
        }
        let depthImage = range.flatMap { colorizer.image(of: depth, range: $0) }
        let bodies = settings.bodyTracking ? tracker.detect(in: engine.inputBuffer, depth: depth) : []

        onResult?(FrameResult(
            camera: preparer.cgImage(of: engine.inputBuffer), depthImage: depthImage, depth: depth, bodies: bodies,
            range: range, focalPixels: focalPixels, focalSource: focalSource,
            fovProgress: fieldOfView.map { $0.progress }, inferenceSeconds: inferenceSeconds,
            totalSeconds: CACurrentMediaTime() - start, cameraSize: cameraSize, error: nil))
    }

    private func focalLength(
        of frame: CameraFrame, width: Int, height: Int, settings: PipelineSettings
    ) -> (Double, FocalSource) {
        let fromFOV = 0.5 * Double(width) / tan(settings.horizontalFOV * .pi / 360)
        if settings.focalMode == .manual { return (fromFOV, .manual) }
        if let reported = frame.reportedFocalPixels { return (reported, .camera) }
        if let fieldOfView {
            if let estimated = fieldOfView.focalPixels(width: width, height: height) { return (estimated, .estimated) }
            fieldOfView.addSample(frame.pixelBuffer, preparer: preparer)
            if let estimated = fieldOfView.focalPixels(width: width, height: height) { return (estimated, .estimated) }
            return (fromFOV, .estimating)
        }
        return (fromFOV, .assumed)
    }
}
