import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 280, ideal: 310, max: 380)
        } detail: {
            VStack(spacing: 0) {
                PreviewArea()
                Divider()
                StatusBar()
            }
            .background(Color.black)
        }
    }
}

/// The camera and depth panes, as the view mode says.
struct PreviewArea: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let result = model.latest
        ZStack {
            Color.black
            if let result {
                switch model.viewMode {
                case .sideBySide:
                    HStack(spacing: 2) {
                        FramePane(image: result.camera, result: result)
                        FramePane(image: result.depthImage ?? result.camera, result: result, isDepth: result.depthImage != nil)
                    }
                case .depth:
                    FramePane(image: result.depthImage ?? result.camera, result: result, isDepth: result.depthImage != nil)
                case .camera:
                    FramePane(image: result.camera, result: result)
                case .blend:
                    FramePane(
                        image: result.camera, result: result, overlay: result.depthImage,
                        overlayOpacity: model.blendOpacity, isDepth: result.depthImage != nil)
                }
            } else {
                PlaceholderView()
            }
        }
        .overlay(alignment: .topLeading) {
            if let range = model.latest?.range, model.viewMode != .camera {
                DepthLegend(range: range)
                    .padding(12)
            }
        }
        .overlay(alignment: .bottom) {
            if let message = model.latest?.error ?? model.cameraError {
                Text(message)
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(12)
            }
        }
    }
}

struct PlaceholderView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 12) {
            if model.cameraError == nil {
                ProgressView()
                    .controlSize(.large)
            } else {
                Image(systemName: "video.slash")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
            }
            Text(model.cameraError ?? (model.cameraSummary.isEmpty ? "Starting camera…" : model.cameraSummary))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }
}

/// One image fitted into the available space, with the skeleton on top and a depth probe under the pointer.
struct FramePane: View {
    @Environment(AppModel.self) private var model
    let image: CGImage?
    let result: FrameResult
    var overlay: CGImage? = nil
    var overlayOpacity: Double = 0
    var isDepth = false

    var body: some View {
        GeometryReader { geometry in
            if let image {
                let size = fitted(CGSize(width: image.width, height: image.height), in: geometry.size)
                ZStack {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.medium)
                    if let overlay {
                        Image(decorative: overlay, scale: 1)
                            .resizable()
                            .interpolation(.medium)
                            .opacity(overlayOpacity)
                    }
                }
                .scaleEffect(x: model.mirror ? -1 : 1, y: 1)
                .frame(width: size.width, height: size.height)
                .overlay {
                    if model.showSkeleton && model.bodyTracking {
                        SkeletonOverlay(bodies: result.bodies, range: result.range, mirror: model.mirror)
                    }
                }
                .overlay {
                    if let probe = model.probe, let text = model.probeText {
                        ProbeMarker(text: text)
                            .position(x: (model.mirror ? 1 - probe.x : probe.x) * size.width, y: probe.y * size.height)
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        let x = location.x / size.width
                        model.probe = CGPoint(x: model.mirror ? 1 - x : x, y: location.y / size.height)
                    case .ended:
                        model.probe = nil
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
    }

    private func fitted(_ content: CGSize, in bounds: CGSize) -> CGSize {
        guard content.width > 0, content.height > 0 else { return bounds }
        let scale = min(bounds.width / content.width, bounds.height / content.height)
        return CGSize(width: content.width * scale, height: content.height * scale)
    }
}

struct ProbeMarker: View {
    let text: String

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(.white, lineWidth: 2)
                .frame(width: 14, height: 14)
                .shadow(radius: 2)
            Text(text)
                .font(.caption.monospacedDigit().bold())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(0.7), in: Capsule())
                .foregroundStyle(.white)
                .offset(y: -20)
        }
        .allowsHitTesting(false)
    }
}

/// Bones and joints of each body, joints coloured by depth, with the distance to each person.
struct SkeletonOverlay: View {
    let bodies: [BodyPose]
    let range: ClosedRange<Double>?
    let mirror: Bool

