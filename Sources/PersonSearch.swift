import Foundation

extension PhotoRule {
    enum PersonField: Hashable {
        case model, work, character, costume, together
        case color(KeyPath<ManualColors, [String]?>), pose

        var isObservation: Bool {
            switch self {
            case .color, .pose: return true
            default: return false
            }
        }
    }
    var person: (PersonField, String)? {
        switch self {
        case .model(let name): return (.model, name)
        case .work(let name): return (.work, name)
        case .character(let name): return (.character, name)
        case .costume(let name): return (.costume, name)
        case .together(let name): return (.together, name)
        case .hair(let name): return (.color(\.hair), name)
        case .clothing(let name): return (.color(\.clothing), name)
        case .iris(let name): return (.color(\.iris), name)
        case .pose(let tag): return (.pose, tag)
        default: return nil
        }
    }
}

extension PhotoSearch {
    var usesPeople: Bool { (include + exclude).contains { $0.person != nil } }
}

// Resolve against this snapshot only. In particular an alternative title
// pending review, a library link or a different frame is not an observation.
struct PersonIndex {
    typealias Field = PhotoRule.PersonField
    typealias Rule = (Field, String)
    struct Subject {
        let edit: PeopleEdit?
        // Keep private decisions out of PeopleEdit and all candidate evidence.
        var poseTags: [String]?
        var options = [Field: [String: String]]()

        func confirmed(_ field: Field) -> String {
            guard let p = edit?.person else { return "" }
            switch field {
            case .model, .together: return p.model
            case .work: return p.cos?.work ?? ""
            case .character: return p.cos?.character ?? ""
            case .costume: return p.cos?.costume ?? ""
            case .color, .pose: return "" // Observations have no catalog ID.
            }
        }
    }
    let corrections: PhotoCorrections
    var frames = [String: [Subject]]()
    var models = [String: Set<String>]()
    var entries = [String: Set<String>]()
    var catalog = [String: CosEntry]()

    static func key(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCompatibilityMapping.lowercased()
    }

    func subjects(_ shot: Shot) -> [Subject] {
        guard let frame = corrections.annotationFrame(shot) else { return [] }
        return frames[frame] ?? []
    }

    func matchingSubjects(on shot: Shot, rules: [PhotoRule]) -> [PeopleEdit] {
        let criteria = rules.compactMap(\.person)
        guard rules.count == criteria.count, !criteria.contains(where: { $0.0 == .together }) else { return [] }
        return subjects(shot).compactMap { subject in
            evaluate(criteria, [subject], any: false, candidates: false, excluded: false) != nil ? subject.edit : nil
        }
    }

    func matches(_ rules: [Rule], on shot: Shot, any: Bool, candidates: Bool, excluded: Bool = false) -> Bool {
        evaluate(rules, subjects(shot), any: any, candidates: candidates, excluded: excluded) != nil
    }

    func evidence(_ search: PhotoSearch, on shot: Shot) -> [String] {
        let people = subjects(shot)
        let positive = evaluate(search.include.compactMap(\.person), people, any: search.any,
                                candidates: true, excluded: false) ?? []
        let negative = evaluate(search.exclude.compactMap(\.person), people, any: false,
                                candidates: true, excluded: true) ?? []
        return Array(Set(positive + negative)).sorted()
    }

