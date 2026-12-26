import Foundation
import SQLite3

// Only confirmed observations go into this projection. Keep the subjects
// separate even when their colors overlap, and preserve unknowns for NOT.
struct ColorIndex {
    struct Subject: Hashable {
        let hair, clothing, iris: [String]

        init(_ colors: ManualColors?) {
            hair = colors?.hair ?? []
            clothing = colors?.clothing ?? []
            iris = colors?.iris ?? []
        }

        func matches(_ rule: PhotoRule) -> Bool? {
            let values: [String], name: String
            switch rule {
            case .hair(let value): (values, name) = (hair, value)
            case .clothing(let value): (values, name) = (clothing, value)
            case .iris(let value): (values, name) = (iris, value)
            default: return nil
            }
            guard !values.isEmpty else { return nil }
            let key = ManualColors.key(name)
            return values.contains { ManualColors.key($0) == key }
        }
    }

    struct Facts: Hashable {
        var people = [Subject]()
        var backgrounds = [String: Int]()

        mutating func record(_ name: String, _ state: RatingState) {
            // All active heads must agree. A withdrawn or disputed tag is
            // never proof that the photo has a known background.
            let value = state.conflict == nil ? state.stars : -1
            let previous = backgrounds[name] ?? value
            backgrounds[name] = previous == value ? value : -1
        }

        func matches(_ name: String) -> Bool? {
            guard backgrounds[name] != -1, backgrounds.values.contains(1) else { return nil }
            return backgrounds[name] == 1
        }
    }

    // Intern identical sets of observations, not queries or result rows.
    // Evaluate the rules once per distinct set on each new search.
    private var offsets = [String: Int]()
    private var groups = [Facts()]

    init(_ facts: [String: Facts], flag: StopFlag) throws {
        var ids = [Facts: Int]()
        offsets.reserveCapacity(facts.count)
        for (key, value) in facts {
            if offsets.count % 128 == 0 { try flag.checkpoint() }
            if let id = ids[value] { offsets[key] = id }
            else {
                offsets[key] = groups.count
                ids[value] = groups.count
                groups.append(value)
            }
        }
    }

    func matcher(_ search: PhotoSearch, corrections: PhotoCorrections) -> (Shot, Int?) -> Bool {
        func background(_ rule: PhotoRule) -> String? {
            if case .background(let name) = rule { return name }
            return nil
        }
        let positive = search.include.filter { $0.person != nil }
        let omit = search.exclude.filter { $0.person != nil }
        let required = search.include.compactMap(background), rejected = search.exclude.compactMap(background)
        let any = search.any && !search.include.isEmpty
        let people = groups.map { facts -> (allowed: Bool, matched: Bool) in
            let allowed = omit.isEmpty || (!facts.people.isEmpty && facts.people.allSatisfy { subject in
                omit.allSatisfy { subject.matches($0) == false }
            })
            let matched = positive.isEmpty ? !any : facts.people.contains { subject in
                any ? positive.contains { subject.matches($0) == true } : positive.allSatisfy { subject.matches($0) == true }
            }
            return (allowed, matched)
        }
        let scenes = groups.map { facts -> (allowed: Bool, matched: Bool) in
            let allowed = rejected.allSatisfy { facts.matches($0) == false }
            let matched = any ? required.contains { facts.matches($0) == true } : required.allSatisfy { facts.matches($0) == true }
            return (allowed, matched)
        }
        return { shot, _ in
            let frame = corrections.annotationFrame(shot)
            let id = frame.flatMap { offsets[$0] } ?? 0
            let person = people[id]
            guard person.allowed else { return false }
            // A solo photo's annotation frame is its identity. Paired JPEGs
            // and manually detached copies have independent frame keys.
            let scene: (allowed: Bool, matched: Bool)
            if !shot.paired && corrections.detached.isEmpty && frame != nil { scene = scenes[id] }
            else { scene = scenes[offsets[corrections.identity(shot)] ?? 0] }
            return scene.allowed && (any ? person.matched || scene.matched : person.matched && scene.matched)
        }
    }
}

extension PhotoSearch {
    var strictColors: Bool {
        #if LUMA2
        if any { return false }
        #endif
        return candidates != true && usesPeople && (include + exclude).allSatisfy {
            switch $0 {
            case .hair, .clothing, .iris, .background: return true
            default: return false
            }
        }
    }
}

// One read-only connection per open library. Comparing data_version only on
// this connection sees commits from both the Mac editor and Web sync. Never
// retain the writable Ratings connection or cache a result list.
final class ColorSearch {
    private let lock = NSLock()
    private let url: URL
    private let original: FileStamp?
    private var db: OpaquePointer?
    private var cached: (version: Int64, index: ColorIndex)?

    init(_ url: URL) {
        self.url = url
        original = try? FileStamp.read(url)
    }
    deinit { sqlite3_close(db) }