    var body: some View {
        Canvas { context, size in
            func position(_ point: CGPoint) -> CGPoint {
                CGPoint(x: (mirror ? 1 - point.x : point.x) * size.width, y: point.y * size.height)
            }
            for pose in bodies {
                var bones = Path()
                for (from, to) in BodyPose.bones {
                    guard let a = pose.joints[from], let b = pose.joints[to] else { continue }
                    bones.move(to: position(a.point))
                    bones.addLine(to: position(b.point))
                }
                context.stroke(bones, with: .color(.white.opacity(0.85)), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                for joint in pose.joints.values {
                    let p = position(joint.point)
                    let rect = CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)
                    context.fill(Path(ellipseIn: rect), with: .color(color(for: joint.meters)))
                    context.stroke(Path(ellipseIn: rect), with: .color(.black.opacity(0.6)), lineWidth: 1)
                }
                if let anchor = pose.anchor, let distance = pose.distance {
                    let p = position(anchor)
                    let label = Text(String(format: "%.2f m", distance))
                        .font(.system(size: 13, weight: .bold).monospacedDigit())
                        .foregroundColor(.white)
                    let resolved = context.resolve(label)
                    let textSize = resolved.measure(in: size)
                    let box = CGRect(
                        x: p.x - textSize.width / 2 - 6, y: p.y - 34, width: textSize.width + 12, height: textSize.height + 6)
                    context.fill(Path(roundedRect: box, cornerRadius: 6), with: .color(.black.opacity(0.7)))
                    context.draw(resolved, at: CGPoint(x: box.midX, y: box.midY))
                }
            }
        }
        .allowsHitTesting(false)
    }

    private func color(for meters: Double?) -> Color {
        guard let meters, let range else { return .white }
        let c = Turbo.rgb(DepthColorizer.position(of: meters, in: range))
        return Color(red: c.r, green: c.g, blue: c.b)
    }
}

/// The colour bar: near (red) to far (blue), on a log scale.
struct DepthLegend: View {
    let range: ClosedRange<Double>

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LinearGradient(
                stops: (0...10).map { i in
                    let t = Double(i) / 10
                    let c = Turbo.rgb(1 - t)
                    return Gradient.Stop(color: Color(red: c.r, green: c.g, blue: c.b), location: t)
                },
                startPoint: .leading, endPoint: .trailing)
                .frame(width: 200, height: 10)
                .clipShape(RoundedRectangle(cornerRadius: 3))
            HStack {
                Text(String(format: "%.2f m", range.lowerBound))
                Spacer()
                Text(String(format: "%.2f m", sqrt(range.lowerBound * range.upperBound)))
                Spacer()
                Text(String(format: "%.2f m", range.upperBound))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.white)
            .frame(width: 200)
        }
        .padding(8)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct StatusBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 16) {
            if let result = model.latest {
                Label(String(format: "%.1f fps", model.framesPerSecond), systemImage: "speedometer")
                if result.inferenceSeconds > 0 {
                    Label(String(format: "model %.0f ms", result.inferenceSeconds * 1000), systemImage: "cpu")
                }
                Label(String(format: "frame %.0f ms", result.totalSeconds * 1000), systemImage: "timer")
                if let focal = result.focalPixels, let source = result.focalSource {
                    Label(String(format: "f = %.0f px, %@", focal, source.rawValue), systemImage: "camera.aperture")
                        .help("Focal length in pixels of the camera frame (\(Int(result.cameraSize.width))×\(Int(result.cameraSize.height)))")
                }
                if let progress = result.fovProgress, result.focalSource == .estimating {
                    Text("estimating FoV \(progress.done)/\(progress.total)")
                }
            }
            Spacer()
            if let text = model.probeText {
                Label(text, systemImage: "scope")
            }
        }
        .font(.callout.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }
}
