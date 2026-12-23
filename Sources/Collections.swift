import Foundation

enum PhotoCollection {
    static func valid(_ field: String) -> Bool {
        if field == "favorite" { return true }
        guard field.hasPrefix("tag:") || field.hasPrefix("album:") else { return false }
        let name = String(field.dropFirst(field.hasPrefix("tag:") ? 4 : 6))
        return validText(name, limit: 80)
    }

    static func validText(_ name: String, limit: Int) -> Bool {
        (1...limit).contains(name.unicodeScalars.count) &&
            name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
            name.unicodeScalars.allSatisfy { scalar in
                switch scalar.properties.generalCategory {
                case .control, .format, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator:
                    return false
                case .spaceSeparator: return scalar == " "
                default: return true
                }
            }
    }

    static func portable(_ value: String, limit: Int) -> Bool {
        validText(value, limit: limit) &&
            value.range(of: #"(?:^|\s|[~:：])\/|(?:^|\s)\.{1,2}\/|\\"#, options: .regularExpression) == nil
    }

    static func title(_ field: String) -> String {
        if field == "favorite" { return "收藏" }
        if field.hasPrefix("tag:") { return "标签 · " + field.dropFirst(4) }
        return "普通相册 · " + field.dropFirst(6)
    }
}

extension Ratings {
    func collections(_ shot: Shot) -> Set<String> {
        let photo = identity(shot)
        return (identities.fields[photo] ?? []).filter {
            identities.current[RatingChange.key(photo, $0)]?.stars == 1
        }
    }

    @discardableResult
    func mark(_ shot: Shot, _ name: String, _ present: Bool) throws -> RatingChange {
        guard shot.evidence != nil else { throw fault("无法确认照片身份，请连接原片并刷新") }
        let field = name.precomposedStringWithCanonicalMapping
        guard PhotoCollection.valid(field) else { throw fault("请使用 1–80 个可见字符") }
        let photo = identity(shot)
        let key = RatingChange.key(photo, field)
        let edit = RatingChange(id: UUID(), photo: photo, base: identities.version[key] ?? [],
                                source: "Mac", before: identities.current[key] ?? RatingState(choices: [:]),
                                after: RatingState(choices: ["Mac": present ? 1 : 0]), undoOf: nil, field: field,
                                at: RatingChange.now, offset: identities.clockOffset)
        try apply(edit)
        return edit
    }
}
