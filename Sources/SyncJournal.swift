import Foundation
import SQLite3

// One connection per exchange. A page scan closes its statement (and WAL
// snapshot) before contacting the service. The scan position never acknowledges
// an edit: only the owner's committed receipts survive interruption.
final class SyncJournal {
    private var db: OpaquePointer?
    private var position: Int64 = 0
    private var missing = Set<UUID>()
    private var waiting = Set<UUID>()
    private var neededModels = Set<String>()
    private var retryPeople = false

    enum Access { case readOnly, people }
    init(_ url: URL, access: Access = .readOnly) throws {
        let mode = access == .people ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(url.path, &db, mode, nil) == SQLITE_OK else {
            throw fault("无法读取待同步记录")
        }
        sqlite3_busy_timeout(db, 1500)
        // Automatic sync may run against an older checkpoint before the first
        // manual sync installs the sparse outbox. Keep that read path usable.
        if access == .readOnly,
           sqlite3_table_column_metadata(db, nil, "rating_outbox", nil, nil, nil, nil, nil, nil) != SQLITE_OK {
            try execute("CREATE TEMP VIEW rating_outbox AS SELECT rowid AS seq,id FROM main.rating_change")
        }
    }

    deinit { sqlite3_close(db) }

    private func check(_ ok: Bool) throws {
        if !ok { throw fault(String(cString: sqlite3_errmsg(db))) }
    }

    private func statement<T>(_ sql: String, _ work: (OpaquePointer) throws -> T) throws -> T {
        var q: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK)
        defer { sqlite3_finalize(q) }
        return try work(q!)
    }

    private func scan(_ sql: String, flag: StopFlag, _ visit: (OpaquePointer) throws -> Bool) throws {
        try statement(sql) { q in
            try check(sqlite3_bind_int64(q, 1, position) == SQLITE_OK)
            while !flag.value {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { return }
                try check(step == SQLITE_ROW)
                position = sqlite3_column_int64(q, 0)
                if try !visit(q) { return }
            }
        }
    }

    #if LUMA2
    // Run on the paired worker. Classify one snapshot of accepted heads
    // instead of opening and decoding a query per photo on the UI thread.
    func historicalRatings(before start: Int64, flag: StopFlag) throws -> Set<UUID> {
        var result = Set<UUID>()
        let decoder = JSONDecoder()
        try statement("""
            SELECT c.id,r.initial,c.payload FROM rating_change c JOIN rating_receipt r ON r.id=c.id
            WHERE c.active=1 AND r.accepted=1 AND instr(c.digest,char(31))=0
            """) { q in
            while true {
                try flag.checkpoint()
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { break }
                try check(step == SQLITE_ROW)
                if sqlite3_column_int(q, 1) == 0 {
                    let data = Data(bytes: sqlite3_column_blob(q, 2), count: Int(sqlite3_column_bytes(q, 2)))
                    let edit = try decoder.decode(RatingChange.self, from: data)
                    guard let at = edit.at, Double(at) + Double(edit.offset ?? 0) < Double(start) else { continue }
                }
                if let id = UUID(uuidString: String(cString: sqlite3_column_text(q, 0))) { result.insert(id) }
            }
        }
        return result
    }
    #endif

    func received(_ page: RatingPage) {
        if page.reset || page.events.contains(where: { missing.contains($0.edit.id) }) {
            position = 0
            missing.removeAll()
        }
    }

    func pendingRatings(where accepts: (String) -> Bool, flag: StopFlag,
                        stream: RatingStream = .all, localOriginals: Set<String> = []) throws -> [(RatingChange, Bool)] {
        var batch = [(RatingChange, Bool)]()
        let decoder = JSONDecoder()
        // Check just this edit's parents, including any already deferred in this
        // pass. Never materialize all foreign/missing receipts for every page.
        try statement("""
            SELECT 1 FROM rating_receipt WHERE id=? AND (accepted<0 OR (accepted IS NULL AND local=0))
            """) { parent in
            func unavailable(_ id: UUID) throws -> Bool {
                if missing.contains(id) { return true }
                sqlite3_reset(parent)
                try check(sqlite3_bind_text(parent, 1, id.uuidString, -1,
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK)
                let step = sqlite3_step(parent)
                try check(step == SQLITE_ROW || step == SQLITE_DONE)
                if step == SQLITE_ROW { missing.insert(id) }
                return step == SQLITE_ROW
            }
            try scan("""
                SELECT p.seq,c.digest,c.payload,r.initial FROM rating_outbox p
                CROSS JOIN rating_change c LEFT JOIN rating_receipt r ON r.id=c.id
                WHERE p.seq>? AND c.id=p.id AND r.accepted IS NULL AND coalesce(r.local,1)=1 ORDER BY p.seq
                """, flag: flag) { q in
                let key = String(cString: sqlite3_column_text(q, 1))
                if !stream.accepts(star: !key.contains("\u{1f}")) { return true }
                guard accepts(RatingChange.photoID(key)) || localOriginals.contains(key) else { return true }
                let data = Data(bytes: sqlite3_column_blob(q, 2), count: Int(sqlite3_column_bytes(q, 2)))
                let edit = try decoder.decode(RatingChange.self, from: data)
                if try edit.base.contains(where: unavailable) {
                    missing.insert(edit.id)
                } else {
                    batch.append((edit, sqlite3_column_int(q, 3) != 0))
                }
                return batch.count < 100
            }
        }
        return batch
    }
}