    // nil = no match, empty = confirmed, otherwise return the evidence needed for this match.
    private func evaluate(_ rules: [Rule], _ subjects: [Subject], any: Bool, candidates: Bool,
                          excluded: Bool) -> [String]? {
        guard !subjects.isEmpty else { return nil }
        // A candidate cannot override another confirmed field, even in a
        // one-field query. Check combinations again for multi-field queries.
        func compatible(_ subject: Subject, _ selected: [Field: String]) -> Bool {
            let selection = CosSelection(work: selected[.work] ?? subject.confirmed(.work),
                                         character: selected[.character] ?? subject.confirmed(.character),
                                         costume: selected[.costume] ?? subject.confirmed(.costume))
            return (try? selection.validate(in: catalog)) != nil
        }
        func values(_ subject: Subject, _ field: Field) -> [String: String] {
            if case .color(let part) = field {
                let names = subject.edit?.person?.colors?[keyPath: part] ?? []
                return Dictionary(names.map { (ManualColors.key($0), "") }, uniquingKeysWith: { first, _ in first })
            }
            let id = subject.confirmed(field)
            if !id.isEmpty { return [id: ""] }
            guard candidates, let options = subject.options[field] else { return [:] }
            return options.filter { field == .model || compatible(subject, [field: $0.key]) }
        }
        func together(_ value: String) -> [String]? {
            var seen = Set<String>(), notes = [String]()
            let parts = value.components(separatedBy: "+")
            guard (2...12).contains(parts.count) else { return nil }
            for part in parts {
                let key = Self.key(part)
                var found = [String: String]()
                for subject in subjects {
                    for (id, note) in values(subject, .model) where models[id]?.contains(key) == true {
                        found[id] = note
                    }
                }
                guard found.count == 1, let (id, note) = found.first, seen.insert(id).inserted else { return nil }
                if !note.isEmpty { notes.append(note) }
            }
            return notes
        }
        func match(_ rule: Rule, _ subject: Subject) -> [String]? {
            let (field, value) = rule
            if field == .together { return together(value) }
            if field == .pose { return subject.poseTags?.contains(value) == true ? [] : nil }
            if case .color = field {
                return values(subject, field)[ManualColors.key(value)] == nil ? nil : []
            }
            let key = Self.key(value), names = field == .model ? models : entries
            for (id, note) in values(subject, field) where names[id]?.contains(key) == true {
                return note.isEmpty ? [] : [note]
            }
            return nil
        }
        if excluded {
            var notes = [String]()
            for subject in subjects {
                for rule in rules {
                    let field = rule.0 == .together ? Field.model : rule.0
                    if field == .pose {
                        guard subject.poseTags?.contains(rule.1) == false else { return nil }
                        continue
                    }
                    let known = values(subject, field)
                    guard !known.isEmpty, match(rule, subject) == nil else { return nil }
                    notes += known.values.filter { !$0.isEmpty }
                }
            }
            return notes
        }
        var result: [String]?
        for subject in subjects {
            if !any && candidates {
                let groups = Dictionary(grouping: rules.filter { $0.0 != .together }, by: { $0.0 })
                var combinations: [([Field: String], [String])] = [([:], [])]
                for (field, conditions) in groups {
                    if field.isObservation {
                        // A subject can have several confirmed colors or pose tags.
                        if !conditions.allSatisfy({ match($0, subject) != nil }) {
                            combinations.removeAll()
                            break
                        }
                        continue
                    }
                    let names = field == .model ? models : entries
                    let options = values(subject, field).filter { id, _ in
                        conditions.allSatisfy { names[id]?.contains(Self.key($0.1)) == true }
                    }
                    combinations = combinations.flatMap { selected, notes in
                        options.map { id, note in
                            (selected.merging([field: id]) { _,new in new }, note.isEmpty ? notes : notes + [note])
                        }
                    }
                }
                let joint = rules.filter { $0.0 == .together }
                let jointNotes = joint.compactMap { together($0.1) }
                guard jointNotes.count == joint.count,
                      let hit = combinations.first(where: { compatible(subject, $0.0) }) else { continue }
                let notes = hit.1 + jointNotes.flatMap { $0 }
                if notes.isEmpty { return [] }
                result = Array(Set(notes)).sorted()
                continue
            }
            let matched = rules.compactMap { match($0, subject) }
            if any ? matched.isEmpty : matched.count != rules.count { continue }
            let notes = any ? matched.min { $0.count < $1.count }! : matched.flatMap { $0 }
            if notes.isEmpty { return [] }
            result = Array(Set(notes)).sorted()
        }
        return result
    }
}

