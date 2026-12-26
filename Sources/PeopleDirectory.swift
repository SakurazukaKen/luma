#if LUMA2
import Foundation

// One immutable slice of the full library. No dependency on filmstrip selection,
// folder, result page, rating or a transient UI search.
struct PeopleLibrary {
    let url: URL
    let root: String
    let checkpoint: LibraryCheckpoint?
    let photos: [Shot]
    let corrections: PhotoCorrections
    let access: AnalysisAccess
    let exclusions: Set<String>
}

struct PeopleFace: Identifiable {
    let id, frame: String
    let box: [Double]
    var candidate: UUID?
    let shot: Shot? // An authorized, verified copy for a thumbnail. May be absent locally.
}

struct PeopleGroup: Identifiable {
    var id, name: String
    var count: Int
    var cover: PeopleFace
    var frames = Set<String>()
    var models = Set<UUID>()
    var rejected = Set<UUID>()
    var denied = Set<String>()
    var profile: UUID?
    var membership: String?

    static func sameOption(_ a: Self, _ b: Self) -> Bool {
        a.id == b.id && a.name == b.name && a.count == b.count && a.number == b.number &&
        a.cover.id == b.cover.id && a.cover.frame == b.cover.frame && a.cover.box == b.cover.box &&
        a.cover.shot?.cacheID == b.cover.shot?.cacheID && a.profile == b.profile && a.frames == b.frames && a.membership == b.membership
    }

    func mergeBlock(with other: PeopleGroup) -> String? {
        if cover.frame == other.cover.frame || !frames.isDisjoint(with: other.frames) {
            return "两组中有同框的不同人脸，不能合并。"
        }
        if denied.contains(other.id) || other.denied.contains(id) ||
            !rejected.isDisjoint(with: other.models) || !models.isDisjoint(with: other.rejected) {
            return "这两组已被否决为同一个人，不能合并。"
        }
        if let profile, let otherProfile = other.profile, profile != otherProfile {
            return "两组关联了不同的模特档案，请先核对关联。"
        }
        if !models.isEmpty, !other.models.isEmpty, models != other.models {
            return "两组已确认是不同模特，不能合并。"
        }
        return nil
    }

    var number: Int? // Display position only, never used as an identity.
}

struct PeopleDirectoryPage<Row> {
    let version: String
    let total: Int
    let rows: [Row]
}

enum PeopleDestination {
    case new(name: String = "")
    case existing(String)
}

enum ProfileChoice {
    case new(String)
    case existing(UUID)
}

enum PeopleChange {
    case link(group: String, profile: ProfileChoice)
    case rename(group: String, name: String)
    case cover(group: String, member: String)
    case split(group: String, members: [String], destination: PeopleDestination = .new())
    case visibility(group: String, members: [String]?, ignored: Bool)
    case deny(groups: [String])
    case merge(groups: [String]) // target first
}

extension PeopleChange {
    // Local decisions can only reference identities confirmed by the NAS.
    func command(known: (String) -> Bool = { _ in true }, member: (String) -> String? = { $0 },
                 newGroup: String? = nil, replacement: String? = nil,
                 create: (String) throws -> UUID? = { _ in nil }) throws -> ([String: Any], String?)? {
        var fields: [String: Any]
        let target: String?
        switch self {
        case let .rename(group, name):
            guard known(group) else { return nil }
            let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...48).contains(text.unicodeScalars.count) else { throw fault("请填写 1 到 48 字的组名。") }
            target = group
            fields = ["action": "rename", "group": group, "name": text]
        case let .cover(group, id):
            guard known(group), let member = member(id) else { return nil }
            target = group
            fields = ["action": "cover", "group": group, "member": member]
        case let .split(group, selected, destination):
            let members = selected.compactMap(member)
            guard known(group), !members.isEmpty else { return nil }
            guard (1...1000).contains(members.count), Set(members).count == members.count else {
                throw fault("请选择 1 到 1,000 张不同的人脸。")
            }
            switch destination {
            case .existing(let destination):
                guard known(destination) else { return nil }
                target = destination
                fields = ["action": "move", "group": group, "members": members, "target": destination]
            case .new(let name):
                target = newGroup
                fields = ["action": "split", "group": group, "members": members]
                fields["newGroup"] = newGroup
                if !name.isEmpty { fields["name"] = name }
            }
            if let replacement { fields["replacement"] = member(replacement) }
        case let .link(group, choice):
            guard known(group) else { return nil }
            target = group
            let model: UUID
            switch choice {
            case let .existing(id): model = id
            case let .new(name):
                guard let id = try create(name) else { return nil }
                model = id
            }
            fields = ["action": "link", "group": group, "model": model.uuidString.lowercased()]
        case let .visibility(group, selected, ignored):
            guard known(group) else { return nil }
            target = group
            fields = ["action": ignored ? "ignore" : "restore", "group": group]
            if let selected {
                let ids = selected.compactMap(member)
                guard !ids.isEmpty else { return nil }
                fields["members"] = ids
            }
        case let .deny(groups):
            guard groups.allSatisfy(known) else { return nil }
            guard groups.count == 2, groups[0] != groups[1] else { throw PeopleDirectoryError.changed }
            target = groups.first
            fields = ["action": "deny", "groups": groups]
        case let .merge(selected):
            let groups = selected.filter(known)
            guard groups.first == selected.first, groups.count > 1 else { return nil }
            guard (2...12).contains(groups.count), Set(groups).count == groups.count else {
                throw fault("请选择 2 到 12 个不同的人物分组。")
            }
            target = groups.first
            fields = ["action": "merge", "groups": groups]
        }
        return (fields, target)
    }
}

