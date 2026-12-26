import Foundation

struct PhotoSetPlacement: Codable, Equatable {
    let day: String?
    var adjusted = false
    let setID: String? // nil is an explicit move back to pending.
}

struct PhotoSetProtection: Codable, Equatable {
    let cover: String?
    let locked: Bool
}

struct PhotoSetRevision<Value: Codable & Equatable>: Codable, Equatable {
    let version: UUID
    let value: Value? // A versioned removal restores automatic behavior.
}

// A tombstone names the original too. Both identities must match the
// paired library before either kind of change can leave this Mac.
struct PhotoSetLink: Codable, Equatable {
    let source: String
    let linked: Bool
}

struct PhotoSetRecords: Codable {
    var links: [String: PhotoSetRevision<PhotoSetLink>]?
    var members = [String: PhotoSetRevision<PhotoSetPlacement>]()
    var sets = [String: PhotoSetRevision<PhotoSetProtection>]()

    mutating func apply(_ operation: PhotoSetOperation) {
        members.merge(operation.after.members) { _, new in new }
        sets.merge(operation.after.sets) { _, new in new }
        if let changes = operation.after.links {
            if links == nil { links = [:] }
            links?.merge(changes) { _, new in new }
        }
    }
}

struct PhotoSetOperation: Codable {
    let id: UUID
    let undoOf: UUID?
    let at: Int64
    let offset: Int64?
    let moved: Set<String> // Other members merely retain the observed membership.
    var automatic: Bool? // Conditional repair. Never compete with a newer manual cover.
    // Local queue dependency. Moving an export can stop following even
    // when its original was not a member of either protected set.
    var requiredLinks: [UUID: String]?
    // Moving a follower or replacing a departed cover depends on this link.
    var following: [String: UUID]?

    mutating func requireLink(_ link: PhotoSetRevision<PhotoSetLink>, for edit: String, following: Bool) {
        guard let value = link.value, value.linked else { return }
        if requiredLinks == nil { requiredLinks = [:] }
        requiredLinks?[link.version] = value.source
        if following {
            if self.following == nil { self.following = [:] }
            self.following?[edit] = link.version
        }
    }
    var before = PhotoSetRecords()
    var after = PhotoSetRecords()

    init(moved: Set<String>, offset: Int64?, undoOf: UUID? = nil) {
        self.undoOf = undoOf
        id = UUID()
        at = RatingChange.now
        self.offset = offset
        self.moved = moved
    }

    mutating func chooseCover(_ photo: String, for group: SemanticPhotoSet, in records: PhotoSetRecords) {
        let previous = records.sets[group.id]
        let protection = PhotoSetProtection(cover: photo, locked: previous?.value?.locked ?? false)
        before.sets[group.id] = previous
        after.sets[group.id] = PhotoSetRevision(version: id, value: protection)
        let member = records.members[photo]
        let placement = PhotoSetPlacement(day: group.day, adjusted: member?.value?.adjusted ?? false, setID: group.id)
        // A pinned member already has a version. A cover-only operation
        // must not replace its move timestamp or undo an unrelated move.
        guard member?.value != placement else { return }
        before.members[photo] = member
        after.members[photo] = PhotoSetRevision(version: id, value: placement)
    }

    mutating func protect(_ group: SemanticPhotoSet, in records: PhotoSetRecords, db: Ratings) {
        if !group.isPending {
            before.sets[group.id] = records.sets[group.id]
            let value = PhotoSetProtection(cover: group.coverIdentity, locked: true)
            after.sets[group.id] = PhotoSetRevision(version: id, value: value)
        }
        for shot in group.photos {
            let key = db.identity(shot)
            if group.isPending && !moved.contains(key) { continue }
            let previous = records.members[key]?.value
            let adjusted = moved.contains(key) || previous?.adjusted == true
            let placement = PhotoSetPlacement(day: group.day, adjusted: adjusted, setID: group.isPending ? nil : group.id)
            if !moved.contains(key), previous == placement { continue }
            before.members[key] = records.members[key]
            after.members[key] = PhotoSetRevision(version: id, value: placement)
        }
    }
}

