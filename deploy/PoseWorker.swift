import CoreGraphics
import Foundation
import ImageIO

enum PoseWorker {
    enum Version: String {
        case v1 = "pose/Vision-body1-sRGB2560-v1"
        case v2 = "pose/Vision-body1-padded-sRGB2560-v2"

        init?(module: String) {
            switch module {
            case "pose": self = .v1
            case "pose-v2": self = .v2
            default: return nil
            }
        }
    }
    static let profile = Version.v1.rawValue
    enum Failure: Error { case invalidResult }

    // ImageIO can decode more than the shared viewer can verify. An
    // allowed filename extension alone is not evidence of the image type.
    static func supports(_ bytes: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let type = CGImageSourceGetType(source) else { return false }
        return ["public.jpeg", "public.png"].contains(type as String)
    }

    static func analyze(_ image: CGImage, digest: String, version: Version) throws -> [String: Any] {
        switch version {
        case .v1: return try analyze(image, digest: digest)
        case .v2: return try analyze(image, digest: digest, detect: PoseDetection.analyzeTemporaryBodies)
        }
    }

    static func analyze(_ image: CGImage, digest: String,
                        detect: (CGImage) throws -> [PoseDetection] = PoseDetection.analyzeBodies) throws -> [String: Any] {
        guard (1...2560).contains(image.width), (1...2560).contains(image.height),
              let hash = Data(base64Encoded: digest), hash.count == 32,
              hash.base64EncodedString() == digest else { throw Failure.invalidResult }
        // Never serialize a local detection. It can also carry face measurements.
        let bodies = try detect(image).compactMap { body -> [String: Any]? in
            let joints = try body.projectionJoints.mapValues { point -> [String: Any] in
                guard (0...1).contains(point.x), (0...1).contains(point.y),
                      point.confidence > 0, point.confidence <= 1 else { throw Failure.invalidResult }
                return ["x": point.x, "y": point.y, "confidence": point.confidence, "visibility": point.visibility]
            }
            return joints.isEmpty ? nil : ["joints": joints]
        }
        guard bodies.count <= 64 else { throw Failure.invalidResult }
        return ["width": image.width, "height": image.height, "digest": digest, "bodies": bodies]
    }
}
