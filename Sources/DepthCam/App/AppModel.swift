import AVFoundation
import CoreML
import Foundation
import Observation
import QuartzCore

enum ViewMode: String, CaseIterable, Identifiable {
    case sideBySide = "Side by Side"
    case depth = "Depth"
    case camera = "Camera"
    case blend = "Blend"
    var id: String { rawValue }
}

/// The app's state: cameras, models, settings and the latest processed frame.
@MainActor
@Observable
final class AppModel {
    let library = ModelLibrary()

    // Camera
    private(set) var cameras: [CameraDevice] = []
    private(set) var selectedCameraID: String?
    private(set) var resolutions: [CameraResolution] = []
    private(set) var selectedResolution: CameraResolution?
    private(set) var cameraSummary = ""
    private(set) var cameraError: String?

    // Model
    private(set) var selectedModelID: String?
    private(set) var functions: [ModelFunction] = []
    private(set) var selectedFunction: String?
    private(set) var computeChoice: ComputeChoice
    private(set) var modelStatus = "No model selected"
    private(set) var isLoadingModel = false
    private(set) var fieldOfViewStatus = "No field-of-view model installed"

    // Display and processing settings
    var viewMode: ViewMode { didSet { defaults.set(viewMode.rawValue, forKey: "viewMode") } }
    var mirror: Bool { didSet { defaults.set(mirror, forKey: "mirror") } }
    var blendOpacity = 0.6
    var showSkeleton: Bool { didSet { defaults.set(showSkeleton, forKey: "showSkeleton") } }
    var bodyTracking: Bool { didSet { defaults.set(bodyTracking, forKey: "bodyTracking"); pushSettings() } }
    var autoRange: Bool { didSet { pushSettings() } }
    var nearMeters: Double { didSet { pushSettings() } }
    var farMeters: Double { didSet { pushSettings() } }
    var focalMode: FocalMode { didSet { defaults.set(focalMode.rawValue, forKey: "focalMode"); pushSettings() } }
    var horizontalFOV: Double { didSet { defaults.set(horizontalFOV, forKey: "horizontalFOV"); pushSettings() } }

    // Output
    private(set) var latest: FrameResult?
    private(set) var framesPerSecond = 0.0
    var probe: CGPoint?

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let camera = CameraSession()
    @ObservationIgnored private let pipeline = DepthPipeline()
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var lastFrameTime: Double?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var fallbackQueue: [CameraResolution] = []
    @ObservationIgnored private var deviceObservers: [NSObjectProtocol] = []

    init() {
        let defaults = UserDefaults.standard
        computeChoice = defaults.string(forKey: "computeUnits").flatMap(ComputeChoice.init(rawValue:)) ?? .gpu
        viewMode = defaults.string(forKey: "viewMode").flatMap(ViewMode.init(rawValue:)) ?? .sideBySide
        mirror = defaults.object(forKey: "mirror") as? Bool ?? true
        showSkeleton = defaults.object(forKey: "showSkeleton") as? Bool ?? true
        bodyTracking = defaults.object(forKey: "bodyTracking") as? Bool ?? true
        autoRange = true
        nearMeters = 0.3
        farMeters = 6
        focalMode = defaults.string(forKey: "focalMode").flatMap(FocalMode.init(rawValue:)) ?? .automatic
        horizontalFOV = defaults.object(forKey: "horizontalFOV") as? Double ?? 70
        pushSettings()
    }

    private func pushSettings() {
        pipeline.update(settings: PipelineSettings(
            bodyTracking: bodyTracking, autoRange: autoRange, nearMeters: nearMeters, farMeters: farMeters,
            focalMode: focalMode, horizontalFOV: horizontalFOV))
    }

    // MARK: Start

