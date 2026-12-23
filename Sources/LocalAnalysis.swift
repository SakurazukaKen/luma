import Foundation

enum LocalModule: String, CaseIterable {
    case semantic = "语义", face = "人脸", pose = "人体与姿势", cos = "角色候选"

    var dependencies: String {
        switch self {
        case .semantic: return "当前本机语义模型 · 不含 NAS 镜像"
        case .face: return "SCRFD-10GF 与 LVFace-B · 仅限非商业研究 · 手动清理会移除本机样本标记"
        case .pose: return "系统 Vision · 人体关节和摄影特征"
        case .cos: return "当前本机语义模型、授权参考图、待补全的主次人物 · 候选即时生成，只清理新发现标记"
        }
    }
}

struct LocalAnalysis {
    enum Action {
        case status, retry, rebuild, clear
        enum Prompt { case none, faceEnvironment, confirm }

        func prompt(for module: LocalModule) -> Prompt {
            switch self {
            case .status: return .none
            case .retry, .rebuild: return module == .face ? .faceEnvironment : .confirm
            case .clear: return .confirm
            }
        }
    }

    struct Report {
        let total: Int
        var covered = 0
        var failed = [String: String]()
    }

    let db: Ratings
    let access: AnalysisAccess
    let authorized: () throws -> Bool
    var settings: SemanticSettings?
    var faceRuntime: URL?
    var resources: URL = Bundle.main.resourceURL!

    func run(_ module: LocalModule, _ action: Action, on photos: [Shot],
             progress: (Int, Int) -> Void = { _,_ in }) throws -> Report {
        let index = try SemanticIndex(directory: db.directory, profile: settings?.profile ?? .shared)
        func check() throws {
            guard try authorized(), try index.policyToken() == access.token else { throw fault("授权变化或分析已停止") }
        }
        try check()
        var groups = [String: [Shot]]()
        for (i, shot) in RecycledCopies(directory: db.directory).visible(photos).enumerated() {
            if i % 128 == 0 { try check() }
            guard access.allows(shot) else { continue }
            guard let source = shot.frameVersion else { continue }
            if module == .cos && action != .clear {
                let pending = try db.people(on: shot).contains { edit in
                    guard let p = edit.person, p.role == .primary || p.role == .secondary else { return false }
                    let cos = p.cos ?? CosSelection()
                    return cos.character.isEmpty || cos.work.isEmpty || cos.costume.isEmpty
                }
                guard pending else { continue }
            }
            groups[source, default: []].append(shot)
        }
        var report = Report(total: groups.count)
        let computing = action == .retry || action == .rebuild
        var encoder: SemanticEncoder?
        var faces: FaceEncoder?
        if computing {
            switch module {
            case .semantic, .cos:
                guard let settings, !settings.paused else { throw fault("请先启用并继续本机语义分析") }
                if module == .cos, try db.cosLibrary.references().isEmpty { throw fault("请先授权角色参考图") }
                encoder = try module == .cos
                    ? settings.characterEncoder(resources: resources, access: access)
                    : settings.installation.encoder(resources: resources, access: access)
            case .face:
                let faceRuntime = faceRuntime ?? FaceEncoder.installation
                try FaceEncoder.checkRuntime(faceRuntime, access: access)
                faces = FaceEncoder(runtime: faceRuntime, resources: resources)
            case .pose: break
            }
        }
        try check()
        if action == .clear || (action == .rebuild && module == .semantic) {
            try index.remove(module, sources: Set(groups.keys))
            if action == .clear { return report }
        }
        for (i, group) in groups.enumerated() {
            if computing || i % 128 == 0 { try check() }
            var failure: String?
            for shot in group.value {
                do {
                    let ready = try autoreleasepool {
                        if action != .rebuild {
                            switch module {
                            case .semantic: if try index.contains(group.key) { return true }
                            case .pose: if try index.poseFrame(on: shot, access: access) != nil { return true }
                            case .face: if try index.faceFrame(on: shot, access: access) != nil { return true }
                            case .cos: break // No reusable predictions after edits or grant changes.
                            }
                        }
                        guard computing else { return false }
                        switch module {
                        case .semantic:
                            try index.analyze(shot, access: access, encoder: encoder!, authorized: authorized)
                        case .face:
                            try index.analyzeFaces(shot, access: access, detect: faces!.detect, authorized: authorized)
                        case .pose:
                            try index.analyzePoses(shot, access: access, photography: true, authorized: authorized)
                        case .cos:
                            let matcher = CosMatcher(library: db.cosLibrary, access: access, encoder: encoder!)
                            let checked = try db.recheckCos([shot], matcher: matcher, markSeen: false, authorized: authorized)
                            if let missed = checked.failures.first { throw fault(missed.reason) }
                            return checked.checked > 0
                        }
                        return true
                    }
                    if ready { report.covered += 1; failure = nil; break }
                } catch {
                    try check()
                    if encoder?.available == false || faces?.available == false { throw error }
                    failure = shot.main + " · " + error.localizedDescription
                }
            }
            if let failure { report.failed[group.key] = failure }
            progress(i + 1, report.total)
        }
        try check()
        return report
    }
}
