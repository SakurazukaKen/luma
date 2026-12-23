// Standalone offline check. Compile with Sources/{NormalizedBox,SubjectPose}.swift.
import Foundation
import ImageIO

@main enum PoseVisionDemo {
    static func main() {
        for name in ["01-maple", "02-flowers", "03-moon", "04-wind"] {
            guard let image = fixture(name), let shared = try? PoseDetection.analyzeBodies(image),
                  let rows = try? PoseDetection.analyzeTemporaryBodies(image) else {
                print("Cannot analyze", name)
                exit(1)
            }
            if name == "01-maple", !shared.isEmpty { print("Shared v1 changed"); exit(1) }
            let counts = rows.map { $0.projectionJoints.values.filter { $0.visibility == "visible" }.count }
            print(name, shared.count, rows.count, counts)
            guard rows.count == (name == "03-moon" ? 2 : 1),
                  rows.allSatisfy({ $0.joints["nose"]?.visibility == "visible" }) else { exit(1) }
            for row in rows {
                guard let left = row.joints["leftShoulder"], let right = row.joints["rightShoulder"],
                      left.x > right.x else { exit(1) }
                if name == "01-maple" {
                    guard row.joints["root"] == nil, row.joints["leftHip"] == nil,
                          row.joints["rightHip"] == nil else { exit(1) }
                } else if left.visibility != "visible" || right.visibility != "visible" {
                    exit(1)
                }
            }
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
