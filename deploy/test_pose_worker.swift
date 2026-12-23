import CoreGraphics
import Foundation
import ImageIO

// The same public result that a worker can submit, with fixed Vision observations.
@main enum TestPoseWorker {
    static func main() throws {
        let context = CGContext(data: nil, width: 512, height: 256, bitsPerComponent: 8,
            bytesPerRow: 2048, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        let digest = Data(repeating: 1, count: 32).base64EncodedString()
        precondition(PoseWorker.Version.v1.rawValue == PoseWorker.profile)
        precondition(PoseWorker.Version.v2.rawValue == "pose/Vision-body1-padded-sRGB2560-v2")
        let padded = try PoseWorker.analyze(image, digest: digest, version: .v2)
        precondition((padded["bodies"] as? [Any])?.isEmpty == true)
        let wrist = PosePoint(x: 0, y: 1, confidence: 0.7)
        let hip = PosePoint(x: 0.75, y: 0.5, confidence: 0.4)
        let face = PoseFace(confidence: 0.9, yaw: 0.1, pitch: 0.2, roll: 0, eyes: [], lips: nil)
        let result = try PoseWorker.analyze(image, digest: digest) { _ in
            [PoseDetection(joints: ["leftWrist": wrist, "leftEye": hip, "rightEar": hip,
                                     "neck": hip, "private": wrist], face: face),
             PoseDetection(joints: ["rightHip": hip]),
             PoseDetection(joints: ["rightEye": hip])]
        }
        let expected: [String: Any] = [
            "width": 512, "height": 256, "digest": digest, "bodies": [
                ["joints": ["leftWrist": ["x": 0, "y": 1, "confidence": 0.7, "visibility": "visible"]]],
                ["joints": ["rightHip": ["x": 0.75, "y": 0.5, "confidence": 0.4, "visibility": "unknown"]]]
            ]
        ]
        precondition(NSDictionary(dictionary: result).isEqual(to: expected))
        print("PASS · pose results contain only the visible and uncertain body projections")

        let body = PoseDetection(joints: ["nose": wrist, "root": hip])
        let full = try PoseWorker.analyze(image, digest: digest) { _ in Array(repeating: body, count: 64) }
        precondition((full["bodies"] as? [Any])?.count == 64)
        let oversized = try? PoseWorker.analyze(image, digest: digest) { _ in Array(repeating: body, count: 65) }
        precondition(oversized == nil)
        print("PASS · 64 bodies are kept and larger groups cannot be silently truncated")

        for point in [PosePoint(x: .nan, y: 0, confidence: 1), PosePoint(x: 0, y: -0.1, confidence: 0.5),
                      PosePoint(x: 0, y: 0, confidence: 0), PosePoint(x: 0, y: 0, confidence: 1.01)] {
            let invalid = try? PoseWorker.analyze(image, digest: digest) { _ in [PoseDetection(joints: ["nose": point])] }
            precondition(invalid == nil, "Invalid body points must never reach jobs.submit")
        }
        print("PASS · invalid joint values cannot be submitted")

        let wide = CGContext(data: nil, width: 2561, height: 1, bitsPerComponent: 8,
            bytesPerRow: 2561 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        let tooWide = try? PoseWorker.analyze(wide, digest: digest) { _ in [] }
        let badDigest = try? PoseWorker.analyze(image, digest: "not a pixel digest") { _ in [] }
        precondition(tooWide == nil && badDigest == nil)
        print("PASS · invalid frame size or digest cannot be submitted")

        for format in ["public.jpeg", "public.png", "public.tiff"] {
            let bytes = NSMutableData()
            let destination = CGImageDestinationCreateWithData(bytes, format as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, image, nil)
            precondition(CGImageDestinationFinalize(destination))
            precondition(PoseWorker.supports(bytes as Data) == (format != "public.tiff"))
        }
        print("PASS · mislabeled TIFF data cannot be used as a JPEG or PNG")

        let blank = try PoseWorker.analyze(image, digest: digest)
        precondition((blank["bodies"] as? [Any])?.isEmpty == true)
        print("PASS · a blank Vision input is a successful result with no bodies")
    }
}
