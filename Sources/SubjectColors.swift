import Foundation

// Observations on a saved subject, never defaults on a model or character.
// A subject-only revision explicitly withdraws the previous observations.
struct ManualColors: Codable, Equatable {
    let subject: UUID
    var hair: [String]?
    var clothing: [String]?
    var iris: [String]?

    static func key(_ name: String) -> String {
        let key = PersonIndex.key(name)
        return key.hasSuffix("色") ? String(key.dropLast()) : key
    }

    var summary: String {
        guard let hair, let clothing, let iris else { return "已撤回" }
        func names(_ values: [String]) -> String { values.isEmpty ? "未知" : values.joined(separator: "、") }
        return "发色 " + names(hair) + " · 衣色 " + names(clothing) + " · 瞳色 " + names(iris)
    }

    var valid: Bool {
        guard let hair, let clothing, let iris else {
            return hair == nil && clothing == nil && iris == nil
        }
        return [hair, clothing, iris].allSatisfy { names in
            var seen = Set<String>()
            return names.count <= 8 && names.allSatisfy { name in
                let key = Self.key(name)
                return (1...16).contains(name.unicodeScalars.count) &&
                    name.utf8.elementsEqual(name.precomposedStringWithCompatibilityMapping.utf8) &&
                    !name.hasPrefix(" ") && !name.hasSuffix(" ") &&
                    name.range(of: #"[^\p{L} ]"#, options: .regularExpression) == nil &&
                    !["", "未知", "不明", "不详", "无", "unknown"].contains(key) && seen.insert(key).inserted
            }
        }
    }

    // Applied only after the user chooses the local version. A withdrawal
    // concerns the entire observation. Keep other changes per visible part.
    static func reconciled(_ local: Self?, _ shared: Self?, _ base: Self?) -> Self? {
        guard var result = local, local != base else { return shared ?? local }
        guard let shared, result.hair != nil, shared.hair != nil else { return local }
        for field in [\Self.hair, \.clothing, \.iris] where result[keyPath: field] == (base?[keyPath: field] ?? []) {
            result[keyPath: field] = shared[keyPath: field]
        }
        return result
    }
}

struct SubjectColorDraft: Equatable {
    var hair: String
    var clothing: String
    var iris: String

    init(_ colors: ManualColors? = nil) {
        hair = colors?.hair?.joined(separator: "、") ?? ""
        clothing = colors?.clothing?.joined(separator: "、") ?? ""
        iris = colors?.iris?.joined(separator: "、") ?? ""
    }

    func hasChanges(from edit: PeopleEdit?) -> Bool {
        self != Self(edit?.person?.colors)
    }

    func decision(for edit: PeopleEdit) throws -> ManualColors? {
        func names(_ input: String) -> [String] {
            input.precomposedStringWithCompatibilityMapping.components(separatedBy: CharacterSet(charactersIn: ",、"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let hair = names(hair), clothing = names(clothing), iris = names(iris)
        if hair.isEmpty && clothing.isEmpty && iris.isEmpty {
            return edit.person?.colors == nil ? nil : ManualColors(subject: edit.id)
        }
        let value = ManualColors(subject: edit.id, hair: hair, clothing: clothing, iris: iris)
        guard value.valid else { throw fault("每项最多 8 种颜色。色名用汉字或字母，限 16 字且不重复。未知请留空。") }
        return value
    }
}

extension CosReference {
    // Called for the authorized match already displayed by the reviewer.
    // Catalog traits and external artwork never stand in for observations.
    func colorEvidence(for edit: PeopleEdit?) -> String {
        guard let subject, let reference = subject.person.colors,
              reference.subject == subject.id, reference.hair != nil else { return "" }
        let summary = "参考实拍 · " + reference.summary
        guard let edit, let person = edit.person, person.role.isSubject, let current = person.colors,
              current.subject == edit.id, current.hair != nil else { return summary }
        let parts = [("发色", \ManualColors.hair), ("衣色", \.clothing), ("瞳色", \.iris)]
        var matches = [String]()
        for (name, key) in parts {
            let other = Set((reference[keyPath: key] ?? []).map(ManualColors.key))
            for color in current[keyPath: key] ?? [] where other.contains(ManualColors.key(color)) {
                matches.append(name + color)
            }
        }
        return matches.isEmpty ? summary : summary + "\n同色 " + matches.joined(separator: "、")
    }
}
