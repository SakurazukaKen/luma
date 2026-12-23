import Foundation

// Read only the axes requested by this comparison. A missing key is never a
// negative example. Keep multi-tag poses and group portraits as single units.
struct PreferenceEvidence {
    let db: Ratings
    let people: PersonIndex
    let axes: Set<PreferenceAxis>
    let access: AnalysisAccess?
    let models, characters: [String: String]
    let index: SemanticIndex?
    let sources: Set<String>?
    let epoch: Int64?

    init(db: Ratings, axes: Set<PreferenceAxis>, access: AnalysisAccess?) throws {
        self.db = db
        self.axes = axes
        self.access = access
        people = try db.personIndex()
        models = try Dictionary(uniqueKeysWithValues: db.profiles().compactMap { edit in
            edit.profile.map { (edit.id.uuidString, $0.cn) }
        })
        characters = try db.cosLibrary.entries().indexed.mapValues(\.name)
        index = try axes.contains(where: \.visual) && access != nil && SemanticIndex.exists(in: db.directory)
            ? SemanticIndex(directory: db.directory) : nil
        epoch = try index?.analysisGeneration()
        sources = try index?.poseSources(flag: StopFlag())
    }

    func validate() throws {
        if let index, try index.analysisGeneration() != epoch || (try index.policyToken()) != access?.token {
            throw fault("分析或授权已变化，请重新打开统计")
        }
    }

    func read(_ shot: Shot) throws -> [PreferenceAxis: PreferenceKey] {
        var keys = [PreferenceAxis: PreferenceKey]()
        let subjects = people.subjects(shot)
        if !subjects.isEmpty, let name = try db.confirmedSession(on: shot) { keys[.session] = .session(name) }
        for axis in axes {
            switch axis {
            case .focal: keys[axis] = .focal(shot.capture?.focalLength)
            case .equivalent: keys[axis] = .equivalent(shot.capture?.equivalent)
            case .camera: keys[axis] = .camera(shot.capture?.camera)
            case .year: keys[axis] = .year(shot.capture?.day.map { String($0.prefix(4)) })
            default: break
            }
        }
        func record(_ axis: PreferenceAxis, _ value: String?) {
            if let value { keys[axis] = .feature(axis, [value], value) }
        }
        // Geometry in the photography inspector is explicitly low confidence.
        if axes.contains(.angle) {
            record(.angle, SceneMarks(db, on: shot).pitch?.rawValue)
        }
        var frame: PoseFrame?
        if let access, access.allows(shot), let source = shot.frameVersion, sources?.contains(source) == true {
            frame = try index?.poseFrame(on: shot, access: access)
            if let light = frame?.photometry, light.model == Photometry.version {
                record(.light, light.lightBias)
            }
        }
        guard !subjects.isEmpty, !axes.isDisjoint(with: [.model, .character, .pose, .composition]) else { return keys }
        for subject in subjects {
            guard let edit = subject.edit, try db.peopleConflict(edit) == nil, try !db.peopleNeedsReview(edit)
            else { return keys }
        }
        // Preserve who played whom in a group portrait, even when the same
        // models swap roles. Never treat a proposal as a confirmed link.
        let pairs = subjects.map { ($0.confirmed(.model), $0.confirmed(.character)) }.sorted { $0 < $1 }
        if pairs.allSatisfy({ models[$0.0] != nil }) {
            keys[.model] = .feature(.model, pairs.map { $0.0 }, pairs.compactMap { models[$0.0] }.joined(separator: " + "))
        }
        if pairs.allSatisfy({ characters[$0.1] != nil }) {
            let ids = pairs.count == 1 ? [pairs[0].1] : pairs.flatMap { [$0.0, $0.1] }
            let labels = pairs.map { model, character in
                (pairs.count == 1 ? "" : (models[model] ?? "未知") + " 饰 ") + characters[character]!
            }
            keys[.character] = .feature(.character, ids, labels.joined(separator: " + "))
        }
        if axes.contains(.composition) {
            let positions = subjects.compactMap { $0.edit?.person?.box }.map { box in
                PhotographicStudy.Subject.position(at: (box[0] + box[2]) / 2)
            }
            record(.composition, positions.sorted().joined(separator: " + "))
        }
        if axes.contains(.pose), let frame, subjects.count == 1,
           let pose = try db.subjectPoses(on: shot, verified: frame).first, !pose.preferenceTags.isEmpty {
            let tags = pose.preferenceTags.sorted()
            keys[.pose] = .feature(.pose, tags, tags.joined(separator: " + "))
        }
        return keys
    }
}

extension PreferenceScope {
    struct Mannequin {
        let edit: PeopleEdit
        let comparison: PoseComparison
    }

    func mannequin(on shot: Shot) throws -> Mannequin {
        let directory = url.deletingLastPathComponent()
        guard let access, access.allows(shot), SemanticIndex.exists(in: directory)
        else { throw fault("请核对分析权限并先分析本图") }
        let comparison = try SemanticIndex(directory: directory).poseComparison(on: shot, access: access)
        let db = try Ratings(url)
        let poses = try db.subjectPoses(on: shot, verified: comparison.frame)
        guard let pose = poses.first(where: { $0.estimate != nil }),
              let edit = try db.people(on: shot).first(where: { $0.id == pose.id && $0.person?.box == pose.box }),
              try db.peopleConflict(edit) == nil, try !db.peopleNeedsReview(edit)
        else { throw fault("无法定位拍摄主体，请先核对人物框和姿势") }
        return Mannequin(edit: edit, comparison: comparison)
    }
}
