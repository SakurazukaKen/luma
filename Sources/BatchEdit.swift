import Foundation

enum BatchTags: String, CaseIterable {
    case keep = "保留标签", append = "追加标签", remove = "移除标签", replace = "覆盖标签"
}

struct BatchRow {
    let shot: Shot
    let detail: String
    let edits: [RatingChange]
}

struct UndoEntry {
    let shot: Shot
    let edit: RatingChange
    var expected: UUID
    let batch: UUID?

    init(_ shot: Shot, _ edit: RatingChange, batch: UUID? = nil) {
        self.shot = shot
        self.edit = edit
        self.expected = edit.id
        self.batch = batch
    }
}

extension Ratings {
    func batch(_ shots: [Shot], stars: Int? = nil, mode: BatchTags = .keep, tags: [String] = []) throws -> [BatchRow] {
        let fields = Set(tags.map { "tag:" + $0.precomposedStringWithCanonicalMapping })
        guard fields.allSatisfy(PhotoCollection.valid), mode == .keep || mode == .replace || !fields.isEmpty
        else { throw fault("请输入标签，每个标签限 1–80 个可见字符") }
        let source = "Mac · 批量 " + UUID().uuidString
        var seen = Set<String>()
        return try shots.compactMap { shot in
            guard shot.evidence != nil || (mode == .keep && shot.canRate) else {
                return BatchRow(shot: shot, detail: "身份未知", edits: [])
            }
            guard seen.insert(identity(shot)).inserted else { return nil }
            var edits = [RatingChange](), details = [String]()
            if let stars {
                let edit = try change(shot, to: stars, source: source)
                if edit.before.conflict != nil {
                    details.append("评分冲突，跳过")
                } else if stars != edit.before.stars || (stars == 0 && edit.before.choices.isEmpty) {
                    edits.append(edit)
                    details.append(stars == 0 ? "评分 \(edit.before.stars) → 清分" : "评分 \(edit.before.stars) → \(stars)")
                }
            }
            if mode != .keep {
                let photo = identity(shot)
                let existing = identities.fields[photo] ?? []
                let candidates = mode == .replace ? fields.union(existing.filter { $0.hasPrefix("tag:") }) : fields
                for field in candidates.sorted() {
                    let key = RatingChange.key(photo, field)
                    let before = identities.current[key] ?? RatingState(choices: [:])
                    let name = String(field.dropFirst(4))
                    if before.conflict != nil { details.append(name + " 冲突，跳过"); continue }
                    let present = mode != .remove && fields.contains(field)
                    guard present != (before.stars == 1) else { continue }
                    edits.append(RatingChange(id: UUID(), photo: photo, base: identities.version[key] ?? [],
                                              source: source, before: before,
                                              after: RatingState(choices: [source: present ? 1 : 0]), undoOf: nil, field: field,
                                              at: RatingChange.now, offset: identities.clockOffset))
                    details.append((present ? "＋" : "−") + name)
                }
            }
            let detail = details.isEmpty ? "不变" : details.joined(separator: "  ")
            return BatchRow(shot: shot, detail: detail, edits: edits)
        }
    }

    func applyBatch(_ rows: [BatchRow]) throws -> [UndoEntry] {
        let batch = UUID()
        // A preview may stay open while another device is selecting photos.
        let at = RatingChange.now
        let entries = rows.flatMap { row in row.edits.map { draft in
            var edit = draft
            edit.at = at
            edit.offset = identities.clockOffset
            return UndoEntry(row.shot, edit, batch: batch)
        }}
        try identities.appendBatch(entries.map(\.edit))
        return entries
    }
}

extension Ratings {
    func undoBatch(_ entries: [UndoEntry]) throws -> (restored: [RatingChange], conflicts: [String]) {
        let inverses = entries.map { entry in
            let edit = entry.edit, expected = entry.expected
            let photo = identities.corrections.confirmed[edit.photo] ?? edit.photo
            return RatingChange(id: UUID(), photo: photo, base: [expected], source: edit.source,
                         before: edit.after, after: edit.before, undoOf: edit.id, field: edit.field,
                         at: RatingChange.now, offset: identities.clockOffset,
                         localFiles: photo == edit.photo ? edit.localFiles : nil)
        }
        let skipped = try identities.appendBatch(inverses)
        var conflicts = [String]()
        for (entry, inverse) in zip(entries, inverses) where skipped.contains(inverse.id) {
            conflicts.append(entry.shot.main + " · " + (inverse.field.map(PhotoCollection.title) ?? "评分"))
        }
        return (inverses.filter { !skipped.contains($0.id) }, conflicts)
    }
}