    func start() async {
        guard !started else { return }
        started = true

        library.onInstalledChanged = { [weak self] in self?.installedModelsChanged() }
        library.scanInstalled()
        Task { await library.refreshRemote() }

        pipeline.onResult = { [weak self] result in
            Task { @MainActor [weak self] in self?.receive(result) }
        }
        let pipeline = pipeline
        camera.onFrame = { frame in pipeline.submit(frame) }
        camera.onMessage = { [weak self] message in
            Task { @MainActor [weak self] in self?.cameraError = message }
        }

        Task { await loadFieldOfView() }
        if let saved = defaults.string(forKey: "model"), library.depthModels.contains(where: { $0.id == saved }) {
            selectModel(saved)
        } else if let first = library.depthModels.first {
            selectModel(first.id)
        } else {
            selectModel(nil)
        }

        let granted = await AVCaptureDevice.requestAccess(for: .video)
        guard granted else {
            cameraError = "Camera access is denied. Allow it in System Settings › Privacy & Security › Camera, then relaunch."
            return
        }
        refreshCameras()
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            deviceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshCameras() }
            })
        }
    }

    // MARK: Cameras

    func refreshCameras() {
        cameras = CameraCatalog.devices()
        if let selectedCameraID, cameras.contains(where: { $0.id == selectedCameraID }) { return }
        let saved = defaults.string(forKey: "camera")
        let pick = cameras.first { $0.id == saved } ?? cameras.first { $0.isBuiltIn } ?? cameras.first
        if let pick {
            selectCamera(pick.id)
        } else {
            selectedCameraID = nil
            cameraSummary = ""
            cameraError = "No camera found."
            camera.stop()
        }
    }

    func selectCamera(_ id: String?) {
        guard let id else { return }
        selectedCameraID = id
        defaults.set(id, forKey: "camera")
        resolutions = CameraCatalog.resolutions(of: id)
        let saved = defaults.string(forKey: "resolution.\(id)").flatMap(CameraResolution.init(id:))
        let candidate = saved.flatMap { s in resolutions.first { $0 == s } }
            ?? CameraCatalog.defaultResolution(among: resolutions)
        guard let resolution = candidate else {
            cameraError = "This camera reports no video formats."
            return
        }
        startCamera(at: resolution, remember: false)
    }

    func selectResolution(_ resolution: CameraResolution?) {
        guard let resolution else { return }
        startCamera(at: resolution, remember: true)
    }

    private func startCamera(at resolution: CameraResolution, remember: Bool) {
        guard let id = selectedCameraID else { return }
        fallbackQueue = CameraCatalog.fallbacks(after: resolution, among: resolutions)
        if remember { defaults.set(resolution.id, forKey: "resolution.\(id)") }
        configure(id: id, resolution: resolution)
    }

    private func configure(id: String, resolution: CameraResolution) {
        selectedResolution = resolution
        cameraError = nil
        cameraSummary = "Starting \(resolution.title)…"
        latest = nil
        lastFrameTime = nil
        camera.configure(deviceID: id, resolution: resolution) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.selectedCameraID == id else { return }
                switch result {
                case .success(let summary):
                    self.cameraSummary = summary
                case .failure(let error):
                    // Fall back to the next size the camera offers.
                    if !self.fallbackQueue.isEmpty {
                        let next = self.fallbackQueue.removeFirst()
                        self.configure(id: id, resolution: next)
                        self.cameraError = "\(resolution.title) failed (\(error.localizedDescription)); using \(next.title)."
                    } else {
                        self.cameraSummary = ""
                        self.cameraError = error.localizedDescription
                    }
                }
            }
        }
    }

    // MARK: Models

    var selectedModel: InstalledModel? { library.installed.first { $0.id == selectedModelID } }

    func selectModel(_ id: String?) {
        selectedModelID = id
        defaults.set(id, forKey: "model")
        loadModel(function: id.flatMap { defaults.string(forKey: "function.\($0)") })
    }

    func selectFunction(_ name: String?) {
        guard let id = selectedModelID else { return }
        defaults.set(name, forKey: "function.\(id)")
        loadModel(function: name)
    }

    func selectCompute(_ choice: ComputeChoice) {
        computeChoice = choice
        defaults.set(choice.rawValue, forKey: "computeUnits")
        loadModel(function: selectedFunction)
    }

    private func loadModel(function requested: String?) {
        loadTask?.cancel()
        guard let model = selectedModel else {
            pipeline.setEngine(nil)
            functions = []
            selectedFunction = nil
            modelStatus = library.depthModels.isEmpty
                ? "No depth model installed: open Manage Models to download one"
                : "No model selected"
            return
        }
        isLoadingModel = true
        modelStatus = "Loading \(model.title)…"
        let units = computeChoice.units
        let pipeline = pipeline
        loadTask = Task { [weak self] in
            do {
                // Let go of the current model first, so that the new one has its memory.
                await pipeline.releaseEngine()
                self?.modelStatus = "Compiling \(model.title) (first time only)…"
                let compiled = try await ModelLoader.compiled(model.url)
                try Task.checkCancellation()
                let functions = await ModelLoader.functions(ofCompiled: compiled)
                let function = functions.first { $0.name == requested }?.name
                self?.modelStatus = "Loading \(model.title)…"
                let mlModel = try await ModelLoader.load(compiled: compiled, function: function, units: units)
                try Task.checkCancellation()
                let engine = try DepthEngine(model: mlModel, modelName: model.name, function: function)
                pipeline.setEngine(engine)
                guard let self else { return }
                self.functions = functions
                self.selectedFunction = function
                    ?? functions.first { $0.width == engine.width && $0.height == engine.height }?.name
                self.modelStatus = engine.label
                self.isLoadingModel = false
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.modelStatus = "Cannot load \(model.title): \(error.localizedDescription)"
                self.isLoadingModel = false
            }
        }
    }

    private func installedModelsChanged() {
        Task { await loadFieldOfView() }
        if selectedModel == nil {
            if let first = library.depthModels.first {
                selectModel(first.id)
            } else {
                selectModel(nil)
            }
        }
    }

    private func loadFieldOfView() async {
        guard let model = library.fieldOfViewModels.first else {
            pipeline.setFieldOfView(nil)
            fieldOfViewStatus = "No field-of-view model installed"
            return
        }
        fieldOfViewStatus = "Loading \(model.title)…"
        do {
            let compiled = try await ModelLoader.compiled(model.url)
            let mlModel = try await ModelLoader.load(compiled: compiled, function: nil, units: .cpuAndGPU)
            pipeline.setFieldOfView(try FieldOfViewEstimator(model: mlModel))
            fieldOfViewStatus = "Using \(model.title)"
        } catch {
            pipeline.setFieldOfView(nil)
            fieldOfViewStatus = "Cannot load \(model.title): \(error.localizedDescription)"
        }
    }

    /// Starts a new temporal window, focal length estimate and depth range.
    func restartStream() {
        pipeline.resetStream()
    }

    // MARK: Frames

    private func receive(_ result: FrameResult) {
        let now = CACurrentMediaTime()
        if let last = lastFrameTime {
            let instant = 1 / max(now - last, 1e-3)
            framesPerSecond = framesPerSecond == 0 ? instant : framesPerSecond * 0.9 + instant * 0.1
        }
        lastFrameTime = now
        latest = result
    }

    var probeText: String? {
        guard let probe, let depth = latest?.depth, let meters = depth.meters(at: probe) else { return nil }
        return meters.isFinite ? String(format: "%.2f m", meters) : "far"
    }
}
