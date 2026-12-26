import Foundation
import SQLite3

struct PhotoEvidence: Codable, Equatable {
    let digest: String
    let stamp: FileStamp?  // A server digest alone never proves the SMB file is present.
    let changeSeconds: Int
    let changeNanos: Int
    var capture: Capture?
    // Paired JPG establishes the displayed frame. Other companions are
    // cached for transfer verification only, never for rating identity.
    var jpegFrame: String?
    var discrepancy: String?
    var companions: [String: PhotoEvidence]?
    var sharedSize: Int64? // Candidate selection only, never evidence of a mounted original.

    static func read(_ url: URL, cached: Self?, paired: Bool = false, flag: StopFlag? = nil) throws -> Self {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw fault("照片暂不可读") }
        let stamp = try FileStamp(info)
        let change = info.st_ctimespec
        if let cached, (!paired || cached.jpegFrame != nil), cached.stamp == stamp, cached.changeSeconds == change.tv_sec,
            cached.changeNanos == change.tv_nsec { return cached }
        let frame = paired ? JPEGFrame() : nil
        let digest = try streamHash(url, frame: frame, traffic: { _, _ in try flag?.checkpoint() }).base64EncodedString()
        let visual = paired ? frame?.digest(url) ?? digest : nil
        guard try FileStamp.read(url) == stamp else { throw fault("照片已变化") }
        return Self(digest: digest, stamp: stamp, changeSeconds: change.tv_sec, changeNanos: change.tv_nsec,
                    jpegFrame: visual)
    }
}

extension Shot {
    // A sidecar can sort before a TIFF/HEIC. Only a photo may establish identity.
    var photoName: String? { raw ?? jpg ?? files.first { otherTypes.contains(ext($0)) } }
    var pairedDigest: String? {
        guard paired, let jpg else { return nil }
        return sharedDigests?[jpg] ?? evidence?.companions?[jpg]?.digest
    }

    var annotationVersion: String? {
        guard paired, let jpg, let evidence else { return frameVersion }
        let visual = evidence.jpegFrame ?? evidence.companions?[jpg]?.jpegFrame ?? pairedDigest
        return visual.map { evidence.digest + "." + $0 }
    }

    // Confirmations and previews still require both exact file digests.
    var frameVersion: String? {
        guard let digest = evidence?.digest else { return nil }
        if !paired { return digest }
        return pairedDigest.map { digest + "." + $0 }
    }
    var cacheID: String {
        #if LUMA2
        if let browseID { return id + "." + browseID }
        #endif
        return id + (frameVersion ?? evidence.map { $0.digest + ".unverified" } ?? "")
    }

    var capture: Capture? { evidence?.capture }
    func identified(_ cached: PhotoEvidence?, offline: Bool = false, checkGroup: Bool = false, flag: StopFlag? = nil) -> Shot {
        var copy = self
        if let photoName {
            copy.evidence = offline ? cached : try? PhotoEvidence.read(file(path(photoName)), cached: cached, flag: flag)
        }
        if !offline, var proof = copy.evidence, let photoName {
            var members = [String: PhotoEvidence]()
            for name in files where name != photoName && (checkGroup || (paired && name == jpg)) {
                members[name] = try? PhotoEvidence.read(file(path(name)), cached: cached?.companions?[name], paired: paired && name == jpg, flag: flag)
            }
            let pair = paired ? jpg.flatMap { members[$0] } : nil
            let oldPair = jpg.flatMap { proof.companions?[$0] }
            proof.companions = members.isEmpty ? nil : members
            if proof.capture == nil || pair != oldPair || proof.capture?.companion != pair?.stamp || (paired && pair == nil) {
                var capture = Capture.read(file(path(photoName)))
                proof.discrepancy = nil
                if let jpg, let stamp = pair?.stamp, let extra = Capture.read(file(path(jpg))) {
                    proof.discrepancy = capture?.discrepancy(with: extra)
                    capture = (capture ?? Capture()).supplement(extra, stamp: stamp)
                }
                proof.capture = capture
            }
            copy.evidence = proof
        }
        copy.unidentified = copy.evidence == nil
        return copy
    }
}

// Path IDs stay in transfer and recycle manifests. A first scan can identify
// the current photo, but cannot establish which photo earned an old rating.
final class PhotoIdentities {
    // Wake the shared client only for local journal commits. Applying remote
    // pages or acknowledging a catalog echo must never schedule another send.
    var localPeopleCommitted: (() -> Void)?
    var localRatingsCommitted: (([RatingChange]) -> Void)?
    private(set) var ratingLibrary: UUID?
    private(set) var clockOffset: Int64?
    private let db: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var ready = false
    private(set) var cached = [String: PhotoEvidence]()
    private(set) var initialPhoto = [String: String]()
    private(set) var migrated = false
    private(set) var legacyMatches = [String: String]()
    // Invalidate read-only projections without comparing every head on the main thread.
    private(set) var ratingRevision: UInt64 = 0
    private(set) var version = [String: Set<UUID>]() {
        didSet { ratingRevision &+= 1 }
    }
    private(set) var current = [String: RatingState]()
    private(set) var pendingLocal = [String: [String]]()
    private(set) var fields = [String: Set<String>]()
    private(set) var ratings = [String: Int]()

    private(set) var corrections = PhotoCorrections()

    #if LUMA2
    func installPreviousCopies(_ copies: PreviousCopies, source: [Shot] = [], local: [Shot] = []) {
        corrections.previousCopies = copies
        bindExistingRatings(source)
        bindExistingRatings(local)
        ratingRevision &+= 1
    }

    private func bindExistingRatings(_ shots: [Shot]) {
        guard !pendingLocal.isEmpty, !corrections.previousCopies.isEmpty else { return }
        for shot in shots {
            guard let key = shot.browseID, pendingLocal[key] != nil,
                  let id = corrections.previousIdentity(shot), corrections.previousCopies.journals[id] == nil,
                  current[corrections.previousCopies.journal(id)] == nil else { continue }
            corrections.previousCopies.bind(key, to: id)
            ratingRevision &+= 1
        }
    }
    #endif

    func record(_ event: PhotoCorrection, transaction: (_ insert: () throws -> Void) throws -> Void = { try $0() }) throws {
        try transaction { try insert(event, sequence: corrections.events.count + 1) }
        corrections.apply(event)
    }

    private func insert(_ event: PhotoCorrection, sequence: Int) throws {
        try statement("INSERT INTO photo_correction(sequence, payload) VALUES (?,?)") { q in
            sqlite3_bind_int64(q, 1, Int64(sequence))
            _ = try JSONEncoder().encode(event).withUnsafeBytes {
                sqlite3_bind_blob(q, 2, $0.baseAddress, Int32($0.count), transient)
            }
            try check(sqlite3_step(q) == SQLITE_DONE)
        }
    }

