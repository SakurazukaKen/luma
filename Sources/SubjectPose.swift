import Foundation
import CoreGraphics
import Vision

// Oriented, unit image coordinates, origin at top left. Left/right are
// anatomical. Missing points have no coordinates, including at export.
struct PosePoint: Codable, Equatable {
    let x, y, confidence: Double
    let visibility: String
    // Present only when the v4 SimCC peak exceeds the display range.
    var rawScore: Double?

    init(x: Double, y: Double, confidence: Double) {
        self.x = x
        self.y = y
        self.confidence = confidence
        visibility = confidence >= 0.7 ? "visible" : "unknown"
    }
}

struct PoseDetection: Codable, Equatable {
    var joints: [String: PosePoint]

    var aspect: Double = 1
    var face: PoseFace?
    // Separate SAM 3D Body estimates, never included in matching, tags or observations.
    var guide: [String: [Double]]?
    var turn: PoseDirection.Horizontal?

    // The only joints used by the projected body in the viewer and by shared jobs.
    private static let projectionNames = Set(["left", "right"].flatMap { side in
        ["Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"].map { side + $0 }
    } + ["nose", "root"])

    var projectionJoints: [String: PosePoint] {
        joints.filter { Self.projectionNames.contains($0.key) }
    }

    // All interpretations below are estimates in projection. Vision
    // confidence is evidence for a location, not a calibrated pose score.
    var facing: String? {
        guard let l = joints["leftShoulder"], let r = joints["rightShoulder"],
              l.visibility == "visible", r.visibility == "visible" else { return nil }
        let hips = ["leftHip","rightHip"].compactMap { joints[$0] }.filter { $0.visibility == "visible" }
        guard let hip = hips.first, hip.y > max(l.y,r.y) else { return nil }
        let span = (l.x - r.x) * aspect
        let torso = hip.y - (l.y + r.y) / 2
        guard abs(l.y - r.y) < torso * 0.4 else { return nil }
        if abs(span) < torso * 0.4 { return "近侧面" }
        return span > 0 ? "近正面" : "近背面"
    }

    var tags: [String] { inferred(threshold: 0.3) }
    var preferenceTags: [String] { inferred(threshold: 0.7).filter(tags.contains) }

    private func inferred(threshold: Double) -> [String] {
        let points = joints.filter { $0.value.confidence >= threshold }
        var actions = [String](), legs = Set<String>()
        for side in ["left", "right"] {
            if let shoulder = points[side + "Shoulder"], let wrist = points[side + "Wrist"],
               wrist.y < shoulder.y - 0.02 {
                actions.append(side == "left" ? "举左手" : "举右手")
            }
            if let hip = points[side + "Hip"], let knee = points[side + "Knee"],
               let ankle = points[side + "Ankle"], ankle.y > knee.y + 0.02 {
                let dy = knee.y - hip.y
                let dx = abs(knee.x - hip.x) * aspect
                if dx > 0.02 && abs(dy) < dx * 0.45 { legs.insert("坐姿") }
                else if dy > max(dx, 0.02) { legs.insert("站姿") }
            }
        }
        if legs.count == 1 { actions += legs }
        return actions
    }

    // Same pixel padding as #31. Only accept mutually unique overlaps.
    // Sorting detections or adding another possible subject cannot break ties.
    func bounds(width: Int, height: Int) -> CGRect? {
        let w = Double(width), h = Double(height)
        let points = joints.values.filter { $0.confidence >= 0.3 }
        guard points.count >= 3 else { return nil }
        var box = CGRect.null
        for p in points {
            box = box.union(CGRect(x: p.x * w, y: p.y * h, width: 0, height: 0))
        }
        guard box.height > 0 else { return nil }
        let pad = max(box.width, box.height) * 0.1
        return box.insetBy(dx: -pad, dy: -pad).intersection(CGRect(x: 0, y: 0, width: w, height: h))
    }

    static func matched(_ detections: [Self], to boxes: [[Double]], width: Int, height: Int) -> [Self?] {
        assignments(detections, to: boxes, width: width, height: height).unique.map { index in
            index.map { detections[$0] }
        }
    }

