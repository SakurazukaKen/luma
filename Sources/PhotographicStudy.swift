import Foundation
import CoreGraphics

struct PhotographicStudy {
    let visual: VisualVersion
    let light: Photometry
    let subjects: [Subject]
    var background: Photometry.Background? { light.background(excluding: subjects.map(\.region)) }

    struct Subject {
        enum Framing: String { case full = "全身", half = "半身", close = "特写" }
        let id: UUID
        let region: CGRect
        let framing: Framing?
        let viewpoint: String?
        var edges: [String] {
            [(region.minX, "左"), (region.minY, "上"), (1-region.maxX, "右"), (1-region.maxY, "下")]
                .filter { $0.0 < 0.02 }.map { $0.1 }
        }
        var position: String { Self.position(at: region.midX) }
        static func position(at x: Double) -> String { x < 0.4 ? "左侧" : x > 0.6 ? "右侧" : "中央" }

        init(_ pose: SubjectPose) {
            id = pose.id
            let b = pose.box
            region = CGRect(x: b[0], y: b[1], width: b[2]-b[0], height: b[3]-b[1])
            switch pose.estimate?.facing {
            case "近正面": viewpoint = "人物前方"
            case "近背面": viewpoint = "人物后方"
            case "近侧面": viewpoint = "人物侧方"
            default: viewpoint = nil
            }
            let joints = pose.estimate?.joints ?? [:]
            func visible(_ name: String) -> Bool { joints[name]?.visibility == "visible" }
            func either(_ part: String) -> Bool { visible("left" + part) || visible("right" + part) }
            let head = visible("nose") || either("Ear") || either("Eye")
            if !head || !either("Shoulder") { framing = nil }
            else if either("Ankle") { framing = .full }
            else if region.maxY <= 0.98 { framing = nil }
            else if either("Hip") || either("Knee") { framing = .half }
            else { framing = .close }
        }
    }
}

extension Ratings {
    func photography(on shot: Shot, access: AnalysisAccess) throws -> PhotographicStudy? {
        guard access.allows(shot), SemanticIndex.exists(in: directory),
              let frame = try SemanticIndex(directory: directory).poseFrame(on: shot, access: access)
        else { return nil }
        return try photography(on: shot, verified: frame)
    }

    func photography(on shot: Shot, verified frame: PoseFrame) throws -> PhotographicStudy? {
        guard let light = frame.photometry, light.model == Photometry.version else { return nil }
        let subjects = try subjectPoses(on: shot, verified: frame).map(PhotographicStudy.Subject.init)
        return PhotographicStudy(visual: frame.visual, light: light, subjects: subjects)
    }
}

// Never draw frame-specific annotations on a browsing preview. The original
// used for analysis can differ in crop and even orientation from a preview.
struct PhotographyPreview {
    enum Layer: String, CaseIterable {
        case thirds = "三分线", regions = "区域", directions = "方向"
    }
    let frame: PoseFrame
    let stamps: [FileStamp]
    let image: CGImage
    var layers: Set<Layer> = []
}
