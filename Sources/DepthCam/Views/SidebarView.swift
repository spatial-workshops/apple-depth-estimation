import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(ModelLibrary.self) private var library
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Camera") {
                Picker("Camera", selection: Binding(get: { model.selectedCameraID }, set: { model.selectCamera($0) })) {
                    if model.selectedCameraID == nil { Text("None").tag(String?.none) }
                    ForEach(model.cameras) { camera in
                        Text(camera.name).tag(Optional(camera.id))
                    }
                }
                Picker("Resolution", selection: Binding(get: { model.selectedResolution }, set: { model.selectResolution($0) })) {
                    if model.selectedResolution == nil { Text("—").tag(CameraResolution?.none) }
                    ForEach(model.resolutions) { resolution in
                        Text(resolution == CameraCatalog.preferred ? "\(resolution.title) (default)" : resolution.title)
                            .tag(Optional(resolution))
                    }
                }
                Toggle("Mirror", isOn: $model.mirror)
                if !model.cameraSummary.isEmpty {
                    Text(model.cameraSummary).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("Depth model") {
                Picker("Model", selection: Binding(get: { model.selectedModelID }, set: { model.selectModel($0) })) {
                    Text("None").tag(String?.none)
                    ForEach(library.depthModels) { installed in
                        Text(installed.title).tag(Optional(installed.id))
                    }
                }
                if model.functions.count > 1 {
                    Picker("Input size", selection: Binding(get: { model.selectedFunction }, set: { model.selectFunction($0) })) {
                        ForEach(model.functions) { function in
                            Text(function.title).tag(Optional(function.name))
                        }
                    }
                }
                Picker("Run on", selection: Binding(get: { model.computeChoice }, set: { model.selectCompute($0) })) {
                    ForEach(ComputeChoice.allCases) { choice in Text(choice.rawValue).tag(choice) }
                }
                HStack(alignment: .firstTextBaseline) {
                    if model.isLoadingModel { ProgressView().controlSize(.small) }
                    Text(model.modelStatus).font(.caption).foregroundStyle(.secondary)
                }
                Button("Manage Models…") { openWindow(id: "models") }
            }

            Section("Display") {
                Picker("View", selection: $model.viewMode) {
                    ForEach(ViewMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                }
                if model.viewMode == .blend {
                    LabeledContent("Depth opacity") {
                        Slider(value: $model.blendOpacity, in: 0...1)
                    }
                }
                Toggle("Automatic depth range", isOn: $model.autoRange)
                if !model.autoRange {
                    LabeledContent("Near \(String(format: "%.2f m", model.nearMeters))") {
                        Slider(value: $model.nearMeters, in: 0.1...5)
                    }
                    LabeledContent("Far \(String(format: "%.1f m", model.farMeters))") {
                        Slider(value: $model.farMeters, in: 0.5...30)
                    }
                }
                Button("Restart stream") { model.restartStream() }
                    .help("Start a new temporal window, focal length estimate and depth range")
            }

            Section("Focal length") {
                Picker("Mode", selection: $model.focalMode) {
                    ForEach(FocalMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
                }
                LabeledContent(model.focalMode == .manual
                               ? "Horizontal FoV \(Int(model.horizontalFOV))°"
                               : "Fallback FoV \(Int(model.horizontalFOV))°") {
                    Slider(value: $model.horizontalFOV, in: 30...130, step: 1)
                }
                Text(model.focalMode == .manual
                     ? "Metric depth uses this field of view."
                     : "Uses the camera's reported focal length, else the field-of-view model, else the fallback field of view.")
                    .font(.caption).foregroundStyle(.secondary)
                Text(model.fieldOfViewStatus).font(.caption).foregroundStyle(.secondary)
            }

            Section("Body tracking") {
                Toggle("Track bodies", isOn: $model.bodyTracking)
                Toggle("Show skeleton", isOn: $model.showSkeleton)
                    .disabled(!model.bodyTracking)
                if model.bodyTracking { BodyList() }
            }
        }
        .formStyle(.grouped)
    }
}

/// The people in view and their distance. Its own view, so that only it redraws with every frame.
struct BodyList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let bodies = model.latest?.bodies ?? []
        if bodies.isEmpty {
            Text("No one in view").font(.caption).foregroundStyle(.secondary)
        }
        ForEach(Array(bodies.enumerated()), id: \.offset) { index, pose in
            LabeledContent("Person \(index + 1)") {
                Text(pose.distance.map { String(format: "%.2f m", $0) } ?? "—")
                    .monospacedDigit()
            }
        }
    }
}
