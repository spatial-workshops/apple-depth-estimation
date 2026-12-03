import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// A camera the user can pick.
struct CameraDevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let isBuiltIn: Bool
}

/// A frame size a camera offers.
struct CameraResolution: Identifiable, Hashable, Comparable, Sendable {
    let width: Int32
    let height: Int32

    var id: String { "\(width)x\(height)" }
    var title: String { "\(width) × \(height)" }
    var pixels: Int { Int(width) * Int(height) }

    static func < (lhs: CameraResolution, rhs: CameraResolution) -> Bool {
        (lhs.pixels, lhs.width) < (rhs.pixels, rhs.width)
    }

    init(width: Int32, height: Int32) {
        self.width = width
        self.height = height
    }

    init?(id: String) {
        let parts = id.split(separator: "x").compactMap { Int32($0) }
        guard parts.count == 2 else { return nil }
        self.init(width: parts[0], height: parts[1])
    }
}

enum CameraCatalog {
    /// The resolution the app asks for first.
    static let preferred = CameraResolution(width: 1920, height: 1080)

    static func devices() -> [CameraDevice] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video,
            position: .unspecified)
        return discovery.devices.map {
            CameraDevice(id: $0.uniqueID, name: $0.localizedName, isBuiltIn: $0.deviceType == .builtInWideAngleCamera)
        }
    }

    /// Every distinct frame size of `device`, largest first.
    static func resolutions(of deviceID: String) -> [CameraResolution] {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else { return [] }
        let sizes = Set(device.formats.map { format -> CameraResolution in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return CameraResolution(width: size.width, height: size.height)
        })
        return sizes.sorted(by: >)
    }

    /// 1920x1080 when the camera has it; otherwise the largest size that fits inside 1920x1080
    /// (16:9 first), otherwise the smallest size the camera has.
    static func defaultResolution(among list: [CameraResolution]) -> CameraResolution? {
        if list.contains(preferred) { return preferred }
        return fallbacks(after: preferred, among: list).first ?? list.min()
    }

    /// The sizes to try, in order, when `resolution` cannot be used.
    static func fallbacks(after resolution: CameraResolution, among list: [CameraResolution]) -> [CameraResolution] {
        let smaller = list.filter {
            $0 != resolution && $0.width <= resolution.width && $0.height <= resolution.height
        }
        func isWide(_ r: CameraResolution) -> Bool { abs(Double(r.width) / Double(r.height) - 16.0 / 9.0) < 0.02 }
        let wide = smaller.filter(isWide).sorted(by: >)
        let other = smaller.filter { !isWide($0) }.sorted(by: >)
        let larger = list.filter { $0 != resolution && !smaller.contains($0) }.sorted()
        return wide + other + larger
    }
}

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One camera frame, delivered on the capture queue.
struct CameraFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let time: Double
    /// The focal length in pixels of this frame, when the camera reports it (Apple's built-in cameras do).
    let reportedFocalPixels: Double?
    /// Changes whenever the camera or its format changes.
    let generation: Int
}

/// Owns the AVCaptureSession. Configuration runs on a private queue; frames arrive on another.
final class CameraSession: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let targetFrameRate = 30.0
    // Undocumented sample buffer attachment: Apple's built-in cameras set it to the focal length in pixels.
    private static let focalLengthKey = "CinematicFramingVirtualCameraFocalLength" as CFString

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "DepthCam.camera.session")
    private let frameQueue = DispatchQueue(label: "DepthCam.camera.frames", qos: .userInteractive)
    private var input: AVCaptureDeviceInput?
    private let lock = NSLock()
    private var generation = 0
    private var observers: [NSObjectProtocol] = []

    /// Called on the capture queue for every frame.
    var onFrame: (@Sendable (CameraFrame) -> Void)?
    /// Called on an arbitrary queue when the session reports a problem.
    var onMessage: (@Sendable (String) -> Void)?

    override init() {
        super.init()
        // Center Stage crops and pans, which would change the focal length under the model.
        AVCaptureDevice.centerStageControlMode = .app
        AVCaptureDevice.isCenterStageEnabled = false

        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        session.beginConfiguration()
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            self?.onMessage?("Camera error: \(error?.localizedDescription ?? "unknown")")
        })
        observers.append(center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil
        ) { [weak self] _ in
            self?.onMessage?("Camera interrupted")
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Switches to `deviceID` at `resolution`. `completion` gets a description such as
    /// "FaceTime HD Camera, 1920×1080 at 30 fps", or the error.
    func configure(
        deviceID: String, resolution: CameraResolution,
        completion: @escaping @Sendable (Result<String, Error>) -> Void
    ) {
        sessionQueue.async { [self] in
            do {
                guard let device = AVCaptureDevice(uniqueID: deviceID) else {
                    throw AppError("The camera is no longer connected.")
                }
                guard let (format, duration) = Self.bestFormat(of: device, resolution: resolution) else {
                    throw AppError("\(device.localizedName) has no \(resolution.title) format.")
                }
                if session.isRunning { session.stopRunning() }
                lock.withLock { generation += 1 }

                session.beginConfiguration()
                if let input { session.removeInput(input) }
                input = nil
                let newInput = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(newInput) else {
                    session.commitConfiguration()
                    throw AppError("Cannot attach \(device.localizedName) to the capture session.")
                }
                session.addInput(newInput)
                input = newInput
                try Self.apply(format: format, duration: duration, to: device)
                session.commitConfiguration()

                session.startRunning()
                // On macOS, startRunning can reset the format to the session preset's; set it again.
                try Self.apply(format: format, duration: duration, to: device)

                let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
                guard size.width == resolution.width, size.height == resolution.height else {
                    throw AppError("\(device.localizedName) did not accept \(resolution.title).")
                }
                let fps = 1 / max(device.activeVideoMinFrameDuration.seconds, 1e-3)
                completion(.success(String(format: "%@, %d × %d at %.0f fps", device.localizedName, size.width, size.height, fps)))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private static func apply(format: AVCaptureDevice.Format, duration: CMTime, to device: AVCaptureDevice) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = format
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
    }

    /// The format of `resolution` whose frame rate comes closest to 30 fps, and the frame duration to use.
    private static func bestFormat(
        of device: AVCaptureDevice, resolution: CameraResolution
    ) -> (AVCaptureDevice.Format, CMTime)? {
        var best: (format: AVCaptureDevice.Format, range: AVFrameRateRange, score: Double)?
        for format in device.formats {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard size.width == resolution.width, size.height == resolution.height else { continue }
            for range in format.videoSupportedFrameRateRanges {
                let score = abs(min(range.maxFrameRate, targetFrameRate) - targetFrameRate)
                if best == nil || score < best!.score { best = (format, range, score) }
            }
        }
        guard let found = best else { return nil }
        let wanted = CMTime(value: 1, timescale: CMTimeScale(targetFrameRate))
        let duration = CMTimeMaximum(found.range.minFrameDuration, CMTimeMinimum(wanted, found.range.maxFrameDuration))
        return (found.format, duration)
    }

    // MARK: AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let attachment = CMGetAttachment(sampleBuffer, key: Self.focalLengthKey, attachmentModeOut: nil)
        let focal = (attachment as? NSNumber)?.doubleValue ?? (attachment as? String).flatMap(Double.init)
        let frame = CameraFrame(
            pixelBuffer: pixelBuffer,
            time: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds,
            reportedFocalPixels: focal.flatMap { $0 > 0 ? $0 : nil },
            generation: lock.withLock { generation })
        onFrame?(frame)
    }
}
