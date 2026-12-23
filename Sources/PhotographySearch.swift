import Foundation
import JavaScriptCore
import simd

// Use the same camera compensation and fixed proportions as the Mac viewer.
// Keep the context on one query queue. Missing limbs never enter the distance.
private struct Mannequin {
    let body: [String: [Double]]
    let sources: [String: String]? // nil only for an explicitly requested synthetic target

    final class Fitter {
        let fit: JSValue
        init(_ model: URL) throws {
            let script = try String(contentsOf: model, encoding: .utf8)
            guard let context = JSContext() else { throw fault("无法载入白模拟合") }
            // fromPhoto uses the fixed rig only. Supply an empty mesh list for
            // split scripts. An embedded PoseFemale declaration shadows it.
            context.setObject([String](), forKeyedSubscript: "PoseFemale" as NSString)
            guard let function = context.evaluateScript(script + "\nPoseModel.fromPhoto"),
                  context.exception == nil, !function.isUndefined else { throw fault("无法载入白模拟合") }
            fit = function
        }

        func projection(_ pose: SubjectPose) throws -> JSValue? {
            guard let estimate = pose.estimate, let image = pose.visual else { return nil }
            let joints = try JSONSerialization.jsonObject(with: JSONEncoder().encode(estimate.joints))
            let input: [String: Any] = ["joints": joints, "width": image.width, "height": image.height]
            fit.context.exception = nil
            guard let value = fit.call(withArguments: [input]), fit.context.exception == nil else { return nil }
            return value
        }

        func estimate(_ pose: SubjectPose) throws -> Mannequin? {
            guard let value = try projection(pose),
                  let body = value.forProperty("body")?.toDictionary() as? [String: [Double]],
                  let sources = value.forProperty("sources")?.toDictionary() as? [String: String] else { return nil }
            return Mannequin(body: body, sources: sources)
        }
    }

    private func direction(_ start: String, _ end: String) -> SIMD3<Double>? {
        guard sources == nil || (sources?[start] == "original" && sources?[end] == "original"),
              let a = body[start], let b = body[end], a.count == 3, b.count == 3 else { return nil }
        return simd_normalize(SIMD3<Double>(b) - SIMD3<Double>(a))
    }

    func compare(_ other: Self) -> (degrees: Double, count: Int)? {
        var degrees = [Double]()
        for side in ["left", "right"] {
            for (a,b) in [("Shoulder","Elbow"), ("Elbow","Wrist"), ("Hip","Knee"), ("Knee","Ankle")] {
                guard let x = direction(side+a, side+b), let y = other.direction(side+a, side+b) else { continue }
                degrees.append(acos(max(-1, min(1, simd_dot(x,y)))) * 180 / .pi)
            }
        }
        guard degrees.count >= 4 else { return nil }
        return (degrees.reduce(0,+) / Double(degrees.count), degrees.count)
    }
}

struct PhotographySearch: Equatable {
    enum Mode: String, CaseIterable {
        case composition = "二维构图", light = "光影", camera = "相近机位", motion = "三维动作"
    }
    enum Reference {
        case photo(Shot), temporary(URL), custom(CustomPose)
    }
    struct Hit {
        let shot: Shot
        let subject: PhotographicStudy.Subject?
        let distance: Double
        let basis, details: String
    }
    struct Results {
        var hits = [Hit]()
        let referenceDetails: [String]
        var eligible = 0, analyzed = 0
    }
    var mode: Mode
    var person = 0
    var framingSteps, cameraSteps, motionDegrees: Int?