extension Ratings {
    func preparePhotoSets() throws {
        try peopleSQL("""
            CREATE TABLE IF NOT EXISTS photo_set_operation (
                seq INTEGER PRIMARY KEY, library TEXT NOT NULL, id TEXT UNIQUE NOT NULL,
                payload TEXT NOT NULL, pending INTEGER NOT NULL DEFAULT 1
            )
            """)
        try peopleSQL("""
            CREATE TABLE IF NOT EXISTS photo_set_record (
                library TEXT NOT NULL, kind TEXT NOT NULL, entity TEXT NOT NULL,
                payload TEXT NOT NULL, PRIMARY KEY(library, kind, entity)
            )
            """)
        try peopleSQL("""
            CREATE TABLE IF NOT EXISTS photo_set_confirmed (
                library TEXT NOT NULL, kind TEXT NOT NULL, entity TEXT NOT NULL,
                payload TEXT NOT NULL, PRIMARY KEY(library, kind, entity)
            )
            """)
        try peopleSQL("""
            CREATE TABLE IF NOT EXISTS photo_set_sync (
                library TEXT PRIMARY KEY, cursor TEXT, revision INTEGER NOT NULL
            )
            """)
    }

    func photoSetRevision(_ library: String) throws -> Int64 {
        let sql = """
            SELECT COALESCE(MAX(seq), 0) + COALESCE((SELECT revision FROM photo_set_sync WHERE library=?1), 0)
            FROM photo_set_operation WHERE library=?1
            """
        return try payloads(Int64.self, sql, [library]).first ?? 0
    }

    func photoSetLink(_ library: String, edit: String) throws -> PhotoSetRevision<PhotoSetLink>? {
        try payloads(PhotoSetRevision<PhotoSetLink>.self, """
            SELECT payload FROM photo_set_record WHERE library=? AND kind='link' AND entity=?
            """, [library, edit]).first
    }

    func photoSetLinks(_ library: String) throws -> [String: PhotoSetRevision<PhotoSetLink>] {
        struct Row: Decodable {
            let entity: String
            let record: PhotoSetRevision<PhotoSetLink>
        }
        let rows = try payloads(Row.self, """
            SELECT json_object('entity',entity,'record',json(payload))
            FROM photo_set_record WHERE library=? AND kind='link'
            """, [library])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.entity, $0.record) })
    }

    func photoSetRecords(_ library: String) throws -> PhotoSetRecords {
        struct Row<Value: Codable & Equatable>: Decodable {
            let entity: String
            let record: PhotoSetRevision<Value>
        }
        let sql = """
            SELECT json_object('entity',entity,'record',json(payload))
            FROM photo_set_record WHERE library=? AND kind=?
            """
        let members = try payloads(Row<PhotoSetPlacement>.self, sql, [library, "member"])
        let sets = try payloads(Row<PhotoSetProtection>.self, sql, [library, "set"])
        return try PhotoSetRecords(links: photoSetLinks(library),
                               members: Dictionary(uniqueKeysWithValues: members.map { ($0.entity, $0.record) }),
                               sets: Dictionary(uniqueKeysWithValues: sets.map { ($0.entity, $0.record) }))
    }

    func commitPhotoSet(_ operation: PhotoSetOperation, library: String, correction: () throws -> Void = {}) throws {
        let encoder = JSONEncoder()
        func save<Value>(_ kind: String, before: [String: PhotoSetRevision<Value>],
                         after: [String: PhotoSetRevision<Value>]) throws {
            for (key, revision) in after {
                let args = [library, kind, key]
                let sql = "SELECT payload FROM photo_set_record WHERE library=? AND kind=? AND entity=?"
                guard try payloads(PhotoSetRevision<Value>.self, sql, args).first == before[key] else {
                    throw fault("套图已有新调整，请重新打开后核对")
                }
                let payload = String(decoding: try encoder.encode(revision), as: UTF8.self)
                try peopleSQL("INSERT OR REPLACE INTO photo_set_record VALUES(?,?,?,?)", args + [payload])
            }
        }
        let payload = String(decoding: try encoder.encode(operation), as: UTF8.self)
        try peopleTransaction {
            try correction()
            for (edit, version) in operation.following ?? [:] {
                guard try photoSetLink(library, edit: edit)?.version == version else {
                    throw fault("成片关联已变化，请重新核对")
                }
            }
            if let links = operation.after.links {
                try save("link", before: operation.before.links ?? [:], after: links)
            }
            try save("member", before: operation.before.members, after: operation.after.members)
            try save("set", before: operation.before.sets, after: operation.after.sets)
            try peopleSQL("INSERT INTO photo_set_operation(library,id,payload) VALUES(?,?,?)",
                          [library, operation.id.uuidString, payload])
        }
    }
}
