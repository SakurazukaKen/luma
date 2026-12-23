import Foundation
import ImageIO

struct CosEntry: Codable, Identifiable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case series = "系列", work = "作品", character = "角色", costume = "服装"
    }
    static let styles = ["官方", "活动", "联动", "同人", "私设", "未知"]
    var id: String
    var type: Kind
    var name: String
    var links: [String]?
    var style: String?
    var aliases: [String]?
    var traits: [String]?
    var alternatives: [String]?
    var source: String?
    var authorized: Bool?
    var image: Data?

    var candidates: [String] {
        (alternatives ?? []) + (type == .work && name == "蓝色星源" ? ["蓝色星原：旅谣"] : [])
    }
    var pending: Bool { !candidates.isEmpty }
}

struct CosLibrary {
    let file: URL

    func entries() throws -> [CosEntry] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([CosEntry].self, from: Data(contentsOf: file))
    }

    func add(_ entry: CosEntry) throws {
        try append([entry])
    }

    func importJSON(_ data: Data) throws {
        try append(JSONDecoder().decode([CosEntry].self, from: data))
    }

    func append(_ batch: [CosEntry]) throws {
        let all = try entries() + batch
        var kinds: [String: CosEntry.Kind] = [:]
        for item in all {
            guard !item.id.isEmpty, !item.id.contains(","), !item.id.contains("，"),
                  item.id == item.id.trimmingCharacters(in: .whitespacesAndNewlines),
                  !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  kinds[item.id] == nil else {
                throw Invalid(reason: "编号重复、格式错误或名称为空（\(item.id)）")
            }
            kinds[item.id] = item.type
        }
        for item in batch {
            let allowed: [CosEntry.Kind]
            switch item.type {
            case .series: allowed = []
            case .work: allowed = [.series]
            case .character: allowed = [.work]
            case .costume: allowed = [.character, .work]
            }
            for link in item.links ?? [] {
                guard let kind = kinds[link], allowed.contains(kind) else {
                    throw Invalid(reason: "请核对关联（\(item.id) → \(link)）")
                }
            }
            if item.type == .costume ? !CosEntry.styles.contains(item.style ?? "") : item.style != nil {
                throw Invalid(reason: "请核对服装类型（\(item.id)）")
            }
            if let image = item.image {
                guard item.authorized == true,
                      let source = item.source, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let raw = CGImageSourceCreateWithData(image as CFData, nil),
                      CGImageSourceCreateImageAtIndex(raw, 0, nil) != nil else {
                    throw Invalid(reason: "参考图须有效、有授权并填写出处（\(item.id)）")
                }
            }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(all).write(to: file, options: .atomic)
    }

    private struct Invalid: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }
}

extension Ratings {
    var cosLibrary: CosLibrary { CosLibrary(file: directory.appendingPathComponent("cos.json")) }
}

// Stored on an occurrence. An empty ID is an explicit unknown, never inferred
// from the model, another appearance or a library link.
struct CosSelection: Codable, Equatable {
    var work = "", character = "", costume = ""

    var normalized: Self {
        Self(work: work.precomposedStringWithCanonicalMapping,
             character: character.precomposedStringWithCanonicalMapping,
             costume: costume.precomposedStringWithCanonicalMapping)
    }

    func validate(in index: [String: CosEntry]) throws {
        func links(_ id: String, _ type: CosEntry.Kind) -> [String] {
            (index[id]?.links ?? []).filter { index[$0]?.type == type }
        }
        let characters = links(costume, .character)
        let event = links(costume, .work)
        let works = event.isEmpty ? links(character, .work) : event
        guard work.isEmpty || index[work]?.type == .work,
              character.isEmpty || index[character]?.type == .character,
              costume.isEmpty || index[costume]?.type == .costume,
              character.isEmpty || characters.isEmpty || characters.contains(character),
              work.isEmpty || works.isEmpty || works.contains(work) else {
            throw fault("请核对作品、角色与服装的编号和关联，可分别选未知")
        }
    }
}

extension Array where Element == CosEntry {
    var indexed: [String: CosEntry] {
        Dictionary(map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}
