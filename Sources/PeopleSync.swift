import Foundation

private struct PeoplePage: Decodable {
    let events: [PeopleEdit]
    let reset, complete: Bool
    let receipts: [String]
}

extension Ratings {
    func peopleTransaction(_ work: () throws -> Void) throws {
        try peopleSQL("BEGIN IMMEDIATE")
        do {
            try work()
            try peopleSQL("COMMIT")
        } catch {
            _ = try? peopleSQL("ROLLBACK")
            throw error
        }
    }

    // Local revisions take precedence in the editor until explicitly reconciled.
    func peopleConflict(_ edit: PeopleEdit) throws -> PeopleEdit? {
        let id = [edit.id.uuidString]
        guard let local = try peopleSQL("""
              SELECT payload FROM people_event WHERE entity=? AND pending=1 ORDER BY seq LIMIT 1
              """, id).first,
              let remote = try peopleSQL("""
              SELECT payload FROM people_event WHERE entity=? AND pending=0 ORDER BY seq DESC LIMIT 1
              """, id).first else { return nil }
        return Self.peopleConflict(local: local, remote: remote)
    }

    static func peopleConflict(local: PeopleEdit, remote: PeopleEdit) -> PeopleEdit? {
        // A pending edit made by an older client may refer to the correct
        // revision but omit its colors. Require a choice before resubmitting.
        if remote.version == local.base && (remote.person?.colors == nil || local.person?.colors != nil) {
            return nil
        }
        return remote
    }

    func resolvePeople(_ edit: PeopleEdit, against remote: PeopleEdit, keepLocal: Bool) throws {
        try peopleTransaction {
            let id = [edit.id.uuidString]
            guard try peopleSQL("SELECT payload FROM people_current WHERE entity=?", id).first == edit,
                  try peopleConflict(edit) == remote else { throw fault("冲突版本已变化，请重新打开核对") }
            let first = try peopleSQL("SELECT payload FROM people_event WHERE entity=? AND pending=1 ORDER BY seq LIMIT 1", id).first
            let original = try first?.base.flatMap {
                try peopleSQL("SELECT payload FROM people_event WHERE version=?", [$0.uuidString]).first
            }
            try peopleSQL("UPDATE people_event SET pending=-1 WHERE entity=? AND pending=1", id)
            if keepLocal {
                var person = edit.person
                // On the same subject, keeping a local decision need not
                // roll back independent edits made on another device.
                if let local = person, let shared = remote.person,
                   local.frame == shared.frame, local.box == shared.box {
                    let base = original?.person
                    if var comparison = base, shared.role.isSubject {
                        comparison.pose = local.pose
                        comparison.colors = local.colors
                        if local == comparison { person = shared }
                    }
                    person?.pose = local.pose == nil || local.pose == base?.pose ?
                        shared.pose ?? local.pose : local.pose
                    person?.colors = ManualColors.reconciled(local.colors, shared.colors, base?.colors)
                }
                if person?.cos == nil { person?.cos = remote.person?.cos }
                if person?.proposal == nil, remote.person?.proposal != nil { person?.proposal = PersonProposal() }
                try reapplyPeople(edit, person: person, after: remote)
            }
        }
    }

    // Only called after an explicit reconciliation. On a restored service or
    // a different box we must save the chosen subject before its decision.
    private func reapplyPeople(_ edit: PeopleEdit, person: Occurrence?, after prior: PeopleEdit?) throws {
        var base = prior?.version
        func append(_ value: Occurrence?) throws {
            let revision = PeopleEdit(id: edit.id, version: UUID(), base: base,
                                      profile: edit.profile, person: value, source: "Mac", at: RatingChange.now, offset: identities.clockOffset)
            try appendPeople(revision, pending: true)
            base = revision.version
        }
        guard var value = person else { return try append(nil) }
        let before = prior?.person
        let retained = value.retainedPose(from: before)
        let colors = value.retainedColors(from: before)
        value.pose = value.pose ?? retained
        value.colors = value.colors ?? colors
        if value.pose != retained || value.colors != colors {
            guard value.role.isSubject else { throw fault("请先核对并保存主要或次要人物，再恢复姿势和颜色") }
            if before?.box != value.box || before?.role.isSubject != true {
                var binding = value
                binding.pose = retained
                binding.colors = colors
                try append(binding)
            }
        }
        try append(value)
    }

