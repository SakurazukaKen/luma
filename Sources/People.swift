import Foundation
import SQLite3

struct ModelProfile: Codable, Equatable {
    var cn = "", aliases = "", homepage = "", notes = ""

    func matchesName(_ query: String) -> Bool {
        query.isEmpty || cn.localizedStandardContains(query) || aliases.localizedStandardContains(query)
    }
}

// A tentative human annotation never enters confirmed fields or AI samples.
struct PersonProposal: Codable, Equatable {
    var model = ""
    var cos = CosSelection()
}

// Only this explicit decision travels with a person. A missing decision means
// an older/untouched record, nil tags withdraw it and [] rejects every tag.
struct ManualPose: Codable, Equatable {
    let subject: UUID
    let tags: [String]?

    var summary: String {
        guard let tags else { return "已撤回" }
        return tags.isEmpty ? "否决全部" : tags.joined(separator: "、")
    }

    var valid: Bool {
        guard let tags else { return true }
        return tags.count <= 16 && Set(tags).count == tags.count && tags.allSatisfy(Self.validTag)
    }

    static func validTag(_ tag: String) -> Bool {
        PhotoCollection.portable(tag, limit: 40) && tag.rangeOfCharacter(from: CharacterSet(charactersIn: ",，、")) == nil
    }
}

struct Occurrence: Codable, Equatable {
    enum Role: String, Codable, CaseIterable {
        case primary, secondary, background, ignored
        var isSubject: Bool { self == .primary || self == .secondary }
        var title: String {
            switch self {
            case .primary: return "主要"
            case .secondary: return "次要"
            case .background: return "背景"
            case .ignored: return "忽略"
            }
        }
    }
    let frame: String
    var box: [Double] // Left, top, right, bottom in the oriented frame, normalized to 0...1.
    var role: Role
    var model = "", look = "", session = ""
    var representative = false
    var cos: CosSelection?
    var proposal: PersonProposal?
    var pose: ManualPose?
    var colors: ManualColors?

    // Role changes may park a decision. Redrawing the box withdraws it.
    func retainedPose(from prior: Occurrence?) -> ManualPose? {
        guard let pose = prior?.pose else { return nil }
        return box == prior?.box ? pose : ManualPose(subject: pose.subject, tags: nil)
    }

    func retainedColors(from prior: Occurrence?) -> ManualColors? {
        guard let colors = prior?.colors else { return nil }
        return box == prior?.box ? colors : ManualColors(subject: colors.subject)
    }

    var valid: Bool {
        NormalizedBox(box) != nil && colors?.valid != false &&
            (model.isEmpty ? !representative : UUID(uuidString: model)?.uuidString == model) &&
            labelValid(look, 160) && labelValid(session, 160) && pose?.valid != false
    }
}

private func labelValid(_ value: String, _ limit: Int) -> Bool {
    value.unicodeScalars.count <= limit && value.unicodeScalars.allSatisfy {
        switch $0.properties.generalCategory {
        case .control, .format, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator: return false
        case .spaceSeparator: return $0 == " "
        default: return true
        }
    }
}

struct PeopleEdit: Codable, Identifiable, Equatable {
    let id: UUID
    let version: UUID
    let base: UUID?
    let profile: ModelProfile?
    let person: Occurrence?
    let source: String
    var at: Int64? = nil
    var offset: Int64? = nil
    var device: UUID? = nil
}

extension Ratings {
    // The directory and the set wall consume the same human decisions.
    // Keep this clock independent of ratings, transfer receipts and caches.
    func watchPeopleEdits() throws {
        try peopleSQL("CREATE TABLE IF NOT EXISTS local_people(id INTEGER PRIMARY KEY, payload TEXT NOT NULL)")
        try watchPeopleTables(in: "main", tables: [
            "local_people", "face_correction", "people_event", "people_owner", "people_service", "photo_correction"
        ])
    }

    func watchPeopleTables(in schema: String, tables: [String]) throws {
        try peopleSQL("CREATE TABLE IF NOT EXISTS \(schema).people_epoch(id INTEGER PRIMARY KEY, revision INTEGER NOT NULL)")
        try peopleSQL("INSERT OR IGNORE INTO \(schema).people_epoch VALUES (1,0)")
        for table in tables {
            // A never-scanned library has no photo identity journal yet.
            if table == "photo_correction", sqlite3_table_column_metadata(db, schema, table, nil, nil, nil, nil, nil, nil) != SQLITE_OK { continue }
            for operation in ["insert", "update", "delete"] {
                try peopleSQL("""
                    CREATE TRIGGER IF NOT EXISTS \(schema).people_watch_\(table)_\(operation)
                    AFTER \(operation) ON \(table) BEGIN UPDATE people_epoch SET revision=revision+1; END
                    """)
            }
        }
    }