extension SyncJournal {
    // A temporary table belongs to this connection only. It can spill to disk
    // and disappears on cancellation, a network failure or process exit.
    func preparePeople(service: String) throws -> PeopleCheckpoint {
        try execute("""
            PRAGMA temp_store=FILE;
            CREATE TEMP TABLE incoming_people(
                seq INTEGER PRIMARY KEY,entity TEXT,version TEXT UNIQUE,frame TEXT,model TEXT,payload TEXT
            );
            """)
        let prior = try peopleCheckpoint()
        if prior.service == nil {
            // Claim pre-service revisions only on the first connection.
            try statement("INSERT OR IGNORE INTO people_owner SELECT version,? FROM people_event WHERE pending=1") { q in
                try bind(q, [service])
                try check(sqlite3_step(q) == SQLITE_DONE)
            }
        }
        try statement("UPDATE people_owner SET service=? WHERE service IS NULL") { q in
            // Edits made during the previous initial pull belong to that service.
            try bind(q, [prior.service ?? service])
            try check(sqlite3_step(q) == SQLITE_DONE)
        }
        return prior
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func bind(_ q: OpaquePointer, _ values: [String?]) throws {
        for (index, value) in values.enumerated() {
            try check(sqlite3_bind_text(q, Int32(index + 1), value, -1,
                       unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK)
        }
    }

    func stagePeople(_ events: [PeopleEdit], reset: Bool) throws {
        if reset {
            position = 0
            waiting.removeAll()
            neededModels.removeAll()
            retryPeople = false
            try execute("DELETE FROM incoming_people")
        }
        if events.isEmpty { return }
        // A page transaction bounds the cost of spilling the temp table to disk.
        // On any failure the private connection closes and discards all staging.
        try execute("BEGIN")
        let encoder = JSONEncoder()
        try statement("INSERT INTO incoming_people(entity,version,frame,model,payload) VALUES (?,?,?,?,?)") { q in
            for edit in events {
                if edit.profile != nil && neededModels.contains(edit.id.uuidString) { retryPeople = true }
                guard ["Mac", "Web"].contains(edit.source),
                      (edit.person == nil) != (edit.profile == nil), edit.person?.valid != false,
                      edit.person?.pose == nil || edit.person?.pose?.subject == edit.id,
                      edit.person?.colors == nil || edit.person?.colors?.subject == edit.id else {
                    throw fault("共享人物标注格式异常")
                }
                sqlite3_reset(q)
                let json = String(decoding: try encoder.encode(edit), as: UTF8.self)
                try bind(q, [edit.id.uuidString, edit.version.uuidString, edit.person?.frame, edit.person?.model, json])
                try check(sqlite3_step(q) == SQLITE_DONE)
            }
        }
        try execute("COMMIT")
    }

    struct PeopleCheckpoint: Equatable {
        let service: String?
        let cursor: String?
        let colorCursor: String?

        // Legacy decoders acknowledged entire versions but did not store
        // colors. Re-read once, and again only after a legacy client advances.
        var needsColorReplay: Bool { cursor != nil && cursor != colorCursor }
    }

    func peopleCheckpoint() throws -> PeopleCheckpoint {
        try statement("""
            SELECT (SELECT service FROM people_service WHERE id=1),
                   (SELECT version FROM people_event WHERE pending=0 ORDER BY seq DESC LIMIT 1),
                   (SELECT id FROM person_color_cursor WHERE stream='people')
            """) { q in
            try check(sqlite3_step(q) == SQLITE_ROW)
            return PeopleCheckpoint(service: sqlite3_column_text(q, 0).map { String(cString: $0) },
                                    cursor: sqlite3_column_text(q, 1).map { String(cString: $0) },
                                    colorCursor: sqlite3_column_text(q, 2).map { String(cString: $0) })
        }
    }

    // Only a complete replacement may retire the previous service's cursor.
    // Compare typed values because JSON key order can differ on an exact echo.
    func publishPeople(after prior: PeopleCheckpoint, replacement: String?, flag: StopFlag) throws -> PeopleCheckpoint {
        try execute("BEGIN IMMEDIATE")
        do {
            guard try peopleCheckpoint() == prior else { throw fault("人物同步进度已变化，请重试") }
            try statement("""
                SELECT i.payload,e.payload,e.pending FROM incoming_people i CROSS JOIN people_event e
                WHERE e.version=i.version AND i.payload<>e.payload
                """) { q in
                let decoder = JSONDecoder()
                func edit(_ column: Int32) throws -> PeopleEdit {
                    let data = Data(bytes: sqlite3_column_blob(q, column), count: Int(sqlite3_column_bytes(q, column)))
                    return try decoder.decode(PeopleEdit.self, from: data)
                }
                while true {
                    let step = sqlite3_step(q)
                    if step == SQLITE_DONE { break }
                    try check(step == SQLITE_ROW)
                    let incoming = try edit(0), existing = try edit(1)
                    if incoming == existing { continue }
                    // The only permitted difference is a previously ignored
                    // colors field on a confirmed echo from the same service.
                    if prior.needsColorReplay, prior.service == replacement,
                       sqlite3_column_int(q, 2) == 0, existing.person?.colors == nil,
                       var person = incoming.person, person.colors != nil {
                        person.colors = nil
                        let legacy = PeopleEdit(id: incoming.id, version: incoming.version, base: incoming.base,
                                                profile: nil, person: person, source: incoming.source)
                        if legacy == existing { continue }
                    }
                    throw fault("共享人物版本重复，已保留本机修改")
                }
            }
            if let replacement {
                // Each echo advances the confirmed cursor. It can arrive after
                // its local child was edited. Keep the confirmed stream before
                // the unsent one when a rollback makes both pending again.
                if prior.cursor != nil {
                    try execute("""
                        WITH unsent AS MATERIALIZED (
                            SELECT seq,(SELECT max(seq) FROM people_event) + row_number() OVER(ORDER BY seq) AS next
                            FROM people_event WHERE pending=1
                        )
                        UPDATE people_event SET seq=unsent.next FROM unsent WHERE people_event.seq=unsent.seq
                        """)
                }
                try execute("UPDATE people_event SET pending=1 WHERE pending=0")
                try statement("INSERT OR REPLACE INTO people_service VALUES(1,?)") { q in
                    try bind(q, [replacement])
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
            }
            try execute("""
                INSERT OR REPLACE INTO people_event(entity,version,frame,model,pending,payload)
                    SELECT entity,version,frame,model,0,payload FROM incoming_people ORDER BY seq;
                DELETE FROM incoming_people;
                INSERT OR REPLACE INTO person_color_cursor
                    SELECT 'people',version FROM people_event WHERE pending=0 ORDER BY seq DESC LIMIT 1;
                """)
            let next = try peopleCheckpoint()
            if flag.value { try execute("ROLLBACK"); return prior }
            try execute("COMMIT")
            return next
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}

extension SyncJournal {
    // A restored profile can come *after* the annotations that reference it.
    // Defer their entire revision chain, then reconsider it once the profile
    // has actually arrived. A stale or foreign chain stays blocked for this run.
    func pendingPeople(frames: Set<String>, blocked: inout Set<UUID>, flag: StopFlag) throws -> [PeopleEdit] {
        let decoder = JSONDecoder()
        var batch = [PeopleEdit]()
        var heads = [UUID: UUID]()
        var profiles = Set<String>()
        try statement("""
            SELECT (SELECT version FROM people_event WHERE entity=?1 AND pending=0 ORDER BY seq DESC LIMIT 1),
                EXISTS(SELECT 1 FROM people_event e WHERE entity=?1 AND pending=1 AND NOT EXISTS (
                    SELECT 1 FROM people_owner o WHERE o.version=e.version
                        AND (o.service IS NULL OR o.service=(SELECT service FROM people_service))
                ))
            """) { state in
            try statement("SELECT 1 FROM people_event WHERE entity=? AND pending=0 AND frame IS NULL LIMIT 1") { model in
                try scan("""
                    SELECT seq,frame,payload FROM people_event WHERE pending=1 AND seq>? ORDER BY seq
                    """, flag: flag) { q in
                    if let frame = sqlite3_column_text(q, 1), !frames.contains(String(cString: frame)) { return true }
                    let bytes = Data(bytes: sqlite3_column_blob(q, 2), count: Int(sqlite3_column_bytes(q, 2)))
                    let edit = try decoder.decode(PeopleEdit.self, from: bytes)
                    guard !waiting.contains(edit.id), !blocked.contains(edit.id) else { return true }
                    var base = heads[edit.id]?.uuidString
                    if base == nil {
                        sqlite3_reset(state)
                        try bind(state, [edit.id.uuidString])
                        try check(sqlite3_step(state) == SQLITE_ROW)
                        if sqlite3_column_int(state, 1) != 0 { blocked.insert(edit.id); return true }
                        base = sqlite3_column_text(state, 0).map { String(cString: $0) }
                    }
                    // A sibling can only be ordered by the service, which recorded
                    // its clock correction when it first accepted that revision.
                    guard base == edit.base?.uuidString || (base != nil && edit.base != nil && edit.at != nil)
                    else { blocked.insert(edit.id); return true }
                    for id in [edit.person?.model, edit.person?.proposal?.model].compactMap({ $0 })
                        where !id.isEmpty && !profiles.contains(id) {
                        sqlite3_reset(model)
                        try bind(model, [id])
                        let step = sqlite3_step(model)
                        if step == SQLITE_DONE {
                            neededModels.insert(id)
                            waiting.insert(edit.id)
                            return true
                        }
                        try check(step == SQLITE_ROW)
                        profiles.insert(id)
                    }
                    if edit.profile != nil { profiles.insert(edit.id.uuidString) }
                    heads[edit.id] = edit.version
                    batch.append(edit)
                    return batch.count < 64
                }
            }
        }
        if batch.isEmpty && retryPeople && !flag.value {
            position = 0
            waiting.removeAll()
            neededModels.removeAll()
            retryPeople = false
            return try pendingPeople(frames: frames, blocked: &blocked, flag: flag)
        }
        return batch
    }
}