extension Ratings {
    func personIndex() throws -> PersonIndex {
        var result = PersonIndex(corrections: identities.corrections)
        let catalog = try cosLibrary.entries().indexed
        result.catalog = catalog
        for entry in catalog.values {
            result.entries[entry.id] = Set(([entry.name] + (entry.aliases ?? [])).map(PersonIndex.key))
        }
        let profiles = try profiles()
        var labels = [String: String]()
        for edit in profiles {
            guard let p = edit.profile, try peopleConflict(edit) == nil, try !peopleNeedsReview(edit) else { continue }
            let aliases = p.aliases.components(separatedBy: CharacterSet(charactersIn: ",，、;；"))
            result.models[edit.id.uuidString] = Set(([p.cn] + aliases).map(PersonIndex.key))
            labels[edit.id.uuidString] = p.cn
        }
        // Most subjects have no private overrides. Only look up a frame/box
        // for those who do, without opening the analysis index.
        let overrides = Set(try payloads(UUID.self, "SELECT json_quote(entity) FROM person_pose_binding"))
        for edit in try peopleSQL("SELECT payload FROM people_current WHERE frame IS NOT NULL ORDER BY entity") {
            guard let p = edit.person else { continue }
            let conflict = try peopleConflict(edit)
            guard p.role.isSubject || conflict?.person?.role.isSubject == true else { continue }
            guard conflict == nil, try !peopleNeedsReview(edit) else {
                // Neither branch can prove a negative while the subject's
                // role or observations are disputed.
                result.frames[p.frame, default: []].append(.init(edit: nil))
                continue
            }
            var subject = PersonIndex.Subject(edit: edit)
            let local = overrides.contains(edit.id) ? try localPoseTags(for: edit) : nil
            subject.poseTags = local ?? p.pose?.tags
            if let proposal = p.proposal {
                let prefix = "人工候选 · " + edit.source + " · "
                if let name = labels[proposal.model] {
                    subject.options[.model] = [proposal.model: prefix + "模特 " + name]
                }
                let fields: [PersonIndex.Field: String] = [.work: proposal.cos.work,
                    .character: proposal.cos.character, .costume: proposal.cos.costume]
                for (field, id) in fields {
                    if let entry = catalog[id] { subject.options[field] = [id: prefix + entry.type.rawValue + " " + entry.name] }
                }
            }
            result.frames[p.frame, default: []].append(subject)
        }
        return result
    }
}

extension Ratings {
    // Rebuild ephemeral evidence on demand. Never persist local predictions in
    // the shared annotation log or consume the reviewer's "new" markers.
    func candidateIndex(_ photos: [Shot], search: PhotoSearch, access: AnalysisAccess, encoder: SemanticEncoder?,
                        flag: StopFlag = StopFlag(), authorized: () throws -> Bool = { true }) throws -> PersonIndex {
        var result = try personIndex()
        guard search.candidates == true, search.usesPeople else { return result }
        let fields = (search.include + search.exclude).compactMap { $0.person?.0 }
        guard try authorized(), try SemanticIndex(directory: directory).policyToken() == access.token
        else { throw fault("请重新核对分析授权") }
        let visible = RecycledCopies(directory: directory).visible(photos.filter(access.allows))
        if fields.contains(.model) || fields.contains(.together) {
            let review = try faceReview(visible, access: access, flag: flag)
            let profiles = try profiles()
            for match in review.candidates {
                let member = match.member
                guard let name = profiles.first(where: { $0.id == match.model })?.profile?.cn else { continue }
                let note = String(format: "AI 人脸候选 · %@ · 相似度 %.3f", name, match.score)
                let options = [match.model.uuidString: note]
                if let edit = member.edit {
                    guard let i = result.frames[member.frame]?.firstIndex(where: { $0.edit == edit }),
                          result.frames[member.frame]?[i].options[.model] == nil else { continue }
                    result.frames[member.frame]?[i].options[.model] = options
                } else {
                    result.frames[member.frame, default: []].append(.init(edit: nil, options: [.model: options]))
                }
            }
        }
        if fields.contains(where: { [.work, .character, .costume].contains($0) }),
           let encoder, try !cosLibrary.references().isEmpty {
            let matcher = CosMatcher(library: cosLibrary, access: access, encoder: encoder)
            let history = try recheckCos(visible, matcher: matcher, markSeen: false, authorized: authorized)
            let catalog = try cosLibrary.entries().indexed
            for row in history.rows {
                guard let frame = row.edit.person?.frame,
                      let i = result.frames[frame]?.firstIndex(where: { $0.edit == row.edit }) else { continue }
                for hit in row.suggestions {
                    guard let entry = catalog[hit.id] else { continue }
                    let field: PersonIndex.Field
                    switch entry.type {
                    case .series: continue
                    case .work: field = .work
                    case .character: field = .character
                    case .costume: field = .costume
                    }
                    let note = "AI 候选 · " + entry.type.rawValue + " " + entry.name +
                        String(format: " · 相似度 %.3f", hit.score) + (hit.unknown.map { " · " + $0.rawValue } ?? "")
                    if result.frames[frame]?[i].options[field]?[entry.id] == nil {
                        result.frames[frame]?[i].options[field, default: [:]][entry.id] = note
                    }
                }
            }
        }
        guard try authorized() else { throw fault("授权已变化") }
        return result
    }
}