    private func version() throws -> Int64 {
        var moved: Int32 = 0, q: OpaquePointer?
        defer { sqlite3_finalize(q) }
        // The path could already have changed before the first lazy open.
        guard let original, let current = try? FileStamp.read(url),
              current.device == original.device, current.inode == original.inode,
              sqlite3_file_control(db, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK, moved == 0,
              sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &q, nil) == SQLITE_OK,
              sqlite3_step(q) == SQLITE_ROW else { throw fault("人物标注库已变化，请重新打开图库") }
        return sqlite3_column_int64(q, 0)
    }

    func index(from source: URL, flag: StopFlag) throws -> ColorIndex {
        try lock.withLock {
            try flag.checkpoint()
            guard url == source else { throw fault("人物标注与图库不一致") }
            if db == nil {
                guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                    sqlite3_close(db)
                    db = nil
                    throw fault("无法读取人物标注")
                }
                sqlite3_busy_timeout(db, 1500)
            }
            let current = try version()
            if let cached, cached.version == current { return cached.index }
            cached = nil
            guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw fault("无法打开逐人标注快照") }
            var facts = [String: ColorIndex.Facts]()
            do {
                try readPeople(&facts, flag)
                try readBackgrounds(&facts, flag)
                guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw fault("无法完成逐人标注快照") }
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
            let index = try ColorIndex(facts, flag: flag)
            // This search owns the coherent snapshot above. A concurrent
            // commit invalidates reuse, not the result the user asked for.
            // version() still rejects a replaced or detached database.
            if try version() == current { cached = (current, index) }
            return index
        }
    }

    // Read the chosen revision, its competing heads and ownership in one WAL
    // snapshot. Confirmed subjects have no pending branch to reconcile.
    private func readPeople(_ facts: inout [String: ColorIndex.Facts], _ flag: StopFlag) throws {
        let sql = """
            SELECT e.payload,
                CASE WHEN e.pending=1 THEN (SELECT payload FROM people_event
                    WHERE entity=e.entity AND pending=1 ORDER BY seq LIMIT 1) END,
                CASE WHEN e.pending=1 THEN (SELECT payload FROM people_event
                    WHERE entity=e.entity AND pending=0 ORDER BY seq DESC LIMIT 1) END,
                CASE WHEN e.pending=1 THEN EXISTS (SELECT 1 FROM people_event
                    WHERE entity=e.entity AND \(Ratings.unownedPeopleRevision)) END
            FROM people_current e WHERE e.frame IS NOT NULL
            """
        var q: OpaquePointer?
        defer { sqlite3_finalize(q) }
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { throw fault("无法读取逐人颜色") }
        let decoder = JSONDecoder()
        func edit(_ column: Int32) throws -> PeopleEdit {
            let bytes = Data(bytes: sqlite3_column_blob(q, column), count: Int(sqlite3_column_bytes(q, column)))
            return try decoder.decode(PeopleEdit.self, from: bytes)
        }
        var count = 0
        while true {
            if count % 128 == 0 { try flag.checkpoint() }
            switch sqlite3_step(q) {
            case SQLITE_DONE: return
            case SQLITE_ROW:
                count += 1
                let current = try edit(0)
                guard let p = current.person else { continue }
                var conflict: PeopleEdit?
                if sqlite3_column_type(q, 2) != SQLITE_NULL {
                    conflict = try Ratings.peopleConflict(local: edit(1), remote: edit(2))
                }
                guard p.role.isSubject || conflict?.person?.role.isSubject == true else { continue }
                let known = conflict == nil && sqlite3_column_int(q, 3) == 0 && p.colors?.subject == current.id
                facts[p.frame, default: .init()].people.append(.init(known ? p.colors : nil))
            default: throw fault("无法读取逐人颜色")
            }
        }
    }

    private func readBackgrounds(_ facts: inout [String: ColorIndex.Facts], _ flag: StopFlag) throws {
        // The ratings journal is first created when the user indexes photos.
        guard sqlite3_table_column_metadata(db, nil, "rating_change", nil, nil, nil, nil, nil, nil) == SQLITE_OK else { return }
        let sql = "SELECT payload FROM rating_change WHERE active=1 AND instr(digest,?)>0"
        let prefix = "tag:" + SceneMarks.backgroundPrefix
        var q: OpaquePointer?
        defer { sqlite3_finalize(q) }
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK,
              sqlite3_bind_text(q, 1, RatingChange.key("", prefix), -1,
                                unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
            throw fault("无法读取背景标注")
        }
        struct Mark: Decodable {
            let photo, field: String
            let after: RatingState
        }
        let decoder = JSONDecoder()
        var count = 0
        while true {
            if count % 128 == 0 { try flag.checkpoint() }
            switch sqlite3_step(q) {
            case SQLITE_DONE: return
            case SQLITE_ROW:
                count += 1
                let bytes = Data(bytes: sqlite3_column_blob(q, 0), count: Int(sqlite3_column_bytes(q, 0)))
                let mark = try decoder.decode(Mark.self, from: bytes)
                guard mark.field.hasPrefix(prefix), mark.field.count > prefix.count else { continue }
                facts[mark.photo, default: .init()].record(String(mark.field.dropFirst(prefix.count)), mark.after)
            default: throw fault("无法读取背景标注")
            }
        }
    }
}