    // Retain ambiguous candidates as well: a quick comparison must not
    // bring back an ignored person just because two boxes overlap.
    static func assignments(_ detections: [Self], to boxes: [[Double]], width: Int, height: Int)
        -> (unique: [Int?], candidates: [[Int]]) {
        let bounds = detections.map { $0.bounds(width: width, height: height) }
        var uses = Array(repeating: 0, count: bounds.count)
        let candidates = boxes.map { b -> [Int] in
            guard let box = NormalizedBox(b)?.pixels(width: width, height: height) else { return [] }
            return bounds.indices.filter { i in
                guard let body = bounds[i] else { return false }
                let overlap = box.intersection(body)
                let area = overlap.width * overlap.height
                guard area > 0, area >= (box.width*box.height + body.width*body.height - area) * 0.5
                else { return false }
                uses[i] += 1
                return true
            }
        }
        let unique = candidates.map { hits -> Int? in
            guard hits.count == 1, uses[hits[0]] == 1 else { return nil }
            return hits[0]
        }
        return (unique, candidates)
    }
}

struct PoseFace: Codable, Equatable {
    let confidence: Double
    let yaw, pitch, roll: Double? // Vision radians
    var gaze: String?
    var actions = [String]()

    // Use eye and lip apertures only near upright. Pupil offset describes
    // projected horizontal gaze, never the subject's attention or emotions.
    init(confidence: Double, yaw: Double?, pitch: Double?, roll: Double?,
         eyes: [(CGRect, Double?)], lips: CGRect?) {
        self.confidence = confidence
        self.yaw = yaw
        self.pitch = pitch
        self.roll = roll
        guard confidence >= 0.7, let roll, abs(roll) < 0.18 else { return }
        if let lips, lips.width > 8, lips.height > lips.width * 0.2 { actions.append("张口") }
        guard eyes.count == 2, eyes.allSatisfy({ $0.0.width > 8 }) else { return }
        if eyes.allSatisfy({ $0.0.height < $0.0.width * 0.15 }) { actions.append("双眼闭合") }
        switch PoseDirection.horizontalGaze(yaw: yaw, eyes: eyes) {
        case .left: gaze = "偏画面左"
        case .right: gaze = "偏画面右"
        case .center: gaze = "近中间"
        case nil: break
        }
    }
}

extension PoseDetection {
    static let version = "Vision-body1-face3-v1"
    static let jointNames: [String: VNHumanBodyPoseObservation.JointName] = [
        "leftShoulder": .leftShoulder, "leftElbow": .leftElbow, "leftWrist": .leftWrist,
        "rightShoulder": .rightShoulder, "rightElbow": .rightElbow, "rightWrist": .rightWrist,
        "leftHip": .leftHip, "leftKnee": .leftKnee, "leftAnkle": .leftAnkle,
        "rightHip": .rightHip, "rightKnee": .rightKnee, "rightAnkle": .rightAnkle,
        "nose": .nose, "neck": .neck, "root": .root, "leftEar": .leftEar, "rightEar": .rightEar,
        "leftEye": .leftEye, "rightEye": .rightEye
    ]

    static func analyzeBodies(_ image: CGImage) throws -> [Self] {
        try bodies(in: image, handler: VNImageRequestHandler(cgImage: image), alongside: [])
    }

    // Separate from the single-pass shared v1 profile and persisted index.
    static let temporaryModel = "Vision-body1-local-padded-v1"

    static func analyzeTemporaryBodies(_ image: CGImage) throws -> [Self] {
        let original = try analyzeBodies(image)
        return reconcileTemporaryBodies(original, retry: paddedBodies(image))
    }

