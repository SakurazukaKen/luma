// Standalone. Run with check_crop.sh on the four checksum-verified fixtures.
import Foundation
import ImageIO

@main enum CropCheck {
    static func main() throws {
        for name in ["01-maple", "02-flowers", "03-moon", "04-wind"] {
            guard let image = fixture(name) else { exit(1) }
            let baseline = try PoseDetection.analyzeTemporaryBodies(image)
            let start = ProcessInfo.processInfo.systemUptime
            let rows = UpperBodyProbe.refine(baseline, in: image)
            let duration = ProcessInfo.processInfo.systemUptime - start
            precondition(rows.count == baseline.count)
            var changes = [String]()
            for (old, new) in zip(baseline, rows) {
                precondition(old.joints.keys == new.joints.keys)
                for (key, point) in new.joints where point != old.joints[key] {
                    precondition(old.joints[key]!.confidence < 0.7 && point.confidence >= 0.7)
                    changes.append(key)
                    print(name, key, old.joints[key]!.confidence, "->", point.confidence)
                }
                if name == "03-moon", old.joints["nose"]!.x < 0.5 { precondition(old == new) }
            }
            let expected = ["01-maple": ["rightElbow"], "03-moon": ["leftElbow"]]
            guard changes == expected[name, default: []] else { print(name, "unexpected changes", changes); exit(1) }
            if name == "03-moon" {
                let target = baseline.firstIndex { $0.joints["nose"]!.x > 0.5 }!
                var crowded = baseline
                crowded[1 - target].joints["rightWrist"] = rows[target].joints["leftElbow"]
                guard UpperBodyProbe.refine(crowded, in: image) == crowded else {
                    print("accepted overlapping arm")
                    exit(1)
                }
            }
            if name == "01-maple" {
                let body = baseline[0], hit = rows[0]
                func rejected(_ other: PoseDetection) {
                    precondition(UpperBodyProbe.merge(body, first: [hit], second: [other]) == body)
                }
                var swapped = hit
                swapped.joints["leftShoulder"] = hit.joints["rightShoulder"]
                swapped.joints["rightShoulder"] = hit.joints["leftShoulder"]
                rejected(swapped)
                rejected(body)
                var shifted = hit
                shifted.joints["rightElbow"] = PosePoint(x: 0.1, y: 0.2, confidence: 0.99)
                rejected(shifted)
                precondition(UpperBodyProbe.merge(body, first: [hit, hit], second: [hit]) == body)
                precondition(UpperBodyProbe.refine([body, body], in: image) == [body, body])
            }
            print(name, "extra ms", Int(duration * 1000))
        }
    }
    static func fixture(_ name: String) -> CGImage? {
        let directory = URL(fileURLWithPath: "/private/tmp/luma26-demo26-qa/demo")
        let url = directory.appendingPathComponent(name + ".jpg")
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2560,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }
}
