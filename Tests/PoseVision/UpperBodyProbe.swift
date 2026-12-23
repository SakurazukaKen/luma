import Foundation
import CoreGraphics

// Offline candidate only. Input is the unchanged padded detector result.
enum UpperBodyProbe {
    static let version = "Vision-body1-elbow-crop-probe-1"
    private static let sides = ["left", "right"]

    private struct Region {
        let center: CGPoint
        let unit: Double
        var rect: CGRect {
            CGRect(x: center.x - 1.5 * unit, y: center.y - 1.1 * unit, width: 3 * unit, height: 3 * unit)
        }

        init?(_ body: PoseDetection, width: Double, height: Double) {
            guard let l = body.joints["leftShoulder"], let r = body.joints["rightShoulder"],
                  let nose = body.joints["nose"], nose.confidence >= 0.7,
                  min(l.confidence, r.confidence) >= 0.3 else { return nil }
            center = CGPoint(x: (l.x + r.x) * width / 2, y: (l.y + r.y) * height / 2)
            // Profile views can have a very short projected shoulder span.
            unit = max(hypot((l.x - r.x) * width, (l.y - r.y) * height),
                       1.25 * hypot(center.x - nose.x * width, center.y - nose.y * height))
            guard unit > 0 else { return nil }
        }

        func detect(_ image: CGImage, scale: Double) -> [PoseDetection] {
            let w = Double(image.width), h = Double(image.height)
            let size = unit * scale, zoom = 768 / size
            let x = center.x - size / 2, y = center.y - size * 0.35
            guard let c = CGContext(data: nil, width: 768, height: 768, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
            c.setFillColor(gray: 0.5, alpha: 1)
            c.fill(CGRect(x: 0, y: 0, width: 768, height: 768))
            // CGContext uses a lower-left origin. Observations use top-left image coordinates.
            c.clip(to: CGRect(x: 384 - 1.5 * unit * zoom, y: 768 * 0.65 - 1.9 * unit * zoom,
                              width: 3 * unit * zoom, height: 3 * unit * zoom))
            c.draw(image, in: CGRect(x: -x * zoom, y: 768 - (h - y) * zoom, width: w * zoom, height: h * zoom))
            guard let tile = c.makeImage(), let rows = try? PoseDetection.analyzeBodies(tile) else { return [] }
            return rows.map { row in
                let joints = row.joints.compactMapValues { p -> PosePoint? in
                    let px = x + p.x * size, py = y + p.y * size
                    guard rect.contains(CGPoint(x: px, y: py)), (0...w).contains(px), (0...h).contains(py)
                    else { return nil }
                    return PosePoint(x: px / w, y: py / h, confidence: p.confidence)
                }
                return PoseDetection(joints: joints, aspect: w / h)
            }
        }
    }

    static func refine(_ rows: [PoseDetection], in image: CGImage) -> [PoseDetection] {
        guard (1...2).contains(rows.count) else { return rows }
        let w = Double(image.width), h = Double(image.height)
        return rows.indices.map { index in
            let body = rows[index]
            guard sides.contains(where: { eligible(body, side: $0) }),
                  let region = Region(body, width: w, height: h), region.unit >= 48 else { return body }
            for i in rows.indices where i != index {
                guard let nose = rows[i].joints["nose"], nose.confidence >= 0.7,
                      !region.rect.contains(CGPoint(x: nose.x * w, y: nose.y * h)) else { return body }
            }
            let refined = merge(body, first: region.detect(image, scale: 9), second: region.detect(image, scale: 10.5))
            for side in sides {
                let key = side + "Elbow"
                guard let point = refined.joints[key], point != body.joints[key] else { continue }
                // Another person's arm can enter the crop even with their face outside it.
                for i in rows.indices where i != index {
                    if rows[i].projectionJoints.values.contains(where: {
                        $0.confidence >= 0.3 && hypot(($0.x - point.x) * w, ($0.y - point.y) * h) < 0.3 * region.unit
                    }) { return body }
                }
            }
            return refined
        }
    }

    private static func eligible(_ body: PoseDetection, side: String) -> Bool {
        guard let elbow = body.joints[side + "Elbow"], let shoulder = body.joints[side + "Shoulder"]
        else { return false }
        return (0.3..<0.7).contains(elbow.confidence) && shoulder.confidence >= 0.7
    }

    static func merge(_ body: PoseDetection, first: [PoseDetection], second: [PoseDetection]) -> PoseDetection {
        guard first.count == 1, second.count == 1,
              let region = Region(body, width: body.aspect, height: 1) else { return body }
        func distance(_ a: PosePoint, _ b: PosePoint) -> Double {
            hypot((a.x - b.x) * body.aspect, a.y - b.y) / region.unit
        }
        for key in ["nose", "leftShoulder", "rightShoulder"] {
            guard let old = body.joints[key], let a = first[0].joints[key], let b = second[0].joints[key],
                  min(a.confidence, b.confidence) >= (old.confidence >= 0.7 ? 0.7 : 0.3),
                  max(distance(old, a), distance(old, b)) < 0.12 else { return body }
        }
        for row in [first[0], second[0]] {
            guard let left = row.joints["leftShoulder"], let right = row.joints["rightShoulder"],
                  let l = body.joints["leftShoulder"], let r = body.joints["rightShoulder"],
                  distance(left, l) + distance(right, r) < distance(left, r) + distance(right, l)
            else { return body }
        }
        var result = body
        for side in sides where eligible(body, side: side) {
            let key = side + "Elbow"
            guard let old = body.joints[key], let a = first[0].joints[key], let b = second[0].joints[key],
                  min(a.confidence, b.confidence) >= 0.7, distance(a, b) < 0.08,
                  max(distance(old, a), distance(old, b)) < 0.22 else { continue }
            // Keep the less confident actual observation, never a midpoint or boosted score.
            result.joints[key] = a.confidence <= b.confidence ? a : b
        }
        return result
    }
}