    static func reconcileTemporaryBodies(_ original: [Self], retry: [Self]) -> [Self] {
        if original.isEmpty { return retry }
        guard !retry.isEmpty else { return original }

        // Require a unique match in both directions. Never swap labels
        // based on screen order or blend observations across people.
        let matches = original.map { body in retry.indices.filter { body.matchesShoulders(retry[$0]) } }
        return original.indices.compactMap { index in
            var body = original[index]
            let hits = matches[index]
            if hits.isEmpty, original.count > 1, body.isEdgeFragment { return nil }
            guard hits.count == 1, let hit = hits.first,
                  matches.filter({ $0.contains(hit) }).count == 1 else { return body }
            for (name, point) in retry[hit].joints {
                guard let old = body.joints[name], old.confidence < 0.7,
                      point.confidence > old.confidence,
                      hypot((old.x - point.x) * body.aspect, old.y - point.y) < 0.075 else { continue }
                body.joints[name] = point
            }
            body.recoverArmJoints(from: retry[hit], anchoredBy: original[index])
            return body
        }
    }

    // Only extend a limb by one observed segment. A recovered elbow cannot
    // itself justify a wrist, and a rotated or foreshortened torso may abstain.
    private mutating func recoverArmJoints(from retry: Self, anchoredBy original: Self) {
        guard let left = original.joints["leftShoulder"], let right = original.joints["rightShoulder"],
              min(left.confidence, right.confidence) >= 0.7,
              (retry.joints["leftShoulder"]?.confidence ?? 0) >= 0.7,
              (retry.joints["rightShoulder"]?.confidence ?? 0) >= 0.7 else { return }
        let span = hypot((left.x - right.x) * aspect, left.y - right.y)
        for side in ["left", "right"] {
            for (parent, child) in [("Shoulder", "Elbow"), ("Elbow", "Wrist")] {
                let key = side + child
                guard original.joints[key] == nil,
                      let point = retry.joints[key], point.confidence >= 0.7,
                      (0...1).contains(point.x), (0...1).contains(point.y),
                      let anchor = original.joints[side + parent],
                      let repeated = retry.joints[side + parent],
                      min(anchor.confidence, repeated.confidence) >= 0.7,
                      hypot((anchor.x - repeated.x) * aspect, anchor.y - repeated.y) < span * 0.2
                else { continue }
                let length = hypot((anchor.x - point.x) * aspect, anchor.y - point.y)
                guard length > span * 0.1, length < span * 1.35 else { continue }
                joints[key] = point
            }
        }
    }

    private func matchesShoulders(_ other: Self) -> Bool {
        guard let left = joints["leftShoulder"], let right = joints["rightShoulder"] else { return false }
        let span = hypot((left.x - right.x) * aspect, left.y - right.y)
        return ["leftShoulder", "rightShoulder"].allSatisfy { key in
            guard let a = joints[key], let b = other.joints[key] else { return false }
            return hypot((a.x - b.x) * aspect, a.y - b.y) < min(0.08, span * 0.4)
        }
    }

    // A tiny lower-edge candidate with no supported pelvis, absent on retry.
    private var isEdgeFragment: Bool {
        guard let left = joints["leftShoulder"], let right = joints["rightShoulder"],
              min(left.y, right.y) > 0.85,
              hypot((left.x - right.x) * aspect, left.y - right.y) < 0.1 else { return false }
        return ["leftHip", "rightHip", "root"].allSatisfy { (joints[$0]?.confidence ?? 0) < 0.2 }
    }

    // Give Vision context around tight crops. Discard observations on the
    // border and preserve Vision's actual confidence and anatomical labels.
    private static func paddedBodies(_ image: CGImage) -> [Self] {
        let w = image.width, h = image.height
        guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        let scale = 0.35, margin = (1 - scale) / 2
        let frame = CGRect(x: 0, y: 0, width: w, height: h)
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(frame)
        context.draw(image, in: frame.insetBy(dx: frame.width * margin, dy: frame.height * margin))
        guard let padded = context.makeImage(),
              let rows = try? bodies(in: padded, handler: VNImageRequestHandler(cgImage: padded), alongside: [])
        else { return [] }
        return rows.compactMap { row in
            let points = row.joints.compactMapValues { point -> PosePoint? in
                let x = (point.x - margin) / scale, y = (point.y - margin) / scale
                guard (0...1).contains(x), (0...1).contains(y) else { return nil }
                return PosePoint(x: x, y: y, confidence: point.confidence)
            }
            guard let left = points["leftShoulder"], let right = points["rightShoulder"],
                  min(left.confidence, right.confidence) >= 0.3,
                  ["nose", "leftElbow", "rightElbow", "root"].contains(where: {
                      (points[$0]?.confidence ?? 0) >= 0.5
                  }) else { return nil }
            return Self(joints: points, aspect: row.aspect)
        }
    }