    // Keep the camera, projected joints and frame identifiers out of the demo.
    static func demonstration(_ pose: SubjectPose, model: URL) throws -> CustomPose.Snapshot {
        let fitter = try Mannequin.Fitter(model)
        guard let result = try fitter.projection(pose),
              let body = result.forProperty("body")?.toDictionary() as? [String: [Double]],
              let sources = result.forProperty("sources")?.toDictionary() as? [String: String],
              let evidence = result.forProperty("evidence")?.toDictionary() else {
            throw fault("无法定位此人，请核对人物框、双肩及髋部")
        }
        let bytes = try JSONSerialization.data(withJSONObject: evidence)
        let rows = try JSONDecoder().decode([String: CustomPose.Evidence].self, from: bytes)
        return .init(initial: body, body: body, sources: sources, evidence: rows, manual: [], mirrored: false)
    }

    private struct Sample {
        let subject: PhotographicStudy.Subject?
        let mannequin: Mannequin?
        let light: Photometry?

        var details: String {
            let framing = subject?.framing?.rawValue ?? "未知"
            let position = subject.map { "\($0.position) · 框高 \(Int($0.region.height * 100))%" } ?? "主体位置未知"
            let pitch = light?.camera.pitch?.rawValue ?? "俯仰未知"
            let viewpoint = subject?.viewpoint ?? "方位未知"
            let tilt = light?.camera.rollDegrees.map { String(format: "%.1f°", $0) } ?? "未知"
            return "\(position) · 景别\(framing) · \(pitch) · \(viewpoint) · 倾斜\(tilt)"
        }
    }

    private func compare(_ anchor: Sample, _ candidate: Sample, shot: Shot) -> Hit? {
        let subject = candidate.subject
        func steps<T: Equatable>(_ a: T?, _ b: T?, _ values: [T]) -> Int? {
            guard let a, let b, let i = values.firstIndex(of: a), let j = values.firstIndex(of: b) else { return nil }
            return abs(i - j)
        }
        if let framingSteps {
            guard let gap = steps(anchor.subject?.framing, subject?.framing, [.full,.half,.close]),
                  gap <= framingSteps else { return nil }
        }
        let pitch = steps(anchor.light?.camera.pitch, candidate.light?.camera.pitch, [.up,.level,.down])
        let view = steps(anchor.subject?.viewpoint, subject?.viewpoint, ["人物前方","人物侧方","人物后方"])
        if let cameraSteps {
            guard let pitch, let view, max(pitch, view) <= cameraSteps else { return nil }
        }
        var angle: (degrees: Double, count: Int)?
        if let other = candidate.mannequin { angle = anchor.mannequin?.compare(other) }
        if let motionDegrees {
            guard let angle, angle.count == 8, angle.degrees <= Double(motionDegrees) else { return nil }
        }
        func hit(_ distance: Double, _ basis: String) -> Hit {
            var explanation = basis
            if mode != .motion, let angle {
                explanation += String(format: " · 动作平均差 %.1f°", angle.degrees)
            }
            return Hit(shot: shot, subject: subject, distance: distance, basis: explanation, details: candidate.details)
        }
        switch mode {
        case .light:
            guard let a = anchor.light, let b = candidate.light else { return nil }
            let difference = abs(a.brightness - b.brightness) + abs(a.contrast - b.contrast)
            let gradients = abs(a.horizontal - b.horizontal) + abs(a.vertical - b.vertical)
            let color = abs(a.warmBias - b.warmBias) + abs(a.saturation - b.saturation)
            return hit(difference + gradients + color / 2,
                       String(format: "亮度 %.0f%% · 反差 %.0f%% · ", b.brightness*100, b.contrast*100) + b.lightBias + " · " + b.color)
        case .camera:
            guard pitch != nil || view != nil else { return nil }
            let count = (pitch == nil ? 0 : 1) + (view == nil ? 0 : 1)
            let difference = (pitch ?? 0) + (view ?? 0)
            return hit(Double(difference)/Double(count) + (count == 1 ? 0.5 : 0),
                       "俯仰和方位共差 \(difference) 档 · 可比 \(count)/2 项")
        case .composition:
            guard let a = anchor.subject?.region, let b = subject?.region else { return nil }
            let offset = hypot(a.midX - b.midX, a.midY - b.midY)
            let size = hypot(a.width - b.width, a.height - b.height)
            return hit(offset + size, String(format: "归一化中心差 %.2f · 尺寸差 %.2f", offset, size))
        case .motion:
            guard let angle else { return nil }
            let distance = angle.degrees + 10 * Double(8 - angle.count)
            return hit(distance, String(format: "估计方向平均差 %.1f° · 可比肢段 %d/8", angle.degrees, angle.count))
        }
    }

