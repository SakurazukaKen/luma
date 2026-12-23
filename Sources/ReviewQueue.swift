import Foundation

// A projection of current evidence. No image, sample, score or candidate is persisted here.
struct ReviewQueue {
    enum Filter: String, CaseIterable {
        case all = "全部", unnamed = "未命名组", similar = "疑似同人", conflict = "作品冲突"
        case cos = "角色候选", unknown = "未知", relocation = "定位待核", low = "低置信"
        case failed = "任务失败", retained = "已保留未知"
    }

    enum Failure: String {
        case semantic = "语义分析", face = "人脸检测", cos = "角色比对"
    }

    struct Item: Identifiable {
        let shot: Shot
        let edit: PeopleEdit?
        var member: FaceMember?
        var candidate: FaceCandidate?
        var relocation: FaceRelocation?
        var filters = Set<Filter>()
        var evidence = [String]()
        var focused = false
        var retained = false
        var failure: Failure?
        var unresolved = false
        var id: String { edit?.id.uuidString ?? member?.id ?? (failure?.rawValue ?? "") + shot.analysisFailureKey }
        var decisionKey: String { edit?.version.uuidString ?? id }
    }

    var rows = [Item]()

    func items(_ filter: Filter) -> [Item] {
        rows.filter { item in
            if filter == .retained { return item.retained }
            return !item.retained && (filter == .all || item.filters.contains(filter))
        }
    }
}

extension Ratings {
    // Local acknowledgement of this precise annotation version or unbound face.
    // A correction creates a new version. It must be considered independently.
    func keepUnknown(_ item: ReviewQueue.Item, access: AnalysisAccess, enabled: Bool = true) throws {
        guard !item.unresolved, access.allows(item.shot), !RecycledCopies(directory: directory).visible([item.shot]).isEmpty,
              try SemanticIndex(directory: directory).policyToken() == access.token else { throw fault("分析范围已变化") }
        if let edit = item.edit {
            guard try people(on: item.shot).contains(edit), try peopleConflict(edit) == nil else {
                throw fault("人物记录已变化或有冲突，请先核对")
            }
        } else {
            let faces = try faceReview([item.shot], access: access)
            guard faces.groups.contains(where: { $0.members.contains { $0.id == item.id && $0.edit == nil } })
            else { throw fault("人脸已变化，请刷新") }
        }
        try peopleSQL(enabled ? "INSERT OR IGNORE INTO review_unknown VALUES (?)" :
                      "DELETE FROM review_unknown WHERE subject=?", [item.decisionKey])
    }