    private static func bodies(in image: CGImage, handler: VNImageRequestHandler,
                               alongside other: [VNRequest]) throws -> [Self] {
        let pose = VNDetectHumanBodyPoseRequest()
        pose.revision = 1
        try handler.perform([pose] + other)
        let size = CGSize(width: image.width, height: image.height)
        return try (pose.results ?? []).map { result in
            let points = try result.recognizedPoints(.all)
            let joints = jointNames.compactMapValues { key -> PosePoint? in
                guard let p = points[key], p.confidence > 0, (0...1).contains(p.x), (0...1).contains(p.y)
                else { return nil }
                return PosePoint(x: p.x, y: 1 - p.y, confidence: Double(p.confidence))
            }
            return Self(joints: joints, aspect: size.width / size.height)
        }
    }

    static func analyze(_ image: CGImage) throws -> [Self] {
        let faces = VNDetectFaceRectanglesRequest()
        faces.revision = 3
        let handler = VNImageRequestHandler(cgImage: image)
        let size = CGSize(width: image.width, height: image.height)
        var bodies = try bodies(in: image, handler: handler, alongside: [faces])
        let candidates = faces.results ?? []
        let hits = bodies.map { body -> [Int] in
            guard let nose = body.joints["nose"], nose.visibility == "visible" else { return [] }
            return candidates.indices.filter {
                candidates[$0].boundingBox.contains(CGPoint(x: nose.x, y: 1 - nose.y))
            }
        }
        for (index, matches) in hits.enumerated() {
            guard matches.count == 1, let i = matches.first, hits.filter({ $0.contains(i) }).count == 1
            else { continue }
            let face = candidates[i]
            let request = VNDetectFaceLandmarksRequest()
            request.revision = 3
            request.inputFaceObservations = [face]
            try handler.perform([request])
            let marks = request.results?.first?.landmarks
            func extent(_ region: VNFaceLandmarkRegion2D?) -> CGRect? {
                guard let region, region.pointCount > 0 else { return nil }
                return region.pointsInImage(imageSize: size).reduce(CGRect.null) {
                    $0.union(CGRect(origin: $1, size: .zero))
                }
            }
            var eyes: [(CGRect, Double?)] = []
            if let rect = extent(marks?.leftEye) {
                eyes.append((rect, extent(marks?.leftPupil).map { Double($0.midX) }))
            }
            if let rect = extent(marks?.rightEye) {
                eyes.append((rect, extent(marks?.rightPupil).map { Double($0.midX) }))
            }
            bodies[index].face = PoseFace(confidence: Double(face.confidence), yaw: face.yaw?.doubleValue,
                pitch: face.pitch?.doubleValue, roll: face.roll?.doubleValue,
                eyes: eyes, lips: extent(marks?.innerLips))
        }
        return bodies
    }
}

// Transient, image-relative hints for an authorized Mac comparison. Neither
// the shared body detector nor the stored pose schema contains these fields.
struct PoseDirection: Encodable {
    enum Horizontal: String, Codable { case left, center, right }
    private(set) var turn: Horizontal?
    private(set) var gaze: Horizontal?

    init() {}

    // The body models have no pupil measurements. Only the local eye
    // check can supply gaze. With conflicting head turns leave it unknown.
    func reconciling(_ estimated: Horizontal?) -> Self {
        guard let estimated else { return self }
        var result = self
        result.turn = turn == nil || turn == estimated ? estimated : nil
        return result
    }