enum PeopleMode: String, Codable { case all, any }

struct PeopleMatches {
    // Identifiers of the original PeopleLibrary.photos copies that passed the
    // frame check. These are applied before gallery deduplication and ranking.
    let cacheIDs: Set<String>
    let total: Int       // unique frames before mapping to the gallery
    let represented: Int // unique matched frames with at least one allowed copy
}

enum PeopleConflict: String, LocalizedError {
    case frame, denied, models
    var errorDescription: String? {
        switch self {
        case .frame: return "所选组有同框的不同人脸，请调整选择。"
        case .denied: return "所选组合已被否决，请调整选择。"
        case .models: return "所选组已确认是不同模特，请调整选择。"
        }
    }
}

enum PeopleDirectoryError: LocalizedError {
    case changed, inventory, stale, conflict
    var errorDescription: String? {
        switch self {
        case .inventory: return "NAS 照片清单已更新，请刷新后重试。"
        case .changed: return "人物分组或授权已变化，请刷新后重新选择。"
        case .stale: return "人物分组已更新，请刷新后重新选择。"
        case .conflict: return "所选组有同框人脸或人工记录冲突，请调整选择。"
        }
    }
}

// Each instance is used on one background queue, including construction.
// Write conflicts must never be replayed. Search resolves *all* pages.
protocol PeopleDirectory: AnyObject {
    func currentGroupIfPresent(_ prior: PeopleGroup, version: String, flag: StopFlag) throws -> PeopleGroup?
    func currentGroups(_ groups: [PeopleGroup], version: String, flag: StopFlag, refreshing: Bool) throws -> [PeopleGroup]
    func ignored(q: String, offset: Int, limit: Int, version: String?, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup>
    func list(q: String, offset: Int, limit: Int, version: String?, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup>
    func targets(from origin: String, q: String, offset: Int, limit: Int, version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup>
    func similar(group: String, q: String, offset: Int, limit: Int, version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup>
    func members(group: String, offset: Int, limit: Int, version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleFace>
    func search(groups: [String], mode: PeopleMode, version: String, flag: StopFlag) throws -> PeopleMatches
    func change(_ edit: PeopleChange, version: String, flag: StopFlag) throws -> (version: String, group: String)
}

// Local pages already contain the authorized frames needed to check a transfer.
extension PeopleDirectory {
    func currentGroups(_ groups: [PeopleGroup], version: String, flag: StopFlag, refreshing: Bool) throws -> [PeopleGroup] {
        try groups.map {
            guard let group = try currentGroupIfPresent($0, version: version, flag: flag) else { throw PeopleDirectoryError.changed }
            return group
        }
    }

    // Keep the prior ID as the key even when a merge has redirected it.
    func groupsByPriorID(_ prior: [PeopleGroup], rows: [PeopleGroup], version: String,
                         flag: StopFlag) throws -> [String: PeopleGroup] {
        guard Set(rows.map(\.id)).count == rows.count else { throw PeopleDirectoryError.changed }
        var result = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var checked = Set(result.keys)
        for group in prior where checked.insert(group.id).inserted {
            if let target = try currentGroupIfPresent(group, version: version, flag: flag) {
                result[group.id] = result[target.id] ?? target
            }
        }
        return result
    }

    func targets(from origin: String, q: String, offset: Int, limit: Int,
                 version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try list(q: q, offset: offset, limit: limit, version: version, flag: flag)
    }
}
#endif
