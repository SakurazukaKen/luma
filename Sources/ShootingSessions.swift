import Foundation

struct ShootingSession: Identifiable {
    struct Frame: Identifiable {
        let shot: Shot
        let time: Date?
        let subjects: [PeopleEdit]
        let rejections, deniedModels: [UUID: Set<String>]
        let clear, blocked: Set<UUID>
        let corrections: [UUID]
        let backgrounds, props: Set<String>
        let background: Photometry.Background?
        var id: String { shot.cacheID }

        private func values(_ field: KeyPath<Occurrence, String>) -> Set<String> {
            Set(subjects.compactMap { $0.person?[keyPath: field] }.filter { !$0.isEmpty })
        }

        var names: Set<String> { values(\.session) }
        private var costumes: Set<String> {
            Set(subjects.compactMap { $0.person?.cos?.costume }.filter { !$0.isEmpty })
        }

        func follows(_ previous: Frame) -> Bool {
            if !names.isEmpty || !previous.names.isEmpty { return names.count == 1 && previous.names == names }
            guard let time, let start = previous.time, time.timeIntervalSince(start) <= 900 else { return false }
            func changed(_ a: Set<String>, _ b: Set<String>) -> Bool {
                !a.isEmpty && !b.isEmpty && a.isDisjoint(with: b)
            }
            if backgrounds.isEmpty, previous.backgrounds.isEmpty,
               let a = background, let b = previous.background,
               abs(a.mean - b.mean) > 0.35 || abs(a.detail - b.detail) > 0.18 { return false }
            let models = values(\.model), prior = previous.values(\.model)
            let incomplete = models.count < subjects.count || prior.count < previous.subjects.count
            return (incomplete || !changed(models, prior))
                && !changed(values(\.look), previous.values(\.look))
                && !changed(costumes, previous.costumes)
                && !changed(backgrounds, previous.backgrounds) && !changed(props, previous.props)
        }
    }
    var frames: [Frame]
    var id: String { frames[0].id }
}

extension Ratings {
    func shootingSessions(_ photos: [Shot], access: AnalysisAccess, flag: StopFlag = StopFlag()) throws -> [ShootingSession] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let index = try SemanticIndex(directory: directory)
        let corrections = try faceCorrections().regions
        var seen = Set<String>(), frames = [ShootingSession.Frame]()
        for shot in RecycledCopies(directory: directory).visible(photos) {
            try flag.checkpoint()
            guard access.allows(shot), let frame = annotationFrame(shot), seen.insert(frame).inserted else { continue }
            let people = try people(on: shot)
            let subjects = people.filter { $0.person?.role == .primary || $0.person?.role == .secondary }
            guard !subjects.isEmpty else { continue }
            var faces = FaceReview()
            if let detections = try index.faceFrame(on: shot, access: access)?.detections {
                faces.add(detections, on: shot, frame: frame, people: people, corrections: corrections[frame] ?? [])
            }
            let visible = faces.sessionFaces
            let rejections = try Dictionary(uniqueKeysWithValues: subjects.map { ($0.id, try cosRejections($0.id)) })
            let blocked = try subjects.filter { try peopleConflict($0) != nil || peopleNeedsReview($0) }
            let scene = SceneMarks(self, on: shot)
            let pose = try index.poseFrame(on: shot, access: access)
            let light = pose?.photometry
            let regions = subjects.compactMap { NormalizedBox($0.person!.box)?.rect }
            let background = light?.model == Photometry.version ? light?.background(excluding: regions) : nil
            frames.append(.init(shot: shot, time: shot.capture?.captured.flatMap(formatter.date),
                                subjects: subjects, rejections: rejections,
                                deniedModels: Dictionary(uniqueKeysWithValues: visible.map { ($0.edit, $0.rejected) }),
                                clear: Set(visible.filter(\.clear).map(\.edit)),
                                blocked: Set(blocked.map(\.id)), corrections: corrections[frame]?.map(\.group) ?? [],
                                backgrounds: scene.backgrounds, props: scene.props,
                                background: background))
        }
        frames.sort { ($0.time ?? .distantFuture, $0.id) < ($1.time ?? .distantFuture, $1.id) }
        var sessions = [ShootingSession]()
        for frame in frames {
            if let last = sessions.last?.frames.last, frame.follows(last) {
                sessions[sessions.count - 1].frames.append(frame)
            } else {
                sessions.append(ShootingSession(frames: [frame]))
            }
        }
        return sessions
    }
}

extension ShootingSession {
    mutating func split(before index: Int) -> Self? {
        guard index > 0, index < frames.count else { return nil }
        let tail = Self(frames: Array(frames[index...]))
        frames.removeSubrange(index...)
        return tail
    }

    mutating func merge(_ next: Self) {
        frames += next.frames
    }
}

struct SessionConfirmation {
    var name: String
    var model = ""
    var cos = CosSelection()

    func vetoed(by rejected: Set<String>) -> Bool {
        !rejected.isDisjoint(with: [cos.work, cos.character, cos.costume])
    }

    func applying(to subject: Occurrence) -> Occurrence {
        var person = subject
        person.session = name
        if !model.isEmpty { person.model = model }
        if cos != CosSelection() {
            var value = person.cos ?? CosSelection()
            if !cos.work.isEmpty { value.work = cos.work }
            if !cos.character.isEmpty { value.character = cos.character }
            if !cos.costume.isEmpty { value.costume = cos.costume }
            person.cos = value
        }
        return person
    }