    init(confidence: Double, yaw: Double?, roll: Double?, nose: CGPoint?,
         eyes: [(CGRect, Double?)]) {
        guard confidence >= 0.7, let roll, abs(roll) < 0.18, let yaw,
              eyes.count == 2, eyes.allSatisfy({ $0.0.width > 8 }) else { return }
        let a = eyes[0].0, b = eyes[1].0
        let dx = b.midX - a.midX, dy = b.midY - a.midY
        guard abs(dx) > max(a.width, b.width), abs(dy) < 0.55 * abs(dx) else { return }
        // Resolve the sign in upright image coordinates. Do not use a
        // sideways glance as evidence for a head turn or vice versa.
        if let nose {
            // Measure along the eye line so an inclined face doesn't
            // turn merely because its nose is lower than its eyes.
            let x = nose.x - (a.midX + b.midX) / 2, y = nose.y - (a.midY + b.midY) / 2
            let offset = (x*dx + y*dy) / (dx*dx + dy*dy) * (dx > 0 ? 1 : -1)
            if abs(yaw) < 0.2 && abs(offset) < 0.12 { turn = .center }
            if abs(yaw) >= 0.2 && (0.08...0.65).contains(abs(offset)) {
                turn = offset < 0 ? .left : .right
            }
        }
        // Reuse the bilateral open-eye and consistent pupil checks.
        guard abs(dy) < 0.2 * abs(dx) else { return }
        gaze = Self.horizontalGaze(yaw: yaw, eyes: eyes)
    }

    fileprivate static func horizontalGaze(yaw: Double?, eyes: [(CGRect, Double?)]) -> Horizontal? {
        guard let yaw, abs(yaw) < 0.35 else { return nil }
        let offsets = eyes.compactMap { eye, pupil -> Double? in
            guard eye.height > eye.width * 0.2, let pupil, pupil >= eye.minX, pupil <= eye.maxX
            else { return nil }
            return (pupil - eye.midX) / eye.width
        }
        guard offsets.count == 2, abs(offsets[0] - offsets[1]) < 0.12 else { return nil }
        let x = (offsets[0] + offsets[1]) / 2
        return x < -0.1 ? .left : x > 0.1 ? .right : .center
    }

    static func matches(_ bodies: [PoseDetection], _ boxes: [CGRect]) -> [Int?] {
        let hits = bodies.map { body -> [Int] in
            guard let nose = body.joints["nose"], nose.visibility == "visible" else { return [] }
            return boxes.indices.filter { boxes[$0].contains(CGPoint(x: nose.x, y: 1 - nose.y)) }
        }
        return hits.map { row in
            guard row.count == 1, let i = row.first, hits.filter({ $0.contains(i) }).count == 1 else { return nil }
            return i
        }
    }

    static func estimates(in image: CGImage, bodies: [PoseDetection]) -> [Self?] {
        guard bodies.contains(where: { $0.joints["nose"]?.visibility == "visible" }) else { return [] }
        let request = VNDetectFaceLandmarksRequest()
        request.revision = 3
        let handler = VNImageRequestHandler(cgImage: image)
        do { try handler.perform([request]) } catch { return [] }
        let faces = request.results ?? []
        let size = CGSize(width: image.width, height: image.height)
        return matches(bodies, faces.map(\.boundingBox)).map { index -> Self? in
            guard let index, let marks = faces[index].landmarks else { return nil }
            let face = faces[index]
            func extent(_ region: VNFaceLandmarkRegion2D?) -> CGRect? {
                guard let region, region.pointCount > 0 else { return nil }
                return region.pointsInImage(imageSize: size).reduce(CGRect.null) {
                    $0.union(CGRect(origin: $1, size: .zero))
                }
            }
            guard let l = extent(marks.leftEye), let r = extent(marks.rightEye) else { return nil }
            return Self(confidence: Double(face.confidence), yaw: face.yaw?.doubleValue,
                        roll: face.roll?.doubleValue,
                        nose: extent(marks.nose).map { CGPoint(x: $0.midX, y: $0.midY) },
                        eyes: [(l, extent(marks.leftPupil).map { Double($0.midX) }),
                               (r, extent(marks.rightPupil).map { Double($0.midX) })])
        }
    }
}