    private func prepareJournal() throws {
        try execute("""
            CREATE TABLE IF NOT EXISTS photo_correction(sequence INTEGER PRIMARY KEY, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS rating_change(
                id TEXT PRIMARY KEY, digest TEXT NOT NULL, active INTEGER NOT NULL, payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS browse_change(
                id TEXT PRIMARY KEY, digest TEXT NOT NULL, active INTEGER NOT NULL, payload BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS by_browse_version ON browse_change(digest, active);
            CREATE TABLE IF NOT EXISTS catalog_binding(
                catalog TEXT NOT NULL, image INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(catalog,image)
            );
            CREATE INDEX IF NOT EXISTS by_photo ON rating_change(digest, active);
            """)
    }

    init(_ handle: OpaquePointer, url: URL) throws {
        db = handle
        guard sqlite3_table_column_metadata(db, nil, "photo_copy", nil, nil, nil, nil, nil, nil) == SQLITE_OK else { return }
        ready = true
        try prepareJournal()
        if sqlite3_table_column_metadata(db, nil, "rating_clock", nil, nil, nil, nil, nil, nil) == SQLITE_OK {
            try rows("SELECT library,correction FROM rating_clock WHERE service=(SELECT service FROM rating_service)") {
                ratingLibrary = UUID(uuidString: String(cString: sqlite3_column_text($0, 0)))
                clockOffset = sqlite3_column_int64($0, 1)
            }
        }
        try rows("SELECT payload FROM photo_correction ORDER BY sequence") { q in
            let data = Data(bytes: sqlite3_column_blob(q, 0), count: Int(sqlite3_column_bytes(q, 0)))
            corrections.apply(try JSONDecoder().decode(PhotoCorrection.self, from: data))
        }
        if !corrections.links.isEmpty { try bindLegacyLinks(url: url) }
        try rows("SELECT payload FROM rating_change WHERE active=1 ORDER BY id") { q in
            publish(try decode(q))
        }
        try rows("SELECT payload FROM browse_change WHERE active=1 ORDER BY id") { q in
            publish(try decode(q))
        }
        if sqlite3_table_column_metadata(db, nil, "rating", "legacy_digest", nil, nil, nil, nil, nil) == SQLITE_OK {
            migrated = true
            try rows("SELECT id, legacy_digest FROM rating WHERE legacy_digest IS NOT NULL") { q in
                legacyMatches[String(cString: sqlite3_column_text(q, 0))] = String(cString: sqlite3_column_text(q, 1))
            }
        }
        try rows("SELECT path, original, evidence FROM photo_copy") { q in
            let id = String(cString: sqlite3_column_text(q, 0))
            initialPhoto[id] = String(cString: sqlite3_column_text(q, 1))
            cached[id] = try JSONDecoder().decode(PhotoEvidence.self, from: Data(bytes: sqlite3_column_blob(q, 2), count: Int(sqlite3_column_bytes(q, 2))))
        }
        // Preserve explicit clears from the pre-journal identity store.
        try rows("SELECT digest, stars FROM photo_rating WHERE stars BETWEEN 0 AND 5") { q in
            ratings[String(cString: sqlite3_column_text(q, 0))] = Int(sqlite3_column_int(q, 1))
        }
    }

    // Earlier versions only recorded a local correction. Remember the
    // upgrade library once, without enqueueing those records for upload.
    private func bindLegacyLinks(url: URL) throws {
        try execute("CREATE TABLE IF NOT EXISTS photo_link_owner(id INTEGER PRIMARY KEY, library TEXT NOT NULL)")
        func load() throws {
            try rows("SELECT library FROM photo_link_owner WHERE id=1") {
                corrections.legacyLibrary = String(cString: sqlite3_column_text($0, 0))
            }
        }
        try load()
        if let owner = corrections.legacyLibrary, owner != "local" { return }
        var owner = "unscoped"
        if corrections.legacyLibrary == nil, let id = ratingLibrary, let service = try ratingService() {
            owner = Ratings.sharedSetLibrary(service: service, id: id)
        } else {
            // Old journals lack a library ID. Bind only when the configured
            // source accounts for both paths. Never guess from matching digests.
            let root = LibrarySettings().source
            if !root.isEmpty, root != "/", corrections.events.allSatisfy({ event in
                guard event.library == nil, case let .link(_, _, source) = event.action else { return true }
                return event.copy.path.hasPrefix(root + "/") && source.hasPrefix(root + "/")
            }) {
                owner = Ratings.localSetLibrary(url: url, root: root)
            }
        }
        try statement("""
            INSERT INTO photo_link_owner VALUES(1,?)
            ON CONFLICT(id) DO UPDATE SET library=excluded.library WHERE library='local'
            """) { q in
            sqlite3_bind_text(q, 1, owner, -1, transient)
            try check(sqlite3_step(q) == SQLITE_DONE)
        }
        try load()
    }

    private func check(_ ok: Bool) throws {
        if !ok { throw fault(String(cString: sqlite3_errmsg(db))) }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func statement(_ sql: String, _ body: (OpaquePointer) throws -> Void) throws {
        var q: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK)
        defer { sqlite3_finalize(q) }
        try body(q!)
    }