    func conflicts(with subject: Occurrence) -> Bool {
        let existing = subject.cos ?? CosSelection()
        func different(_ a: String, _ b: String) -> Bool { !a.isEmpty && !b.isEmpty && a != b }
        return different(model, subject.model) || different(cos.work, existing.work)
            || different(cos.character, existing.character) || different(cos.costume, existing.costume)
    }
}

extension ShootingSession {
    struct Representative: Identifiable {
        enum Kind: String, CaseIterable {
            case clear = "清晰", assisted = "场次辅助", conflict = "冲突"
        }
        let frame: Frame
        let edit: PeopleEdit
        let kind: Kind
        let proposed: Occurrence
        var changes: Bool { kind != .conflict && proposed != edit.person }
        var id: UUID { edit.id }
    }

    func representatives(for plan: SessionConfirmation) -> [Representative] {
        var sections = [Representative.Kind: [Representative]]()
        for frame in frames {
            for edit in frame.subjects {
                let duplicate = !plan.model.isEmpty && frame.subjects.contains {
                    $0.id != edit.id && $0.person?.model == plan.model
                }
                let kind: Representative.Kind
                if frame.blocked.contains(edit.id) || plan.vetoed(by: frame.rejections[edit.id] ?? [])
                    || frame.deniedModels[edit.id]?.contains(plan.model) == true
                    || plan.conflicts(with: edit.person!) || duplicate {
                    kind = .conflict
                } else {
                    kind = frame.clear.contains(edit.id) ? .clear : .assisted
                }
                sections[kind, default: []].append(.init(frame: frame, edit: edit, kind: kind, proposed: plan.applying(to: edit.person!)))
            }
        }
        return Representative.Kind.allCases.flatMap { sections[$0] ?? [] }
    }
}

extension Ratings {
    // A group portrait contributes one session or none when its people disagree.
    func confirmedSession(on shot: Shot) throws -> String? {
        var names = Set<String>()
        for edit in try people(on: shot) {
            guard let p = edit.person, p.role == .primary || p.role == .secondary, !p.session.isEmpty else { continue }
            guard try peopleConflict(edit) == nil, try !peopleNeedsReview(edit) else { return nil }
            names.insert(p.session)
        }
        return names.count == 1 ? names.first : nil
    }

    func confirmSession(_ session: ShootingSession, _ plan: SessionConfirmation, selected: Set<UUID>,
                        access: AnalysisAccess) throws {
        let rows = session.representatives(for: plan).filter { selected.contains($0.id) }
        guard !rows.isEmpty, rows.count == selected.count, !rows.contains(where: { $0.kind == .conflict }),
              PhotoCollection.validText(plan.name, limit: 160) else {
            throw fault("请核对选择、冲突及场次名称（1–160 字）")
        }
        let photos = rows.map(\.frame.shot)
        guard try SemanticIndex(directory: directory).policyToken() == access.token,
              RecycledCopies(directory: directory).visible(photos).count == photos.count else {
            throw fault("授权或回收状态已变化，请刷新")
        }
        for shot in photos { _ = try access.poseStamps(shot) }
        try peopleTransaction {
            let corrections = try faceCorrections().regions
            var versions = [UUID]()
            for row in rows {
                let prior = row.edit, shot = row.frame.shot
                guard try peopleConflict(prior) == nil, try !peopleNeedsReview(prior) else {
                    throw fault("请先核对共享冲突")
                }
                let person = row.proposed
                if !plan.model.isEmpty {
                    guard (corrections[person.frame]?.map(\.group) ?? []) == row.frame.corrections
                    else { throw fault("人脸分组或否决已变化，请刷新") }
                    guard try !people(on: shot).contains(where: { $0.id != prior.id && $0.person?.model == plan.model })
                    else { throw fault("同一画面不能批量绑定相同模特") }
                }
                if plan.cos != CosSelection() {
                    let rejected = try cosRejections(prior.id)
                    guard !plan.vetoed(by: rejected)
                    else { throw fault("已有否决，请逐人核对") }
                }
                if person == prior.person { continue }
                versions.append(try savePerson(person, on: shot, replacing: prior).version)
            }
            guard !versions.isEmpty else { throw fault("所选人物没有更改") }
            let payload = String(decoding: try JSONEncoder().encode(versions), as: UTF8.self)
            try peopleSQL("INSERT INTO session_batch(payload) VALUES (?)", [payload])
        }
    }

    func undoSession() throws {
        var changed = [UUID]()
        try peopleTransaction {
            guard let versions = try payloads([UUID].self, "SELECT payload FROM session_batch ORDER BY seq DESC LIMIT 1").first
            else { throw fault("没有可撤销的场次确认") }
            for version in versions {
                guard let current = try peopleSQL("SELECT payload FROM people_current WHERE version=?", [version.uuidString]).first,
                      try peopleConflict(current) == nil, try !peopleNeedsReview(current),
                      let base = current.base,
                      let before = try peopleSQL("SELECT payload FROM people_event WHERE version=?", [base.uuidString]).first,
                      before.id == current.id, before.person != nil else {
                    throw fault("人物记录已变化，本批未撤销")
                }
                try appendPeople(PeopleEdit(id: current.id, version: UUID(), base: version, profile: nil,
                                            person: before.person, source: "Mac", at: RatingChange.now, offset: identities.clockOffset), pending: true)
                changed.append(current.id)
            }
            try peopleSQL("DELETE FROM session_batch WHERE seq=(SELECT MAX(seq) FROM session_batch)")
        }
        for id in changed { NotificationCenter.default.post(name: .cosHistoryInvalidated, object: id) }
    }
}
