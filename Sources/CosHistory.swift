import Foundation

extension Notification.Name {
    static let cosHistoryInvalidated = Notification.Name("Luma.CosHistoryInvalidated")
}

// Keep previews, pixels and vectors out of the history. A fresh comparison
// supplies evidence when the photographer opens the selected person.
struct CosHistory {
    struct Suggestion: Identifiable {
        let id: String
        let score: Float
        let focused: Bool
        let unknown: CosRanking.Unknown?
        let reference: UUID
    }

    struct Row: Identifiable {
        let shot: Shot
        let edit: PeopleEdit
        let suggestions: [Suggestion]
        var id: UUID { edit.id }
        var labels: [String] { suggestions.map(\.id) }
        var added = Set<String>()
    }

    var rows = [Row]()
    var checked = 0
    struct Failure {
        let shot: Shot
        let edit: PeopleEdit
        let reason: String
    }
    var failures = [Failure]()
}

extension Ratings {
    func cosRejections(_ person: UUID) throws -> Set<String> {
        Set(try payloads(String.self, "SELECT payload FROM cos_rejection WHERE entity=?", [person.uuidString]))
    }

    func rejectCos(_ label: String, for edit: PeopleEdit, on shot: Shot, rejected: Bool = true) throws {
        guard try people(on: shot).contains(edit), let entry = try cosLibrary.entries().indexed[label],
              entry.type != .series else { throw fault("人物或候选已变化，请重新核对") }
        let value = String(decoding: try JSONEncoder().encode(label), as: UTF8.self)
        try peopleSQL(rejected ? "INSERT OR IGNORE INTO cos_rejection VALUES (?,?)" :
                        "DELETE FROM cos_rejection WHERE entity=? AND payload=?", [edit.id.uuidString, value])
    }

    func recheckCos(_ photos: [Shot], matcher: CosMatcher, markSeen: Bool = true,
                    authorized: () throws -> Bool = { true },
                    progress: (Int) -> Void = { _ in }) throws -> CosHistory {
        guard matcher.library.file == cosLibrary.file else { throw fault("请选择同一图库的参考资料") }
        let grants = try cosLibrary.references()
        let ids = grants.map(\.id)
        func verify() throws {
            guard try authorized(), try cosLibrary.references().map(\.id) == ids else {
                throw fault("参考授权或分析范围已变化，请重新检查")
            }
        }

        var result = CosHistory()
        var seen = Set<UUID>()
        for (offset, shot) in photos.enumerated() {
            if offset % 100 == 0 { try verify(); progress(offset) }
            guard matcher.access.allows(shot), shot.frameVersion != nil else { continue }
            for edit in try people(on: shot) where !seen.contains(edit.id) {
                guard let person = edit.person, person.role == .primary || person.role == .secondary else { continue }
                let selection = person.cos ?? CosSelection()
                guard selection.work.isEmpty || selection.character.isEmpty || selection.costume.isEmpty else { continue }
                let matches: CosCandidates
                do {
                    matches = try autoreleasepool {
                        try matcher.candidates(on: shot, person: person, rejected: cosRejections(edit.id),
                                               confirmed: referenceIsCurrent, authorized: authorized)
                    }
                } catch {
                    try verify()
                    guard matcher.encoder.available else { throw error }
                    result.failures.append(.init(shot: shot, edit: edit, reason: error.localizedDescription))
                    continue
                }
                seen.insert(edit.id)
                result.checked += 1
                var suggestions = [CosHistory.Suggestion]()
                for (id, rank) in [(selection.work, matches.work), (selection.character, matches.character),
                                   (selection.costume, matches.costume)] where id.isEmpty {
                    for hit in rank.matches {
                        suggestions.append(.init(id: hit.id, score: hit.score, focused: hit.focused,
                                                 unknown: rank.unknown, reference: hit.reference.id))
                    }
                }
                if !suggestions.isEmpty {
                    result.rows.append(.init(shot: shot, edit: edit, suggestions: suggestions))
                }
                progress(offset + 1)
            }
        }
        try verify()
        let index = try SemanticIndex(directory: directory)
        let used = Set(result.rows.lazy.flatMap { $0.suggestions.map(\.reference) })
        func validate() throws {
            try verify()
            for ref in grants where used.contains(ref.id) {
                if let subject = ref.subject, try !referenceIsCurrent(subject) {
                    throw fault("实拍参考已被纠正，请重新检查")
                }
            }
        }
        if markSeen { try index.markCosHistory(&result, verify: validate) }
        else { try validate() }
        return result
    }
}
