import Foundation
import ImageIO

#if !LUMA_TESTING
#error("Build with Tests/build-isolated.sh in a disposable home")
#endif

@main struct PhotoPoseFocalTest {
    // Generate only blank pixels. Physical and equivalent focal lengths deliberately disagree.
    static func jpeg(_ focal: Int?, height: Int = 96) -> Data {
        let image = CGContext(data: nil, width: 64, height: height, bitsPerComponent: 8, bytesPerRow: 256,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        let bytes = NSMutableData()
        let output = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil)!
        var exif: [CFString: Any] = [kCGImagePropertyExifFocalLength: 24, kCGImagePropertyExifLensModel: "TEST-ONLY"]
        exif[kCGImagePropertyExifFocalLenIn35mmFilm] = focal
        CGImageDestinationAddImage(output, image, [kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: exif] as CFDictionary)
        precondition(CGImageDestinationFinalize(output))
        return bytes as Data
    }

    // Same valid interchange stream as Tests/AnalysisTests.swift, without outer EXIF.
    static func checkEmbeddedLens() throws {
        let inner = jpeg(85, height: 1024)
        var raw = Data([73,73,42,0,8,0,0,0,3,0,
                        18,1,3,0,1,0,0,0,1,0,0,0,
                        1,2,4,0,1,0,0,0,50,0,0,0,
                        2,2,4,0,1,0,0,0])
        withUnsafeBytes(of: UInt32(inner.count).littleEndian) { raw.append(contentsOf: $0) }
        raw.append(contentsOf: [0,0,0,0])
        raw.append(inner)
        let plain = try AnalysisAccess.decodeInput(name: "test.arw", verified: raw, raw: true, jpeg: false)!
        let pose = try AnalysisAccess.decodeInput(name: "test.arw", verified: raw, raw: true, jpeg: false,
                                                  forPhotoPose: true)!
        precondition(plain.version == pose.version && plain.focal35 == nil)
        precondition(pose.version.source == .embedded && pose.focal35 == 85)
        let primary = try AnalysisInput(pose.image, name: "test.arw", source: .embedded, orientation: 1,
            poseSource: CGImageSourceCreateWithData(jpeg(50) as CFData, nil),
            embeddedSource: CGImageSourceCreateWithData(inner as CFData, nil))
        precondition(primary.focal35 == 50)
        print("PASS · RAW 外层无等效焦距时只查当前解码的内嵌 JPEG，仍优先外层有效值")
    }

    static func main() throws {
        try checkEmbeddedLens()
        let key = kCGImagePropertyExifFocalLenIn35mmFilm
        for value in [1.0, 35.5, 85, 65535] {
            precondition(AnalysisInput.poseFocal35([key: value]) == value)
        }
        let invalid: [Any] = [true, false, 0, -1, 0.5, 65536, Double.nan, Double.infinity, "85", [85], NSNull()]
        for value in invalid {
            precondition(AnalysisInput.poseFocal35([key: value]) == nil)
        }
        precondition(AnalysisInput.poseFocal35([kCGImagePropertyExifFocalLength: 85]) == nil)
        print("PASS · 仅接受 1…65535 的有限 EXIF 等效焦距数值")

        let data = jpeg(50)
        let standard = try AnalysisAccess.decodeInput(name: "pair.jpg", verified: data, raw: false, jpeg: true)!
        let input = try AnalysisAccess.decodeInput(name: "pair.jpg", verified: data, raw: false, jpeg: true,
                                                   forPhotoPose: true)!
        precondition(input.focal35 == 50)
        precondition(input.image.width == 96 && input.image.height == 64)
        precondition(standard.focal35 == nil && input.version == standard.version)
        let untagged = try AnalysisAccess.decodeInput(name: "pair.jpg", verified: jpeg(nil),
            raw: false, jpeg: true, forPhotoPose: true)!
        precondition(untagged.focal35 == nil && untagged.version == input.version)
        print("PASS · 只采用实际分析的正向画面，未启用时版本和焦距保持原约定")

        let shot = assemble([["", "pair.dng", "pair.jpg"]], root: "/unused")[0]
        precondition(input.matchesPhotoPose(shot, visual: input.version, focal35: 50))
        precondition(!untagged.matchesPhotoPose(shot, visual: input.version, focal35: 50))
        precondition(!input.matchesPhotoPose(shot, visual: input.version, focal35: nil))
        precondition(!input.matchesPhotoPose(shot, visual: input.version, focal35: 135))
        let raw = try AnalysisAccess.decodeInput(name: "pair.dng", verified: data, raw: true,
                                                 jpeg: false, forPhotoPose: true)!
        precondition(!raw.matchesPhotoPose(shot, visual: raw.version, focal35: raw.focal35))
        print("PASS · 同像素但不同焦距、配对成员不同均不得复用引导")

        for surface in [false, true] {
            let base = ["--sam3d"] + (surface ? ["--surface"] : [])
            let options = RTMPose.modelOptions(guided: true, surface: surface, focal35: input.focal35)
            precondition(options == ["--sam3d", "--focal35", "50.0"] + (surface ? ["--surface"] : []))
            for absent: Double? in [nil, 0, .nan, .infinity, 65536] {
                precondition(RTMPose.modelOptions(guided: true, surface: surface, focal35: absent) == base)
            }
        }
        precondition(RTMPose.modelOptions(guided: false, surface: false, focal35: 50).isEmpty)
        print("PASS · 仅 SAM 识别和网格生成传相同数值，其余参数兼容")

        // Only this one temporary comparison may carry the lens value.
        // A saved estimate with identical pixels and people remains unchanged.
        let env = ProcessInfo.processInfo.environment
        guard let home = env["CFFIXED_USER_HOME"], home == env["HOME"], home.hasPrefix("/private/tmp/"),
              let temp = env["TMPDIR"], temp.hasPrefix("/private/tmp/") else { exit(2) }
        let root = dir(temp).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let db = try Ratings(root.appendingPathComponent("synthetic.sqlite"))
        var copy = assemble([["", "pair.jpg"]], root: root.path)[0]
        copy.evidence = PhotoEvidence(digest: input.version.digest, stamp: nil, changeSeconds: 0, changeNanos: 0,
                                      capture: Capture(equivalent: 135))
        let body = PoseDetection(joints: [
            "leftShoulder": PosePoint(x: 0.65, y: 0.3, confidence: 0.96),
            "rightShoulder": PosePoint(x: 0.35, y: 0.3, confidence: 0.93),
            "root": PosePoint(x: 0.5, y: 0.7, confidence: 0.9)
        ])
        let frame = PoseFrame(source: copy.frameVersion!, model: PoseDetection.temporaryModel,
                              visual: input.version, detections: [body])
        var comparison = PoseComparison(frame: frame, stamps: [], jpeg: Data(), temporaryEpoch: 0, focal35: input.focal35)
        func message() throws -> [String: Any] {
            let choices = try comparison.choices(in: db, on: copy)
            precondition(choices.count == 1)
            return try JSONSerialization.jsonObject(with: JSONEncoder().encode(choices[0].message)) as! [String: Any]
        }
        let temporary = try message()
        precondition(temporary["focal35"] as? Double == 50 && temporary["guide"] == nil)
        _ = try db.savePerson(Occurrence(frame: db.annotationFrame(copy)!, box: [0, 0, 1, 1], role: .primary), on: copy)
        comparison.temporaryEpoch = nil
        let saved = try message()
        precondition(saved["focal35"] == nil)
        print("PASS · 本次二维对照可用参考值，旧结果不补贴参数")
    }
}
