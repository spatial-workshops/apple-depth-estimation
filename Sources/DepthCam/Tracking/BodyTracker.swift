import CoreGraphics
import CoreVideo
import Foundation
import Vision

typealias JointName = VNHumanBodyPoseObservation.JointName

struct BodyJoint: Sendable {
    /// Normalized, origin top-left, in the model's (cropped) frame.
    let point: CGPoint
    let confidence: Float
    /// Depth in meters at the joint, when a depth map is available.
    let meters: Double?
}

struct BodyPose: Identifiable, @unchecked Sendable {
    let id: Int
    let joints: [JointName: BodyJoint]

    /// The median depth of the torso joints: a robust distance to the person.
    var distance: Double? {
        let torso: [JointName] = [.neck, .root, .leftShoulder, .rightShoulder, .leftHip, .rightHip]
        let values = torso.compactMap { joints[$0]?.meters }.filter { $0.isFinite }.sorted()
        return values.isEmpty ? nil : values[values.count / 2]
    }

    /// Where to put the person's label.
    var anchor: CGPoint? {
        (joints[.nose] ?? joints[.neck] ?? joints[.root] ?? joints.values.first)?.point
    }

    static let bones: [(JointName, JointName)] = [
        (.neck, .nose), (.nose, .leftEye), (.nose, .rightEye), (.leftEye, .leftEar), (.rightEye, .rightEar),
        (.neck, .leftShoulder), (.neck, .rightShoulder),
        (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist),
        (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist),
        (.neck, .root), (.root, .leftHip), (.root, .rightHip),
        (.leftHip, .leftKnee), (.leftKnee, .leftAnkle),
        (.rightHip, .rightKnee), (.rightKnee, .rightAnkle),
    ]
}

/// 2D body pose with Vision, lifted to metric depth with the depth map.
final class BodyTracker {
    private let request = VNDetectHumanBodyPoseRequest()
    private let minimumConfidence: Float = 0.25

    func detect(in buffer: CVPixelBuffer, depth: DepthMap?) -> [BodyPose] {
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        guard let observations = request.results else { return [] }
        return observations.enumerated().compactMap { index, observation in
            guard let points = try? observation.recognizedPoints(.all) else { return nil }
            var joints: [JointName: BodyJoint] = [:]
            for (name, point) in points where point.confidence >= minimumConfidence {
                let location = CGPoint(x: point.location.x, y: 1 - point.location.y)
                joints[name] = BodyJoint(
                    point: location, confidence: point.confidence, meters: depth?.meters(at: location))
            }
            return joints.isEmpty ? nil : BodyPose(id: index, joints: joints)
        }
    }
}
