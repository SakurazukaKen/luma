import Foundation

struct SubjectPose: Identifiable, Codable {
    let id: UUID
    let box: [Double]
    let visual: VisualVersion?
    let model: String?
    let estimate: PoseDetection?
    let manualTags: [String]?
    let solo: Bool

    var tags: [String] { manualTags ?? estimate?.tags ?? [] }
    var preferenceTags: [String] {
        guard solo else { return [] }
        return manualTags ?? estimate?.preferenceTags ?? []
    }
}

extension Ratings {
    private func poseKey(_ edit: PeopleEdit) throws -> [String] {
        guard let person = edit.person, person.valid, person.role.isSubject
        else { throw fault("请先保存主要或次要人物框") }
        let box = String(decoding: try JSONEncoder().encode(person.box), as: UTF8.self)
        return [person.frame, edit.id.uuidString, box]
    }

    func localPoseTags(for edit: PeopleEdit) throws -> [String]? {
        // The current and private revisions may be on separate branches
        // after reconciliation. Require a common ancestor without crossing
        // a box change on either branch, even within a single replay page.
        try payloads([String].self, """
            WITH RECURSIVE binding(branch,version) AS (
              SELECT 0,?4
              UNION
              SELECT 1,e.version FROM person_pose_binding p JOIN people_event e USING(version)
              WHERE p.entity=?2 AND json_extract(e.payload,'$.person.box')=?3
              UNION
              SELECT b.branch,prior.version FROM binding b
                JOIN people_event current ON current.version=b.version
                JOIN people_event prior ON prior.version=json_extract(current.payload,'$.base')
              WHERE prior.frame=?1 AND prior.entity=?2 AND json_extract(prior.payload,'$.person.box')=?3
            )
            SELECT payload FROM person_pose WHERE frame=?1 AND entity=?2 AND box=?3
              AND EXISTS (SELECT 1 FROM binding GROUP BY version HAVING count(*)=2)
            """, poseKey(edit) + [edit.version.uuidString]).first
    }

    // Existing local confirmations never leave this Mac on their own. Only an
    // explicit shared edit replaces the local override and queues a revision.
    @discardableResult
    func confirmPoseTags(_ tags: [String]?, for edit: PeopleEdit, on shot: Shot,
                         sharing: Bool = false) throws -> PeopleEdit {
        let decision = ManualPose(subject: edit.id, tags: tags)
        guard decision.valid else { throw fault("请填写最多 16 个不重复的姿势标签，每个最多 40 字，不能包含路径") }
        let key = try poseKey(edit)
        var saved = edit
        try peopleTransaction {
            guard try people(on: shot).contains(edit) else { throw fault("人物或画面已变化，请重新核对") }
            if sharing {
                guard var person = edit.person, person.frame == shot.annotationVersion,
                      try peopleConflict(edit) == nil, try !peopleNeedsReview(edit)
                else { throw fault("请先核对共享人物、画面及版本冲突") }
                person.pose = decision
                saved = PeopleEdit(id: edit.id, version: UUID(), base: edit.version,
                                   profile: nil, person: person, source: "Mac", at: RatingChange.now, offset: identities.clockOffset)
                try appendPeople(saved, pending: true)
            }
            if !sharing, let tags {
                let data = String(decoding: try JSONEncoder().encode(tags), as: UTF8.self)
                try payloads([String].self, "INSERT OR REPLACE INTO person_pose VALUES(?,?,?,?)", key + [data])
                try peopleSQL("INSERT OR REPLACE INTO person_pose_binding VALUES(?,?)",
                              [edit.id.uuidString, edit.version.uuidString])
            } else if !sharing || tags != nil {
                try payloads([String].self, "DELETE FROM person_pose WHERE frame=? AND entity=? AND box=?", key)
                try peopleSQL("DELETE FROM person_pose_binding WHERE entity=?", [edit.id.uuidString])
            }
        }
        return saved
    }

    func subjectPoses(on shot: Shot, access: AnalysisAccess?) throws -> [SubjectPose] {
        var frame: PoseFrame?
        if let access, access.allows(shot), SemanticIndex.exists(in: directory) {
            frame = try SemanticIndex(directory: directory).poseFrame(on: shot, access: access)
        }
        return try subjectPoses(on: shot, verified: frame)
    }

    // Call on the owner queue after checking the asynchronous read is still authorized.
    func subjectPoses(on shot: Shot, verified frame: PoseFrame?) throws -> [SubjectPose] {
        guard frame == nil || frame?.source == shot.frameVersion else { throw fault("画面已变化") }
        let subjects = try people(on: shot).filter { $0.person?.role.isSubject == true }
        let boxes = subjects.map { $0.person!.box }
        let matched = PoseDetection.matched(frame?.detections ?? [], to: boxes,
            width: frame?.visual.width ?? 0, height: frame?.visual.height ?? 0)
        let solo = subjects.count == 1 && (frame?.detections.count ?? 0) <= 1
        return try subjects.indices.map { i in
            let manual = try localPoseTags(for: subjects[i]) ?? subjects[i].person?.pose?.tags
            return SubjectPose(id: subjects[i].id, box: boxes[i], visual: frame?.visual,
                        model: frame?.model, estimate: matched[i], manualTags: manual, solo: solo)
        }
    }
}
