import Foundation

struct PoseReferenceLibrary: Equatable {
    var threshold = 4
    var character = "", costume = "", prop = "", tag = ""

    var target: CustomPose?
    var motionDegrees: Int?

    struct Demonstration {
        let snapshot: CustomPose.Snapshot
        let visual: VisualVersion
        let stamps: [FileStamp]
    }

    struct Entry: Identifiable {
        let shot: Shot
        let edit: PeopleEdit
        let stars: Int
        let tags: [String]
        let manual: Bool
        var details = ""
        var id: UUID { edit.id }

        func demonstration(db: Ratings, access: AnalysisAccess, model: URL) throws -> Demonstration {
            let index = try SemanticIndex(directory: db.directory)
            let epoch = try index.analysisGeneration()
            guard let frame = try index.poseFrame(on: shot, access: access),
                  try db.people(on: shot).contains(edit),
                  let pose = try db.subjectPoses(on: shot, verified: frame).first(where: { $0.id == id })
            else { throw fault("人物、画面或授权已变化，请重新检索") }
            let snapshot = try PhotographySearch.demonstration(pose, model: model)
            let stamps = try access.poseStamps(shot)
            guard try index.analysisGeneration() == epoch, try index.policyToken() == access.token else {
                throw fault("分析已清除或授权已变化，请重新检索")
            }
            return Demonstration(snapshot: snapshot, visual: frame.visual, stamps: stamps)
        }
    }

    func search(in photos: [Shot], db: Ratings, access: AnalysisAccess, model: URL,
                excluded: Set<String> = [], flag: StopFlag = StopFlag()) throws -> [Entry] {
        let index = try SemanticIndex(directory: db.directory)
        let epoch = try index.analysisGeneration()
        guard try index.policyToken() == access.token else { throw fault("请重新核对分析权限") }
        let people = try db.personIndex()
        let ratings = RatingSnapshot(db)
        var rules = [PhotoRule]()
        if !PersonIndex.key(character).isEmpty { rules.append(.character(character)) }
        if !PersonIndex.key(costume).isEmpty { rules.append(.costume(costume)) }
        let prop = PersonIndex.key(prop), tag = PersonIndex.key(tag)
        var entries = [UUID: Entry](), candidates = [Shot]()
        for shot in RecycledCopies(directory: db.directory).visible(photos) {
            try flag.checkpoint()
            guard excluded.excludingFolder(shot.folder) == nil,
                  let stars = ratings.knownStars(shot), stars >= max(1,threshold), access.allows(shot),
                  prop.isEmpty || db.collections(shot).contains(where: { PersonIndex.key($0) == "tag:道具:" + prop })
            else { continue }
            let edits = people.matchingSubjects(on: shot, rules: rules)
            guard !edits.isEmpty, let frame = try index.poseFrame(on: shot, access: access) else { continue }
            let before = entries.count
            for pose in try db.subjectPoses(on: shot, verified: frame) {
                guard pose.estimate != nil, let edit = edits.first(where: { $0.id == pose.id }),
                      tag.isEmpty || pose.tags.contains(where: { PersonIndex.key($0) == tag }),
                      entries[edit.id] == nil else { continue }
                entries[edit.id] = Entry(shot: shot, edit: edit, stars: stars, tags: pose.tags, manual: pose.manualTags != nil)
            }
            if entries.count > before { candidates.append(shot) }
        }
        let results: [Entry]
        if let target {
            let search = PhotographySearch(mode: .motion, motionDegrees: motionDegrees)
            let ranked = try search.rank(.custom(target), in: candidates, db: db, access: access, model: model, flag: flag) {
                shot, subject in
                guard let subject else { return false }
                return entries[subject]?.shot.id == shot.id
            }
            results = ranked.hits.compactMap { hit in
                guard let subject = hit.subject, var entry = entries[subject.id] else { return nil }
                entry.details = hit.basis + " · " + hit.details
                return entry
            }
        } else {
            results = entries.values.sorted { ($0.stars, $0.shot.main) > ($1.stars, $1.shot.main) }
        }
        guard try index.analysisGeneration() == epoch, try index.policyToken() == access.token else {
            throw fault("分析已清除或授权已变化，请重新检索")
        }
        return results
    }
}