    private func rows(_ sql: String, _ read: (OpaquePointer) throws -> Void) throws {
        try statement(sql) { q in
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { return }
                try check(step == SQLITE_ROW)
                try read(q)
            }
        }
    }

    func index(_ shots: [Shot], receipts readReceipts: () -> [String: BinMember], stars: [String: Int],
               backup: () throws -> Void) throws {
        let changes = shots.filter { $0.evidence != nil && $0.evidence != cached[$0.id] }
        var promotions = [String: String]()
        #if LUMA2
        bindExistingRatings(shots)
        for shot in shots {
            guard let proof = shot.evidence, let local = shot.browseVersion, local.primary.matches(proof) else { continue }
            if let jpeg = local.jpeg {
                guard let name = shot.jpg, let pair = proof.companions?[name], jpeg.matches(pair) else { continue }
            }
            if version[local.key] != nil { promotions[local.key] = corrections.identity(shot) }
            // A historical receipt is never enough. Re-read and compare the
            // exact selected original before publishing a new local edit.
            if let id = corrections.previousIdentity(shot), id == proof.digest {
                let key = corrections.previousCopies.journal(id)
                if key.hasPrefix("local:receipt:"), pendingLocal[key] == [shot.folder] + shot.files {
                    promotions[key] = id
                }
            }
        }
        #endif
        guard !changes.isEmpty || !promotions.isEmpty || !migrated else { return }
        let receipts = !changes.isEmpty || (!migrated && !stars.isEmpty) ? readReceipts() : [:]
        var bindings = [String: String]()
        if !migrated {
            try backup()
            // Freeze historical proof before any future transfer of a replacement.
            for (id, value) in stars where value > 0 {
                if let proof = receipts[id] { bindings[id] = proof.digest.base64EncodedString() }
            }
        }
        var reviews = [PhotoCorrection]()
        var promoted = [RatingChange]()
        var heads = [String: [RatingChange]]()
        try execute("BEGIN IMMEDIATE")
        do {
            if !ready {
                try prepareJournal()
                try execute("""
                    CREATE TABLE photo_copy(path TEXT PRIMARY KEY, original TEXT NOT NULL, evidence BLOB NOT NULL);
                    CREATE TABLE photo_rating(digest TEXT PRIMARY KEY, stars INTEGER NOT NULL);
                    """)
            }
            if !migrated {
                try execute("ALTER TABLE rating ADD COLUMN legacy_digest TEXT")
                try saveMatches(bindings)
            }
            try statement("INSERT INTO photo_copy VALUES (?,?,?) ON CONFLICT(path) DO UPDATE SET evidence=excluded.evidence") { q in
                let encoder = JSONEncoder()
                for s in changes {
                    let evidence = s.evidence!
                    if let event = s.pairChange(since: cached[s.id]) {
                        reviews.append(event)
                        try insert(event, sequence: corrections.events.count + reviews.count)
                    }
                    sqlite3_reset(q)
                    sqlite3_bind_text(q, 1, s.id, -1, transient)
                    let original = receipts[s.id]?.digest.base64EncodedString() ?? evidence.digest
                    sqlite3_bind_text(q, 2, original, -1, transient)
                    _ = try encoder.encode(evidence).withUnsafeBytes { sqlite3_bind_blob(q, 3, $0.baseAddress, Int32($0.count), transient) }
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
            }
            var older = [String: Set<Int>]()
            if !promotions.isEmpty {
                for (id, photo) in migrated ? legacyMatches : bindings {
                    if let stars = stars[id], stars > 0 { older[photo, default: []].insert(stars) }
                }
            }
            for (key, photo) in promotions {
                // Undoing the first score returns to absence. Only an explicit
                // zero should conflict with a previously rated copy.
                let edits = current[key]?.choices.isEmpty == true ? [] : try history(key)
                // A local selection never saw another copy's stars. Keep those
                // as concurrent heads, including ratings predating the journal.
                if !edits.isEmpty && version[photo] == nil && heads[photo] == nil {
                    let values = ratings[photo].map { Set([$0]) } ?? older[photo] ?? []
                    for (index, stars) in values.sorted().enumerated() {
                        let source = "旧评分 · \(index + 1)"
                        try insert(RatingChange(id: UUID(), photo: photo, base: [], source: source,
                            before: RatingState(choices: [:]), after: RatingState(choices: [source: stars]), undoOf: nil))
                    }
                }
                for edit in edits {
                    let next = edit.assigned(to: photo)
                    try insert(next)
                    promoted.append(next)
                }
                try statement("DELETE FROM browse_change WHERE digest=?") { q in
                    sqlite3_bind_text(q, 1, key, -1, transient)
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
                heads[photo] = try self.changes(photo, active: true)
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        for (key, photo) in promotions {
            pendingLocal[key] = nil
            corrections.confirmed[key] = photo
            version[key] = nil
            current[key] = nil
        }
        for (photo, active) in heads {
            version[photo] = nil
            current[photo] = nil
            active.forEach(publish)
        }
        if !promoted.isEmpty { localRatingsCommitted?(promoted) }
        for event in reviews { corrections.apply(event) }
        ready = true
        if !migrated {
            legacyMatches = bindings
            migrated = true
        }
        for s in changes {
            cached[s.id] = s.evidence
            if initialPhoto[s.id] == nil { initialPhoto[s.id] = receipts[s.id]?.digest.base64EncodedString() ?? s.evidence?.digest }
        }
    }

    #if LUMA2
    // A rename changes the provisional browse key. Keep its history local,
    // including inactive parents, until normal content identification.
    func renameLocalSelection(_ old: String, to new: String, files: [String]) throws {
        guard ready, old != new, version[old] != nil else { return }
        let edits = try history(old)
        try execute("BEGIN IMMEDIATE")
        do {
            for edit in edits {
                var next = edit.assigned(to: new)
                next.localFiles = files
                next.observed = edit.observed
                try statement("UPDATE browse_change SET digest=?,payload=? WHERE id=? AND digest=?") { q in
                    sqlite3_bind_text(q, 1, new, -1, transient)
                    _ = try JSONEncoder().encode(next).withUnsafeBytes {
                        sqlite3_bind_blob(q, 2, $0.baseAddress, Int32($0.count), transient)
                    }
                    sqlite3_bind_text(q, 3, edit.id.uuidString, -1, transient)
                    sqlite3_bind_text(q, 4, old, -1, transient)
                    try check(sqlite3_step(q) == SQLITE_DONE && sqlite3_changes(db) == 1)
                }
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
        pendingLocal[old] = nil
        version[old] = nil
        current[old] = nil
        try changes(new, active: true).forEach(publish)
        ratingRevision &+= 1
    }
    #endif

    private func saveMatches(_ bindings: [String: String]) throws {
        try statement("UPDATE rating SET legacy_digest=? WHERE id=? AND stars>0 AND legacy_digest IS NULL") { q in
            for (id, digest) in bindings {
                sqlite3_reset(q)
                sqlite3_bind_text(q, 1, digest, -1, transient)
                sqlite3_bind_text(q, 2, id, -1, transient)
                try check(sqlite3_step(q) == SQLITE_DONE)
                guard sqlite3_changes(db) == 1 else { throw fault("旧评分有变化，请重新打开图库") }
            }
        }
    }

    func confirm(_ id: String, digest: String) throws {
        try saveMatches([id: digest])
        legacyMatches[id] = digest
    }

    private func decode(_ q: OpaquePointer) throws -> RatingChange {
        let data = Data(bytes: sqlite3_column_blob(q, 0), count: Int(sqlite3_column_bytes(q, 0)))
        return try JSONDecoder().decode(RatingChange.self, from: data)
    }

    private func publish(_ change: RatingChange) {
        let key = change.key
        if let field = change.field { fields[change.photo, default: []].insert(field) }
        version[key, default: []].insert(change.id)
        current[key] = current[key]?.merging(change) ?? change.after
        if change.localOnly {
            pendingLocal[key] = current[key]?.choices.isEmpty == true ? nil : change.localFiles ?? []
        }
    }

    // Only the verified journal has a shared outbox. Local edits use identical
    // version and undo rules without ever entering its triggers or receipts.
    private func journal(_ key: String) -> String {
        key.hasPrefix("local:") ? "browse_change" : "rating_change"
    }

    private func changes(_ digest: String, active: Bool) throws -> [RatingChange] {
        let condition = active ? "AND active=1 ORDER BY id" : "ORDER BY rowid"
        var result = [RatingChange]()
        try statement("SELECT payload FROM \(journal(digest)) WHERE digest=? " + condition) { q in
            sqlite3_bind_text(q, 1, digest, -1, transient)
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { return }
                try check(step == SQLITE_ROW)
                result.append(try decode(q))
            }
        }
        return result
    }

    func history(_ digest: String) throws -> [RatingChange] {
        ready ? try changes(digest, active: false) : []
    }

    // A transfer can outlive the view that selected it, or another SQLite
    // connection can commit a rating before this process refreshes its cache.
    func confirmRating(_ digest: String, stars: Int, version: Set<UUID>, shared: Bool) throws {
        let active = try changes(digest, active: true)
        guard Set(active.map(\.id)) == version, stars == 0 || !active.isEmpty,
              active.allSatisfy({ $0.after.conflict == nil && $0.after.stars == stars }) else {
            throw fault("评分已变化，请刷新图库")
        }
        guard shared else { return }
        try statement("""
            SELECT 1 FROM rating_change c LEFT JOIN rating_receipt r ON c.id=r.id
            WHERE c.digest=? AND (r.accepted IS NULL OR r.accepted<0) LIMIT 1
            """) { q in
            sqlite3_bind_text(q, 1, digest, -1, transient)
            let step = sqlite3_step(q)
            if step == SQLITE_ROW { throw fault("本机评分待提交，请先同步") }
            try check(step == SQLITE_DONE)
        }
    }

    private func isReplay(_ edit: RatingChange) throws -> Bool {
        var replay = false
        try statement("SELECT payload FROM \(journal(edit.key)) WHERE id=?") { q in
            sqlite3_bind_text(q, 1, edit.id.uuidString, -1, transient)
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { return }
            try check(step == SQLITE_ROW)
            guard try decode(q) == edit else { throw fault("评分操作标识重复，内容不一致") }
            replay = true
        }
        return replay
    }

    // Retire only versions the writer actually saw. A late sibling stays
    // active until one edit explicitly acknowledges both branches.
    private func insert(_ edit: RatingChange) throws {
        try statement("UPDATE \(journal(edit.key)) SET active=0 WHERE digest=? AND id=?") { q in
            sqlite3_bind_text(q, 1, edit.key, -1, transient)
            for id in edit.base {
                sqlite3_reset(q)
                sqlite3_bind_text(q, 2, id.uuidString, -1, transient)
                try check(sqlite3_step(q) == SQLITE_DONE)
                guard sqlite3_changes(db) == 1 else { throw fault("缺少共同评分版本，请先核对历史") }
            }
        }
        try statement("INSERT INTO \(journal(edit.key)) VALUES (?,?,1,?)") { q in
            sqlite3_bind_text(q, 1, edit.id.uuidString, -1, transient)
            sqlite3_bind_text(q, 2, edit.key, -1, transient)
            _ = try JSONEncoder().encode(edit).withUnsafeBytes {
                sqlite3_bind_blob(q, 3, $0.baseAddress, Int32($0.count), transient)
            }
            try check(sqlite3_step(q) == SQLITE_DONE)
        }
    }

    func append(_ edit: RatingChange) throws {
        guard ready else { throw fault("请先打开照片索引") }
        try execute("BEGIN IMMEDIATE")
        var stale = false, inserted = false
        do {
            if try !isReplay(edit) {
                if edit.undoOf != nil {
                    let heads = try changes(edit.key, active: true)
                    stale = Set(heads.map(\.id)) != edit.base
                }
                if !stale { try insert(edit); inserted = true }
            }
            let active = try changes(edit.key, active: true)
            try execute("COMMIT")
            version[edit.key] = nil
            current[edit.key] = nil
            active.forEach(publish)
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        if stale { throw fault("评分已有新版本，请先核对再修改") }
        if inserted { localRatingsCommitted?([edit]) }
    }
}

extension Ratings {
    func identity(_ s: Shot) -> String {
        identities.corrections.identity(s)
    }

    func conflict(_ s: Shot) -> [String: Int]? {
        rating(s).conflict
    }

    func unrated(_ s: Shot) -> Bool {
        s.evidence != nil && conflict(s) == nil && value(s) == 0
    }

    func index(_ shots: [Shot], receipts: @autoclosure () -> [String: BinMember]) throws {
        try identities.index(shots, receipts: receipts, stars: stars) {
            if !stars.isEmpty || !locations.isEmpty {
                try Self.writeBackup(db, to: directory.appendingPathComponent("Legacy-" + UUID().uuidString))
            }
        }
        if !legacyLoaded { refreshLegacyReport() }
    }

    func refreshLegacyReport() {
        var report = LegacyReport(snapshot: Data(), matches: identities.legacyMatches)
        for (id, value) in stars where (1...5).contains(value) { report.record(id, stars: value) }
        legacy = report
        legacyLoaded = true
    }
}

struct UnifiedLibrary {
    let inventoryID = UUID()
    struct Index {
        var photos = [Shot]()
        var first = [String: Int]()
        var related = [String: [Shot]]()
        var eligible = Set<String>()
        var rated = 0
        #if LUMA2
        var progress = [String: DateProgress]()
        #endif

        func copies(_ id: String) -> [Shot] {
            related[id] ?? first[id].map { [photos[$0]] } ?? []
        }
    }

    #if LUMA2
    var folderPhotos = [Shot]()
    var peopleCorrections = 0
    var browseOnly = Set<String>()
    #endif
    var local = Index(), source = Index()
    var ratingRevision: UInt64 = 0
    var exclusions = Set<String>()
    var overlap = Set<String>()
    // Do not copy and regroup the whole Mac library just to show a folder.
    lazy var photos = local.photos + source.photos
    #if LUMA2
    lazy var days = Dictionary(grouping: photos, by: \.cullingDay)
    #else
    lazy var days = Dictionary(grouping: photos, by: \.date)
    #endif
    lazy var dates = days.keys.sorted(by: >)
    var sharedConflicts = Set<String>()
    var count = 0, eligible = 0, rated = 0

    func copies(_ id: String) -> [Shot] {
        local.copies(id) + source.copies(id)
    }

    func shares(_ id: String) -> Bool {
        copies(id).contains { $0.sharedDigests != nil && $0.evidence?.digest == id }
    }
}

extension Browser {
    func matchLegacyRating(_ id: String, to shot: Shot) throws {
        let digest = db.identity(shot)
        guard let stars = db.legacy.unmatched[id], shot.evidence != nil,
              current.map(db.identity) == digest else { throw fault("请选择可确认身份的照片并重新核对旧评分") }
        if let saved = db.identities.current[digest]?.stars ?? db.identities.ratings[digest], saved != stars {
            throw fault("当前照片已有手动评分。如确认是同一照片，请先核对并调整当前评分。")
        }
        try db.identities.confirm(id, digest: digest)
        db.refreshLegacyReport()
        recount()
        rebuild(shot.id, at: index)
    }

    func showUnifiedLibrary() {
        #if LUMA2
        folderPath = ""
        stopSourceNavigation()
        #endif
        stopSlide()
        cancelWarm()
        history.removeAll()
        onMac = false
        unified = true
        pipe.source = root
        prefs.set(true, forKey: "unified")
        day = nil
        filter = .all
        query = ""
        sideY = 0
        folded.removeAll()
        rebuild(prefs.string(forKey: lastKey))
    }

    func copies(of shot: Shot) -> [Shot] {
        let copies = combined.copies(db.identity(shot))
        return copies.count > 1 ? copies : [shot]
    }

    func duplicateCount(for shot: Shot) -> Int {
        // The first copy on each volume is never redundant.
        let positions = copies(of: shot)
        let volumes = Set(positions.map { (db.present.contains($0.id) ? "Mac" : "来源") + String($0.evidence?.stamp?.device ?? 0) })
        return positions.count - volumes.count
    }

    func combine(reusingLocal: Bool = false) {
        var result = UnifiedLibrary(ratingRevision: db.identities.ratingRevision, exclusions: effectiveExclusions)
        let ratings = RatingSnapshot(db)
        #if LUMA2
        result.peopleCorrections = db.identities.corrections.events.count
        result.browseOnly = mac.previousOnly
        let folderDay = loadedSource?.folder.cullingDay
        let datePath = loadedSource?.datePath
        let previous = ratings.corrections.previousCopies
        func initialProgress(_ date: String, local: UnifiedLibrary.Index?) -> DateProgress {
            guard let datePath else { return local?.progress[date] ?? DateProgress() }
            return local?.localProgress(at: datePath, root: root, previous: previous) ?? DateProgress()
        }
        #endif
        func index(_ photos: [Shot], after local: UnifiedLibrary.Index? = nil) -> UnifiedLibrary.Index {
            var part = UnifiedLibrary.Index(photos: photos)
            for (position, shot) in photos.enumerated() {
                let id = ratings.corrections.identity(shot)
                let rating = ratings.rating(shot)
                #if LUMA2
                let date = local == nil ? shot.cullingDay : folderDay ?? shot.cullingDay
                part.progress[date, default: initialProgress(date, local: local)].include(id, stars: rating.stars)
                #endif
                if shot.sharedDigests != nil, shot.evidence?.digest == id, rating.conflict != nil {
                    result.sharedConflicts.insert(id)
                }
                if let first = part.first[id] {
                    part.related[id, default: [photos[first]]].append(shot)
                } else {
                    part.first[id] = position
                    if local?.first[id] == nil { result.count += 1 }
                }
                if exclusion(shot.folder) == nil, shot.unidentified != true, rating.conflict == nil,
                   local?.eligible.contains(id) != true, part.eligible.insert(id).inserted, rating.stars > 0 {
                    part.rated += 1
                }
            }
            return part
        }
        if reusingLocal {
            result.local = combined.local
            result.count = result.local.first.count
        } else { result.local = index(mac.photos) }
        // Prefer local originals while keeping independent date and path filters.
        let remote = library.filter {
            if !db.present.contains($0.id) { return true }
            result.overlap.insert($0.id)
            return false
        }
        result.source = index(remote, after: result.local)
        result.eligible = result.local.eligible.count + result.source.eligible.count
        result.rated = result.local.rated + result.source.rated
        #if LUMA2
        if let loadedSource {
            // While the directory is loading we already know the Mac copies
            // linked to this exact session. Never infer other copies from a name.
            let date = loadedSource.folder.cullingDay
            let path = loadedSource.folder.relative
            let includeDay = loadedSource.page == nil && (loadedSource.firstScreen || loadedSource.folder.isDayLevel)
            var local = includeDay ? macDays[date] ?? [] : []
            let matches: ((Shot) -> Bool)? = loadedSource.firstScreen
                ? { previous.inSourceFolder($0, path) } : previous.folderFilter(on: date, in: path)
            if let matches { local = local.filter(matches) }
            for id in result.source.first.keys where !id.hasPrefix("local:") {
                observedSourceIdentities.insert(id)
            }
            var seen = Set<String>()
            for shot in library where !result.local.first.isEmpty {
                let id = ratings.corrections.identity(shot)
                guard seen.insert(id).inserted else { continue }
                for copy in result.local.copies(id) where !includeDay || copy.date != date || matches?(copy) == false {
                    local.append(copy)
                }
            }
            result.folderPhotos = remote + local
        }
        #endif
        combined = result
    }
}

extension Browser {
    func recycledLocations(of shot: Shot) -> [String] {
        guard let digest = shot.evidence?.digest else { return [] }
        return transfers.trash.flatMap(\.members).compactMap { member in
            let type = member.original.pathExtension.lowercased()
            guard (rawTypes.contains(type) || otherTypes.contains(type)),
                  member.digest.base64EncodedString() == digest else { return nil }
            return member.original.path
        }
    }
}

extension TransferJob {
    func photoProof(for shot: Shot) -> Proof? {
        shot.isVideo ? nil : transferProof(for: shot)
    }

    func transferProof(for shot: Shot) -> Proof? {
        guard let name = shot.transferName, let group = try? verifiedMembers(shot),
              let proof = group.first(where: { $0.source.path == shot.path(name) }) else { return nil }
        return proof
    }
}

// Only completed photo proofs can bind an old path when a new file has since
// replaced it or the volume is offline. A legacy path link alone is insufficient.
func photoReceipts(_ jobs: [TransferJob]) -> [String: BinMember] {
    var receipts = [String: BinMember]()
    var ambiguous = Set<String>()
    func record(_ id: String, _ member: BinMember) {
        // An old path rating carries no date to decide between distinct photos.
        if let prior = receipts[id], prior.digest != member.digest { ambiguous.insert(id) }
        receipts[id] = member
    }
    for job in jobs.reversed() {
        for item in job.items {
            guard let proof = job.photoProof(for: item.photo) else { continue }
            if job.route != .card { record(item.photo.id, proof.localSource) }
            let dst = proof.destinationID
            record(dst, proof.savedCopy)
        }
    }
    for id in ambiguous { receipts[id] = nil }
    return receipts
}

// The paired journal normally travels as one consistent stream. Independent
// holds need their own cursors so a skipped edit is not acknowledged.
enum RatingStream: String {
    case all, stars, marks

    var progress: String { self == .stars ? "rating_stars_progress" : "rating_progress" }
    var row: Int { self == .marks ? 2 : 1 }

    func accepts(star: Bool) -> Bool { self == .all || (self == .stars) == star }
}

extension PhotoIdentities {
    func catalogBindings(_ catalog: URL) throws -> [Int64: CatalogBinding] {
        guard ready else { return [:] }
        return try CatalogBinding.read(catalog, db: db)
    }

    func accept(_ catalog: URL, _ decisions: [(binding: CatalogBinding, edit: RatingChange?)]) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try statement("INSERT INTO catalog_binding(catalog,image,payload) VALUES (?,?,?)") { q in
                let encoder = JSONEncoder()
                for (binding, edit) in decisions {
                    let heads = try changes(binding.photo, active: true)
                    guard Set(heads.map(\.id)) == (edit?.base ?? binding.version) else {
                        throw fault("评分已有新版本，请重新核对")
                    }
                    if let edit { try insert(edit) }
                    sqlite3_reset(q)
                    sqlite3_bind_text(q, 1, catalog.path, -1, transient)
                    sqlite3_bind_int64(q, 2, binding.image)
                    _ = try encoder.encode(binding).withUnsafeBytes {
                        sqlite3_bind_blob(q, 3, $0.baseAddress, Int32($0.count), transient)
                    }
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        for (_, edit) in decisions {
            guard let edit else { continue }
            version[edit.photo] = [edit.id]
            current[edit.photo] = edit.after
        }
        localRatingsCommitted?(decisions.compactMap(\.edit))
    }
}

extension PhotoIdentities {
    func advance(_ catalog: URL, from old: CatalogBinding?, to next: CatalogBinding, heads: Set<UUID>,
                 edit: RatingChange?, conflict: Bool) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            guard Set(try changes(next.photo, active: true).map(\.id)) == heads else {
                throw fault("评分已有新版本，请重新同步")
            }
            if let edit {
                if conflict && heads.isEmpty, let old {
                    // Legacy ratings can predate the journal. Preserve the local choice as well.
                    let local = RatingState(choices: ["Luma": old.luma])
                    try insert(RatingChange(id: UUID(), photo: next.photo, base: [], source: "Luma",
                                            before: local, after: local, undoOf: nil))
                }
                try insert(edit)
            }
            if let old {
                try statement("SELECT payload FROM catalog_binding WHERE catalog=? AND image=?") { q in
                    sqlite3_bind_text(q, 1, catalog.path, -1, transient)
                    sqlite3_bind_int64(q, 2, next.image)
                    guard sqlite3_step(q) == SQLITE_ROW else { throw fault("目标主照片已变化，请重新核对") }
                    let data = Data(bytes: sqlite3_column_blob(q, 0), count: Int(sqlite3_column_bytes(q, 0)))
                    guard try JSONDecoder().decode(CatalogBinding.self, from: data) == old else {
                        throw fault("主照片评分已变化，请重新同步")
                    }
                }
            }
            let sql = old == nil ? "INSERT INTO catalog_binding(payload,catalog,image) VALUES(?,?,?)"
                                 : "UPDATE catalog_binding SET payload=? WHERE catalog=? AND image=?"
            try statement(sql) { q in
                _ = try JSONEncoder().encode(next).withUnsafeBytes {
                    sqlite3_bind_blob(q, 1, $0.baseAddress, Int32($0.count), transient)
                }
                sqlite3_bind_text(q, 2, catalog.path, -1, transient)
                sqlite3_bind_int64(q, 3, next.image)
                try check(sqlite3_step(q) == SQLITE_DONE)
            }
            let active = try changes(next.photo, active: true)
            try execute("COMMIT")
            version[next.photo] = nil
            current[next.photo] = nil
            active.forEach(publish)
            if let edit { localRatingsCommitted?([edit]) }
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}

extension PhotoIdentities {
    // The immutable local journal doubles as the outbox. A page and its
    // checkpoint commit together, and a reset never discards a local edit.
    func prepareSharing(_ photos: Set<String>, legacy: [String: [String: Int]],
                        previous: [String: Int] = [:]) throws {
        try execute("BEGIN IMMEDIATE")
        var seeds = [RatingChange]()
        do {
            try execute("""
                CREATE TABLE IF NOT EXISTS rating_clock(service TEXT PRIMARY KEY, library TEXT, correction INTEGER);
                CREATE TABLE IF NOT EXISTS rating_retired(target TEXT PRIMARY KEY, decision TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS rating_progress(id INTEGER PRIMARY KEY, cursor TEXT, projection INTEGER DEFAULT 2);
                CREATE TABLE IF NOT EXISTS rating_receipt(
                    id TEXT PRIMARY KEY, initial INTEGER NOT NULL, actor TEXT, accepted INTEGER, local INTEGER NOT NULL
                );
                INSERT OR IGNORE INTO rating_receipt SELECT id,1,NULL,NULL,1 FROM rating_change
                    WHERE NOT EXISTS(SELECT 1 FROM rating_progress);
                INSERT OR IGNORE INTO rating_progress(id,cursor) VALUES(1,NULL);
                CREATE TABLE IF NOT EXISTS rating_stars_progress(id INTEGER PRIMARY KEY, cursor TEXT);
                INSERT OR IGNORE INTO rating_stars_progress(id,cursor) VALUES(1,NULL);
                CREATE TABLE IF NOT EXISTS rating_service(id INTEGER PRIMARY KEY, service TEXT NOT NULL);
                """)
            if sqlite3_table_column_metadata(db, nil, "rating_outbox", nil, nil, nil, nil, nil, nil) != SQLITE_OK {
                // Sparse index of local rows awaiting a receipt. Use the append-only
                // journal's order, even when a service reset reopens old receipts.
                // Older writers also update it inside their normal transactions.
                try execute("""
                    CREATE TABLE rating_outbox(seq INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL);
                    INSERT INTO rating_outbox SELECT c.rowid,c.id FROM rating_change c
                        LEFT JOIN rating_receipt r ON r.id=c.id
                        WHERE r.accepted IS NULL AND coalesce(r.local,1)=1;
                    CREATE TRIGGER rating_queued AFTER INSERT ON rating_change BEGIN
                        INSERT INTO rating_outbox VALUES(NEW.rowid,NEW.id);
                    END;
                    CREATE TRIGGER rating_delivered AFTER INSERT ON rating_receipt
                        WHEN NEW.accepted IS NOT NULL OR NEW.local=0 BEGIN
                        DELETE FROM rating_outbox WHERE id=NEW.id;
                    END;
                    CREATE TRIGGER rating_reconciled AFTER UPDATE ON rating_receipt BEGIN
                        DELETE FROM rating_outbox WHERE id=NEW.id;
                        INSERT INTO rating_outbox SELECT rowid,id FROM rating_change
                            WHERE id=NEW.id AND NEW.accepted IS NULL AND NEW.local=1;
                    END;
                    """)
            }
            if sqlite3_table_column_metadata(db, nil, "rating_progress", "projection", nil, nil, nil, nil, nil) != SQLITE_OK {
                // Earlier clients skipped non-rating events. Replay the joint journal once.
                try execute("ALTER TABLE rating_progress ADD COLUMN projection INTEGER DEFAULT 1")
            }
            try execute("UPDATE rating_progress SET projection=2, cursor=NULL WHERE projection < 2")
            let historical = previous.filter { (1...5).contains($0.value) && legacy[$0.key] == nil && ratings[$0.key] == nil }
            for key in Set(legacy.keys).union(ratings.keys).union(historical.keys) where photos.contains(key) && version[key] == nil {
                let values = ratings[key].map { [$0] } ?? historical[key].map { [$0] } ?? (legacy[key] ?? [:]).map(\.value)
                for (i, stars) in Set(values).sorted().enumerated() {
                    let source = historical[key] == nil ? "旧评分 · \(i + 1)" : "旧版回执"
                    let edit = RatingChange(id: UUID(), photo: key, base: [], source: source,
                        before: RatingState(choices: [:]), after: RatingState(choices: [source: stars]), undoOf: nil)
                    try insert(edit)
                    try execute("INSERT INTO rating_receipt VALUES('\(edit.id.uuidString)',1,NULL,NULL,1)")
                    seeds.append(edit)
                }
            }
            try execute("COMMIT")
            seeds.forEach(publish)
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func calibrate(_ library: UUID, offset: Int64) throws {
        guard ratingLibrary == nil || ratingLibrary == library else { throw DeviceFailure.identity }
        try statement("INSERT OR REPLACE INTO rating_clock SELECT service,?,? FROM rating_service") { q in
            sqlite3_bind_text(q, 1, library.uuidString, -1, transient)
            sqlite3_bind_int64(q, 2, offset)
            try check(sqlite3_step(q) == SQLITE_DONE)
        }
        ratingLibrary = library
        clockOffset = offset
    }

    func ratingService() throws -> String? {
        var service: String?
        try rows("SELECT service FROM rating_service WHERE id=1") {
            service = String(cString: sqlite3_column_text($0, 0))
        }
        return service
    }

    // A service is identified by its pinned certificate, not its address or
    // device token. Retain the local journal when switching, never its cursor.
    func selectRatingService(_ service: String) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("""
                CREATE TABLE IF NOT EXISTS rating_service(id INTEGER PRIMARY KEY, service TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS rating_owner(id TEXT PRIMARY KEY, service TEXT NOT NULL);
                """)
            let prior = try ratingService()
            if prior != service {
                if prior != nil {
                    // Bind even never-sent offline changes to the prior service.
                    try execute("""
                        INSERT OR IGNORE INTO rating_receipt SELECT id,0,NULL,NULL,1 FROM rating_change;
                        INSERT OR IGNORE INTO rating_owner
                            SELECT r.id,s.service FROM rating_receipt r CROSS JOIN rating_service s WHERE r.local=1;
                        UPDATE rating_receipt SET accepted=CASE WHEN accepted=0 THEN -2 ELSE -1 END
                            WHERE accepted>=0 OR accepted IS NULL;
                        """)
                }
                try statement("INSERT OR REPLACE INTO rating_service VALUES(1,?)") { q in
                    sqlite3_bind_text(q, 1, service, -1, transient)
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
                try execute("""
                    UPDATE rating_progress SET cursor=NULL;
                    UPDATE rating_stars_progress SET cursor=NULL;
                    UPDATE rating_receipt SET accepted=NULL WHERE accepted=-1 AND local=1 AND id IN (
                        SELECT id FROM rating_owner WHERE service=(SELECT service FROM rating_service));
                    """)
            }
            try execute("COMMIT")
            if prior != service {
                ratingLibrary = nil
                clockOffset = nil
            }
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func ratingCursor(stream: RatingStream = .all) throws -> UUID? {
        var cursor: UUID?
        try rows("SELECT cursor FROM \(stream.progress) WHERE id=\(stream.row) AND cursor IS NOT NULL") {
            cursor = UUID(uuidString: String(cString: sqlite3_column_text($0, 0)))
        }
        return cursor
    }

    func pendingRatings(_ photos: Set<String>) throws -> [(RatingChange, Bool)] {
        let url = URL(fileURLWithPath: String(cString: sqlite3_db_filename(db, "main")))
        return try SyncJournal(url).pendingRatings(where: photos.contains, flag: StopFlag())
    }

    func receiveRatings(_ page: RatingPage, after cursor: UUID?, stream: RatingStream = .all) throws {
        try execute("BEGIN IMMEDIATE")
        var latest = [String: [RatingChange]]()
        do {
            guard try ratingCursor(stream: stream) == cursor else { throw fault("评分进度已变化，请重新同步") }
            if page.reset {
                // Missing history must block descendants until the snapshot
                // confirms their exact parents. Keep rejected undos distinct
                // (-2) from accepted history (-1): they must never be replayed
                // or projected as active edits, even on a service switch.
                let scope = stream == .all ? "" :
                    " AND id IN (SELECT id FROM rating_change WHERE instr(digest,char(31))" +
                    (stream == .stars ? "=0)" : ">0)")
                try execute("""
                    UPDATE rating_receipt SET accepted=CASE
                        WHEN accepted=0 THEN -2
                        WHEN local=1 THEN NULL
                        ELSE -1 END WHERE accepted>=0\(scope)
                    """)
            }
            for event in page.events {
                var edit = event.edit
                guard !edit.localOnly, edit.localFiles == nil, edit.observed == nil else { throw fault("共享评分身份无效") }
                if event.metadata.field == "rating" { edit.field = nil }
                else if !PhotoCollection.valid(event.metadata.field) { continue }
                var prior: RatingChange?
                try statement("SELECT payload FROM rating_change WHERE id=?") { q in
                    sqlite3_bind_text(q, 1, edit.id.uuidString, -1, transient)
                    let step = sqlite3_step(q)
                    if step == SQLITE_ROW { prior = try decode(q) } else { try check(step == SQLITE_DONE) }
                }
                if let prior {
                    // A legacy sender could have published the original
                    // catalog path. A replay must match the same shared edit.
                    guard prior.shared == edit.shared else { throw fault("共享评分标识重复，已保留本机修改") }
                } else {
                    try insert(edit)
                }
                try statement("""
                    INSERT INTO rating_receipt VALUES(?,?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET actor=excluded.actor,accepted=excluded.accepted,initial=excluded.initial
                    """) { q in
                    sqlite3_bind_text(q, 1, edit.id.uuidString, -1, transient)
                    sqlite3_bind_int(q, 2, event.metadata.initial ? 1 : 0)
                    sqlite3_bind_text(q, 3, event.actor, -1, transient)
                    sqlite3_bind_int(q, 4, event.accepted ? 1 : 0)
                    sqlite3_bind_int(q, 5, prior == nil ? 0 : 1)
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
                for id in event.retired {
                    try statement("UPDATE rating_change SET active=0 WHERE digest=? AND id=?") { q in
                        sqlite3_bind_text(q, 1, edit.key, -1, transient)
                        sqlite3_bind_text(q, 2, id.uuidString, -1, transient)
                        try check(sqlite3_step(q) == SQLITE_DONE && sqlite3_changes(db) == 1)
                    }
                    try execute("INSERT OR REPLACE INTO rating_retired VALUES('\(id.uuidString)','\(edit.id.uuidString)')")
                }
                if !event.accepted { try restoreHeads(edit.key) }
                latest[edit.key] = try changes(edit.key, active: true)
            }
            try statement("""
                INSERT INTO \(stream.progress)(id,cursor) VALUES(\(stream.row),?)
                ON CONFLICT(id) DO UPDATE SET cursor=excluded.cursor
                """) { q in
                sqlite3_bind_text(q, 1, page.cursor?.uuidString, -1, transient)
                try check(sqlite3_step(q) == SQLITE_DONE)
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        for (key, active) in latest {
            version[key] = nil
            current[key] = nil
            active.forEach(publish)
        }
    }

    // A locally successful undo can be stale when it reaches the shared
    // journal. Retain the attempt but project only accepted and pending edits.
    private func restoreHeads(_ photo: String) throws {
        var heads = Set<UUID>()
        try statement("""
            SELECT payload FROM rating_change c LEFT JOIN rating_receipt r ON c.id=r.id
            WHERE digest=? AND r.accepted IS NOT 0 AND r.accepted IS NOT -2 ORDER BY c.rowid
            """) { q in
            sqlite3_bind_text(q, 1, photo, -1, transient)
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { break }
                try check(step == SQLITE_ROW)
                let edit = try decode(q)
                heads.subtract(edit.base)
                heads.insert(edit.id)
            }
        }
        // A rejected undo must not bring back a sibling already superseded
        // by a confirmed clock decision, even if it was created locally first.
        try statement("""
            SELECT t.target FROM rating_change c JOIN rating_retired t ON t.target=c.id
            JOIN rating_receipt r ON r.id=t.decision WHERE c.digest=? AND r.accepted=1
            """) { q in
            sqlite3_bind_text(q, 1, photo, -1, transient)
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { break }
                try check(step == SQLITE_ROW)
                if let id = UUID(uuidString: String(cString: sqlite3_column_text(q, 0))) { heads.remove(id) }
            }
        }
        try statement("UPDATE rating_change SET active=0 WHERE digest=?") { q in
            sqlite3_bind_text(q, 1, photo, -1, transient)
            try check(sqlite3_step(q) == SQLITE_DONE)
        }
        for id in heads { try execute("UPDATE rating_change SET active=1 WHERE id='\(id.uuidString)'") }
    }
}

extension PhotoIdentities {
    func ratingOrigins(_ photo: String) throws -> [(edit: RatingChange, local: Bool, initial: Bool)] {
        var result = [(RatingChange, Bool, Bool)]()
        try statement("""
            SELECT c.payload,coalesce(r.local,1),r.initial FROM rating_change c
            LEFT JOIN rating_receipt r ON r.id=c.id WHERE c.digest=? AND active=1 ORDER BY c.id
            """) { q in
            sqlite3_bind_text(q, 1, photo, -1, transient)
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { break }
                try check(step == SQLITE_ROW)
                result.append((try decode(q), sqlite3_column_int(q, 1) != 0, sqlite3_column_int(q, 2) != 0))
            }
        }
        return result
    }

    func resolveRatings(_ edits: [RatingChange]) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            for edit in edits {
                guard Set(try changes(edit.photo, active: true).map(\.id)) == edit.base else {
                    throw fault("评分已有新版本，请重新核对冲突")
                }
                try insert(edit)
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        for edit in edits {
            version[edit.photo] = [edit.id]
            current[edit.photo] = edit.after
        }
        localRatingsCommitted?(edits)
    }
}

extension PhotoIdentities {
    func ratingCounts(_ photos: Set<String>) throws -> (pending: Int, stale: Int, conflicts: [String], missing: [String]) {
        var pending = 0, conflicts = [String](), missing = [String]()
        try rows("""
            SELECT digest, r.accepted FROM rating_change c LEFT JOIN rating_receipt r ON c.id=r.id
            WHERE r.accepted IS NULL OR r.accepted<0 OR (r.accepted=0 AND r.local=1)
            """) { q in
            let key = String(cString: sqlite3_column_text(q, 0))
            guard photos.contains(RatingChange.photoID(key)) else { return }
            if sqlite3_column_type(q, 1) == SQLITE_NULL { pending += 1 }
            else if sqlite3_column_int(q, 1) < 0 { missing.append(key) }
            else { conflicts.append(key) }
        }
        return (pending, conflicts.count, conflicts, missing)
    }
}

extension PhotoIdentities {
    @discardableResult
    func appendBatch(_ edits: [RatingChange]) throws -> Set<UUID> {
        var skipped = Set<UUID>()
        var inserted = [RatingChange]()
        guard ready else { throw fault("请先打开照片索引") }
        try execute("BEGIN IMMEDIATE")
        var latest = [String: [RatingChange]]()
        do {
            for edit in edits {
                if try !isReplay(edit) {
                    let active = try changes(edit.key, active: true)
                    guard Set(active.map(\.id)) == edit.base else {
                        if edit.undoOf != nil {
                            latest[edit.key] = active
                            skipped.insert(edit.id)
                            continue
                        }
                        throw fault("版本已变化，请重新预览")
                    }
                    try insert(edit)
                    inserted.append(edit)
                }
                latest[edit.key] = try changes(edit.key, active: true)
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        for (key, active) in latest {
            version[key] = nil
            current[key] = nil
            active.forEach(publish)
        }
        if !inserted.isEmpty { localRatingsCommitted?(inserted) }
        return skipped
    }
}