    func peopleEditRevision() throws -> Int64 {
        guard let revision = try payloads(Int64.self, "SELECT revision FROM main.people_epoch WHERE id=1").first
        else { throw fault("无法读取人物标注版本") }
        return revision
    }

    func preparePeople() throws {
        guard sqlite3_exec(db, """
            CREATE TABLE IF NOT EXISTS cos_rejection(
              entity TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(entity,payload)
            );
            CREATE TABLE IF NOT EXISTS review_unknown(subject TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS face_correction(seq INTEGER PRIMARY KEY, payload TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS session_batch(seq INTEGER PRIMARY KEY, payload TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS person_pose(
              frame TEXT NOT NULL, entity TEXT NOT NULL, box TEXT NOT NULL, payload TEXT NOT NULL,
              PRIMARY KEY(frame,entity,box)
            );
            CREATE TABLE IF NOT EXISTS people_event(
              seq INTEGER PRIMARY KEY, entity TEXT NOT NULL, version TEXT UNIQUE NOT NULL,
              frame TEXT, model TEXT, pending INTEGER NOT NULL, payload TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS people_owner(version TEXT PRIMARY KEY, service TEXT);
            CREATE TABLE IF NOT EXISTS person_color_cursor(stream TEXT PRIMARY KEY, id TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS people_service(id INTEGER PRIMARY KEY, service TEXT NOT NULL);
            CREATE TRIGGER IF NOT EXISTS people_local AFTER INSERT ON people_event WHEN NEW.pending=1
              BEGIN
                INSERT OR IGNORE INTO people_owner VALUES(NEW.version,(SELECT service FROM people_service));
              END;
            CREATE INDEX IF NOT EXISTS people_frame ON people_event(frame);
            CREATE INDEX IF NOT EXISTS people_model ON people_event(model);
            CREATE INDEX IF NOT EXISTS people_entity ON people_event(entity,pending DESC,seq DESC);
            CREATE INDEX IF NOT EXISTS people_pending ON people_event(pending,seq);
            CREATE VIEW IF NOT EXISTS people_current AS
              SELECT * FROM people_event e WHERE seq=(
                SELECT seq FROM people_event WHERE entity=e.entity AND pending>=0 ORDER BY pending DESC,seq DESC LIMIT 1
              );
            CREATE TABLE IF NOT EXISTS person_pose_binding AS
              SELECT p.entity,e.version FROM person_pose p JOIN people_current e USING(frame,entity)
              WHERE p.box=json_extract(e.payload,'$.person.box');
            CREATE UNIQUE INDEX IF NOT EXISTS person_pose_subject ON person_pose_binding(entity);
            """, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    @discardableResult
    func peopleSQL(_ sql: String, _ values: [String?] = []) throws -> [PeopleEdit] {
        try payloads(PeopleEdit.self, sql, values)
    }

    @discardableResult
    func payloads<T: Decodable>(_ type: T.Type, _ sql: String, _ values: [String?] = []) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw error() }
        defer { sqlite3_finalize(statement) }
        for (i, value) in values.enumerated() {
            guard sqlite3_bind_text(statement, Int32(i + 1), value, -1,
                                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else { throw error() }
        }
        var rows = [T]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return rows
            case SQLITE_ROW:
                let json = String(cString: sqlite3_column_text(statement, 0))
                rows.append(try JSONDecoder().decode(type, from: Data(json.utf8)))
            default: throw error()
            }
        }
    }

    // Manually detached copies have an independent local namespace.
    func annotationFrame(_ shot: Shot) -> String? {
        identities.corrections.annotationFrame(shot)
    }

    func people(on shot: Shot) throws -> [PeopleEdit] {
        try peopleSQL("SELECT payload FROM people_current WHERE frame=? ORDER BY entity", [annotationFrame(shot)])
    }

    func profiles() throws -> [PeopleEdit] {
        try peopleSQL("SELECT payload FROM people_current WHERE frame IS NULL ORDER BY entity")
            .sorted { $0.profile!.cn < $1.profile!.cn }
    }

    func records(for model: UUID) throws -> [PeopleEdit] {
        try peopleSQL("SELECT payload FROM people_current WHERE model=? ORDER BY seq DESC", [model.uuidString])
    }

    func saveProfile(_ value: ModelProfile, replacing prior: PeopleEdit? = nil) throws -> PeopleEdit {
        guard prior?.person == nil, !value.cn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              labelValid(value.cn, 80), [value.aliases, value.homepage, value.notes].allSatisfy({ labelValid($0, 400) })
        else { throw fault("请填写 CN（最多 80 字），其他字段最多 400 个可见字符") }
        return try savePeople(value, nil, prior)
    }

    func savePerson(_ value: Occurrence, on shot: Shot, replacing prior: PeopleEdit? = nil) throws -> PeopleEdit {
        guard annotationFrame(shot) == value.frame, prior == nil || prior?.person?.frame == value.frame,
              value.valid else { throw fault("请核对画面版本、人物区域和妆造、场次（各 160 字以内）") }
        var value = value
        // The pose editor alone can confirm tags. General edits may lack the
        // field, change subject priority or hide a person without losing them.
        guard value.pose == nil || value.pose == prior?.person?.pose else {
            throw fault("姿势对应的人物或版本已变化，请重新核对")
        }
        value.pose = value.retainedPose(from: prior?.person)
        if let colors = value.colors, colors != prior?.person?.colors {
            guard let prior, colors.subject == prior.id, value.role.isSubject,
                  prior.person?.role.isSubject == true, prior.person?.box == value.box,
                  try peopleConflict(prior) == nil, try !peopleNeedsReview(prior)
            else { throw fault("请先保存并核对主要或次要人物的区域与冲突，再标注颜色") }
        } else {
            value.colors = value.retainedColors(from: prior?.person)
        }
        // Editors that only change a model or box omit cos. Clearing all
        // three selections requires an explicit empty CosSelection.
        value.cos = (value.cos ?? prior?.person?.cos)?.normalized
        let catalog = try cosLibrary.entries().indexed
        try value.cos?.validate(in: catalog)
        value.proposal = value.proposal ?? prior?.person?.proposal
        if var proposal = value.proposal {
            var combined = value.cos ?? CosSelection()
            proposal.cos = proposal.cos.normalized
            if !value.model.isEmpty { proposal.model = "" }
            for key in [\CosSelection.work, \.character, \.costume] {
                if combined[keyPath: key].isEmpty { combined[keyPath: key] = proposal.cos[keyPath: key] }
                else { proposal.cos[keyPath: key] = "" }
            }
            try combined.validate(in: catalog)
            value.proposal = proposal
        }
        for model in [value.model, value.proposal?.model ?? ""] where !model.isEmpty {
            guard try !peopleSQL("SELECT payload FROM people_current WHERE entity=? AND frame IS NULL",
                                 [model]).isEmpty else { throw fault("请选择已有模特档案") }
        }
        let saved = try savePeople(nil, value, prior)
        if let prior {
            NotificationCenter.default.post(name: .cosHistoryInvalidated, object: prior.id)
        }
        return saved
    }

    private func savePeople(_ profile: ModelProfile?, _ person: Occurrence?, _ prior: PeopleEdit?) throws -> PeopleEdit {
        if let prior {
            guard try peopleSQL("SELECT payload FROM people_current WHERE entity=?", [prior.id.uuidString]).first == prior
            else { throw fault("已在其他位置修改，请重新打开核对") }
        }
        let edit = PeopleEdit(id: prior?.id ?? UUID(), version: UUID(), base: prior?.version,
                              profile: profile, person: person, source: "Mac", at: RatingChange.now, offset: identities.clockOffset)
        try appendPeople(edit, pending: true)
        return edit
    }

    func appendPeople(_ edit: PeopleEdit, pending: Bool) throws {
        let payload = String(decoding: try JSONEncoder().encode(edit), as: UTF8.self)
        try peopleSQL("INSERT OR REPLACE INTO people_event(entity,version,frame,model,pending,payload) VALUES (?,?,?,?,?,?)",
                      [edit.id.uuidString, edit.version.uuidString, edit.person?.frame, edit.person?.model,
                       pending ? "1" : "0", payload])
        if pending { identities.localPeopleCommitted?() }
    }
}

extension Ratings {
    func appearances(for item: CosEntry) throws -> [PeopleEdit] {
        let field: String
        switch item.type {
        case .series: return []
        case .work: field = "work"
        case .character: field = "character"
        case .costume: field = "costume"
        }
        return try peopleSQL("""
            SELECT payload FROM people_current
            WHERE frame IS NOT NULL AND json_extract(payload, ?) = ?
            ORDER BY seq DESC
            """, ["$.person.cos." + field, item.id])
    }
}