    // Retain an absent remote revision in the editor. Only revisions created
    // on this Mac for this service are eligible for automatic retransmission.
    static let unownedPeopleRevision = """
        pending=1 AND NOT EXISTS (
            SELECT 1 FROM people_owner o WHERE o.version=people_event.version
                AND (o.service IS NULL OR o.service=(SELECT service FROM people_service))
        )
        """

    func peopleNeedsReview(_ edit: PeopleEdit) throws -> Bool {
        try !peopleSQL("SELECT payload FROM people_event WHERE entity=? AND \(Self.unownedPeopleRevision) LIMIT 1",
                       [edit.id.uuidString]).isEmpty
    }

    func restorePeople(_ edit: PeopleEdit) throws {
        try peopleTransaction {
            let id = [edit.id.uuidString]
            guard try peopleNeedsReview(edit), try peopleConflict(edit) == nil,
                  try peopleSQL("SELECT payload FROM people_current WHERE entity=?", id).first == edit else {
                throw fault("人物记录已变化，请重新打开核对")
            }
            let prior = try peopleSQL("SELECT payload FROM people_event WHERE entity=? AND pending=0 ORDER BY seq DESC LIMIT 1", id).first
            try peopleSQL("UPDATE people_event SET pending=-1 WHERE entity=? AND pending=1", id)
            try reapplyPeople(edit, person: edit.person, after: prior)
        }
    }

    func exchangePeople(_ device: LibraryDevice, frames: Set<String>, flag: StopFlag = StopFlag()) throws {
        let catalog = try cosLibrary.exchange(device, flag: flag).indexed
        let service = device.serviceID
        let journal = try SyncJournal(url, access: .people)
        var prior = try journal.preparePeople(service: service)
        var replacing = prior.service != service || prior.needsColorReplay
        var cursor = replacing ? nil : prior.cursor
        var pull = true
        var blocked = Set<UUID>()
        while !flag.value {
            let batch = try pull ? [] : journal.pendingPeople(frames: frames, blocked: &blocked, flag: flag)
            if flag.value || (!pull && batch.isEmpty) { return }
            guard try journal.peopleCheckpoint() == prior else { throw fault("人物同步进度已变化，请重试") }
            var request = [String: Any]()
            request["cursor"] = cursor
            request["library"] = owner { identities.ratingLibrary?.uuidString.lowercased() }
            request["edits"] = try batch.map {
                try $0.person?.cos?.validate(in: catalog)
                try $0.person?.proposal?.cos.validate(in: catalog)
                var edit = try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) as! [String: Any]
                edit.removeValue(forKey: "source")
                return edit
            }
            request["sentAt"] = RatingChange.now
            let result = try device.call("people.sync", request)
            let page = try JSONDecoder().decode(PeoplePage.self, from: JSONSerialization.data(withJSONObject: result))
            guard page.reset || batch.count == page.receipts.count else { throw fault("人物标注送达状态不明") }
            for edit in page.events { try edit.person?.cos?.validate(in: catalog) }
            if page.reset {
                replacing = true
                cursor = nil
                blocked.removeAll()
            }
            if flag.value { return }
            try journal.stagePeople(page.events, reset: page.reset)
            if let last = page.events.last { cursor = last.version.uuidString }
            if replacing && !page.complete { pull = true; continue }
            if replacing || !page.events.isEmpty {
                prior = try journal.publishPeople(after: prior, replacement: replacing ? service : nil, flag: flag)
                replacing = false
            }
            for (edit, status) in zip(batch, page.receipts) where status != "accepted" {
                blocked.insert(edit.id)
                guard status == "stale" || status == "unavailable" else { throw fault("人物标注未送达，已保留本机记录") }
            }
            pull = !page.complete
        }
    }
}