    // Source is the visible result of SearchScope, including its strict filters.
    func rank(_ reference: Reference, in photos: [Shot], db: Ratings, access: AnalysisAccess,
              model: URL, flag: StopFlag = StopFlag(),
              include: (Shot, UUID?) throws -> Bool = { _,_ in true }) throws -> Results {
        try flag.checkpoint()
        let index = try SemanticIndex(directory: db.directory)
        let epoch = try index.analysisGeneration()
        guard try index.policyToken() == access.token else { throw fault("请重新同步共享授权") }
        let fitter = mode == .motion || motionDegrees != nil ? try Mannequin.Fitter(model) : nil
        func samples(_ subjects: [SubjectPose], light: Photometry?) throws -> [Sample] {
            if subjects.isEmpty { return [Sample(subject: nil, mannequin: nil, light: light)] }
            return try subjects.map {
                Sample(subject: PhotographicStudy.Subject($0), mannequin: try fitter?.estimate($0), light: light)
            }
        }
        func library(_ shot: Shot) throws -> [Sample] {
            guard let frame = try index.poseFrame(on: shot, access: access) else { return [] }
            let light = frame.photometry?.model == Photometry.version ? frame.photometry : nil
            return try samples(db.subjectPoses(on: shot, verified: frame), light: light)
        }

        let anchors: [Sample]
        var excludedFrame: String?
        switch reference {
        case .photo(let original):
            excludedFrame = original.frameVersion
            anchors = try library(original)
        case .custom(let pose):
            _ = try pose.encoded()
            let target = Mannequin(body: pose.snapshot.body, sources: nil)
            anchors = [Sample(subject: nil, mannequin: target, light: nil)]
        case .temporary(let url):
            let input = try access.temporaryInput(url)
            let w = input.version.width, h = input.version.height
            let subjects = try PoseDetection.analyze(input.image).compactMap { detection -> SubjectPose? in
                guard let r = detection.bounds(width: w, height: h) else { return nil }
                let box = [r.minX / Double(w), r.minY / Double(h), r.maxX / Double(w), r.maxY / Double(h)]
                return SubjectPose(id: UUID(), box: box, visual: input.version, model: PoseDetection.version,
                                   estimate: detection, manualTags: nil, solo: false)
            }.sorted { $0.box[0] < $1.box[0] }
            anchors = try samples(subjects, light: Photometry.analyze(input.image))
        }
        guard anchors.indices.contains(person) else { throw fault("参考图或主体不可用，请先核验并分析画面") }
        let anchor = anchors[person]
        var result = Results(referenceDetails: anchors.map(\.details))
        let known = photos.count > 1024 ? try index.poseSources(flag: flag) : nil
        for shot in photos {
            guard access.allows(shot), excludedFrame == nil || shot.frameVersion != excludedFrame else { continue }
            try flag.checkpoint()
            result.eligible += 1
            guard let source = shot.frameVersion, known?.contains(source) != false else { continue }
            let candidates = try autoreleasepool { try library(shot) }
            if !candidates.isEmpty { result.analyzed += 1 }
            let hits = try candidates.compactMap { sample in
                try include(shot, sample.subject?.id) ? compare(anchor, sample, shot: shot) : nil
            }
            if let hit = hits.min(by: { $0.distance < $1.distance }) { result.hits.append(hit) }
        }
        result.hits.sort { $0.distance < $1.distance }
        try flag.checkpoint()
        guard try index.analysisGeneration() == epoch, try index.policyToken() == access.token else {
            throw fault("分析已清除或授权已变化，请重新检索")
        }
        return result
    }
}