    func reviewQueue(_ photos: [Shot], access: AnalysisAccess, encoder: SemanticEncoder? = nil,
                     faceErrors: [String: String] = [:], flag: StopFlag = StopFlag(),
                     authorized: () throws -> Bool = { true }) throws -> ReviewQueue {
        let index = try SemanticIndex(directory: directory)
        func verify() throws {
            try flag.checkpoint()
            guard try authorized(), try index.policyToken() == access.token else { throw fault("请重新核对分析授权") }
        }
        try verify()
        let visible = RecycledCopies(directory: directory).visible(photos.filter(access.allows))
        let faces = try faceReview(visible, access: access, flag: flag)
        let matches = Dictionary(uniqueKeysWithValues: faces.candidates.map { ($0.id, $0) })
        var rows = [String: ReviewQueue.Item]()
        for group in faces.groups {
            for member in group.members {
                var item = ReviewQueue.Item(shot: member.shot, edit: member.edit, member: member,
                                            candidate: matches[member.id])
                if group.name == nil { item.filters.insert(.unnamed) }
                if item.candidate != nil { item.filters.insert(.similar) }
                if !member.clear { item.filters.insert(.low) }
                item.evidence.append(group.title + String(format: " · 检测分 %.3f", member.detection.confidence))
                rows[item.id] = item
            }
        }

        let catalog = try cosLibrary.entries().indexed, focus = try cosLibrary.focusedWorks()
        let profiles = Dictionary(uniqueKeysWithValues: try profiles().map { ($0.id.uuidString, $0.profile!.cn) })
        let references = try encoder == nil ? [] : cosLibrary.references()
        let refs = Dictionary(references.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var history = CosHistory()
        if let encoder, !refs.isEmpty {
            let matcher = CosMatcher(library: cosLibrary, access: access, encoder: encoder)
            history = try recheckCos(visible, matcher: matcher, markSeen: false, authorized: authorized)
        }
        let suggestions = Dictionary(uniqueKeysWithValues: history.rows.map { ($0.edit.version, $0.suggestions) })
        let pending = Dictionary(uniqueKeysWithValues: faces.pending.map { ($0.edit.version, $0) })
        let issues = Dictionary(history.failures.map { ($0.edit.version, $0) }, uniquingKeysWith: { first, _ in first })
        let service = SemanticService(directory: directory)
        var errors = [String: String]()
        if let progress = try? service.progress(), progress.protection == access.token,
           progress.profile == service.settings?.profile {
            errors = progress.errors ?? [:]
        }
        var seen = Set<String>()
        for shot in visible {
            try flag.checkpoint()
            if !errors.isEmpty || !faceErrors.isEmpty {
                let key = shot.analysisFailureKey
                for (task, reason) in [(ReviewQueue.Failure.semantic, errors[key]), (.face, faceErrors[key])] {
                    if let reason {
                        var failed = ReviewQueue.Item(shot: shot, edit: nil, filters: [.failed],
                                                      evidence: [task.rawValue + " · " + reason], failure: task)
                        failed.unresolved = true
                        rows[task.rawValue + key] = failed
                    }
                }
            }
            guard let frame = annotationFrame(shot), seen.insert(frame).inserted else { continue }
            for edit in try people(on: shot) {
                guard let p = edit.person, p.role == .primary || p.role == .secondary else { continue }
                let relocation = pending[edit.version]
                // Only the copy checked by faceReview is known to still hold these pixels.
                var item = rows[edit.id.uuidString] ??
                    ReviewQueue.Item(shot: relocation?.shot ?? shot, edit: edit, relocation: relocation)
                let saved = p.cos ?? CosSelection()
                let proposal = p.proposal ?? PersonProposal()
                if p.model.isEmpty || saved.work.isEmpty || saved.character.isEmpty { item.filters.insert(.unknown) }
                let labels = [saved.work, saved.character, saved.costume].compactMap { catalog[$0]?.name }
                if !labels.isEmpty { item.evidence.append("已确认 · " + labels.joined(separator: " / ")) }
                if let relocation {
                    item.filters.formUnion([.relocation, .low])
                    item.evidence.insert(relocation.evidence, at: 0)
                }
                if let remote = try peopleConflict(edit) {
                    item.unresolved = true
                    item.filters.insert(.conflict)
                    item.evidence.append("人工版本冲突 · " + remote.source)
                }
                if let name = profiles[proposal.model] {
                    item.filters.insert(.similar)
                    item.evidence.append("人工候选 · 模特 " + name)
                }
                item.focused = focus.contains(saved.work) || focus.contains(proposal.cos.work)
                for id in [proposal.cos.work, proposal.cos.character, proposal.cos.costume] {
                    if let entry = catalog[id] {
                        item.filters.insert(.cos)
                        item.evidence.append("人工候选 · " + entry.type.rawValue + " " + entry.name)
                    }
                }
                if let issue = issues[edit.version], suggestions[edit.version] == nil {
                    item.filters.insert(.failed)
                    item.failure = .cos
                    item.unresolved = true
                    item.evidence.append("角色比对 · " + issue.reason)
                }
                var first = Set<CosEntry.Kind>()
                for hit in suggestions[edit.version] ?? [] {
                    guard let entry = catalog[hit.id], let ref = refs[hit.reference] else { continue }
                    item.filters.insert(.cos)
                    if first.insert(entry.type).inserted {
                        if hit.focused { item.focused = true }
                        if let reason = hit.unknown, reason != .rankOnly { item.filters.insert(.low) }
                        if entry.type == .work && hit.unknown == .tie { item.filters.insert(.conflict) }
                        var combined = saved
                        if entry.type == .work { combined.work = entry.id }
                        if entry.type == .character { combined.character = entry.id }
                        if entry.type == .costume { combined.costume = entry.id }
                        if (try? combined.validate(in: catalog)) == nil { item.filters.insert(.conflict) }
                    }
                    item.evidence.append((hit.focused ? "★ " : "") + entry.type.rawValue + " " + entry.name +
                        String(format: " · %.3f · ", hit.score) + ref.kind.rawValue + " · " + ref.source +
                        (hit.unknown.map { " · " + $0.rawValue } ?? ""))
                }
                rows[item.id] = item
            }
        }
        try verify()
        if encoder != nil, try references.map(\.id) != cosLibrary.references().map(\.id) {
            throw fault("参考授权已变化，请刷新")
        }
        let decisions = Set(try payloads(String.self, "SELECT json_quote(subject) FROM review_unknown"))
        var result = ReviewQueue()
        for var item in rows.values where !item.filters.isEmpty {
            item.retained = decisions.contains(item.decisionKey) && !item.unresolved
            result.rows.append(item)
        }
        result.rows.sort {
            if $0.focused != $1.focused { return $0.focused }
            if $0.shot.id != $1.shot.id { return $0.shot.id < $1.shot.id }
            return $0.id < $1.id
        }
        return result
    }
}
