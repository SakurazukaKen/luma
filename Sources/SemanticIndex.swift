import Accelerate
import CoreGraphics
import Foundation
import SQLite3

struct SemanticHits {
    var photos: [Shot]
    let coverage: Int
}

extension SemanticProfile {
    func validUnitVector(_ data: Data) -> Bool {
        data.count == byteCount && data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let norm = raw.bindMemory(to: Float.self).reduce(Float(0)) { $0 + $1 * $1 }
            return (0.999...1.001).contains(norm)
        }
    }

    // A new recipe must declare a fresh storage namespace before it can build.
    fileprivate var mirrorSuffix: String {
        switch self {
        case .gemma560: return "eg2_560"
        }
    }
    fileprivate var tables: (images: String, frames: String, byPixel: String) {
        ("image_\(mirrorSuffix)", "frame_\(mirrorSuffix)", "by_pixel_\(mirrorSuffix)")
    }
}

// One connection per queue. A model or preprocessing change requires a new namespace.
final class SemanticIndex {
    private let directory: URL
    private let cacheQueries: Bool
    private var rows: Rows?
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    // Stable filename shared with face, pose and local indexes of all revisions.
    // Network requests use SemanticProfile.sharedID, never this namespace.
    static let namespace = "Siglip2-75de2d55-sRGB2560-v1"
    let profile: SemanticProfile
    private var mirror: String { "mirror_" + profile.mirrorSuffix }
    private var mirrorCheckpoint: String { "mirror_checkpoint_" + profile.mirrorSuffix }
    private var images: String { profile.tables.images }
    private var frames: String { profile.tables.frames }

    private func lookup(_ column: String) -> String {
        let local = "SELECT \(column) FROM \(frames) JOIN \(images) USING(pixel) WHERE source=?1 AND ?2 IS NOT NULL"
        let mirrored = "SELECT \(column) FROM \(mirror) WHERE source=?1 AND path=?2 UNION ALL "
        return (profile.supportsMirror ? mirrored : "") + local + " LIMIT 1"
    }

    static func exists(in directory: URL) -> Bool {
        fm.fileExists(atPath: directory.appendingPathComponent(namespace + ".sqlite").path)
    }

    // A one-shot comparison can run without a local index. If one exists,
    // honor the same policy and invalidations without initializing tables.
    private init(reading directory: URL) throws {
        self.directory = directory
        profile = .shared
        cacheQueries = false
        let url = directory.appendingPathComponent(Self.namespace + ".sqlite")
        try check(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        sqlite3_busy_timeout(db, 3000)
    }

    static func temporaryPoseEpoch(on shot: Shot, in directory: URL, access: AnalysisAccess) throws -> Int64 {
        guard access.allows(shot) else { throw fault("当前副本已排除 AI 分析或已删除") }
        guard !RecycledCopies(directory: directory).visible([shot]).isEmpty else { throw PhotoInputIssue.deleted }
        return try browsingEpoch(in: directory, access: access)
    }

    static func browsingEpoch(in directory: URL, access: AnalysisAccess) throws -> Int64 {
        let index = try exists(in: directory) ? SemanticIndex(reading: directory) : nil
        guard try index?.policyToken() == access.token else { throw fault("请先核对共享 AI 授权") }
        return try index?.analysisGeneration() ?? 0
    }

    // Manual requests have their own lifetime. Only the generation comparison
    // is optional. Always check current policy, visibility and recycling.
    static func allowsTemporaryPose(on shot: Shot, in directory: URL, access: AnalysisAccess,
                                    epoch: Int64, manual: Bool) throws -> Bool {
        let current = try temporaryPoseEpoch(on: shot, in: directory, access: access)
        return manual || current == epoch
    }

    init(directory: URL, profile: SemanticProfile = .shared, cacheQueries: Bool = false) throws {
        self.cacheQueries = cacheQueries
        self.profile = profile
        self.directory = directory
        let url = directory.appendingPathComponent(Self.namespace + ".sqlite")
        try check(sqlite3_open(url.path, &db) == SQLITE_OK)
        sqlite3_busy_timeout(db, 3000)
        try execute("""
            PRAGMA journal_mode=WAL;
            PRAGMA secure_delete=ON;
            CREATE TABLE IF NOT EXISTS applied(id INTEGER PRIMARY KEY, token TEXT NOT NULL, epoch INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS pose_epoch(id INTEGER PRIMARY KEY, generation INTEGER NOT NULL);
            INSERT OR IGNORE INTO pose_epoch VALUES (1,0);
            CREATE TABLE IF NOT EXISTS cos_seen(source TEXT NOT NULL, token TEXT PRIMARY KEY);
            CREATE INDEX IF NOT EXISTS cos_seen_source ON cos_seen(source);
            CREATE TABLE IF NOT EXISTS face_sample(source TEXT NOT NULL, member TEXT PRIMARY KEY);
            CREATE INDEX IF NOT EXISTS sample_source ON face_sample(source);
            CREATE TABLE IF NOT EXISTS photo_set_day(day TEXT PRIMARY KEY, signature TEXT NOT NULL, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS set_list_meta(id INTEGER PRIMARY KEY, generation INTEGER NOT NULL, version BLOB, totals BLOB);
            INSERT OR IGNORE INTO set_list_meta(id,generation) VALUES(1,0);
            CREATE TABLE IF NOT EXISTS set_list_day(day TEXT PRIMARY KEY, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS set_list_group(id TEXT PRIMARY KEY, day TEXT NOT NULL, payload BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS set_list_group_day ON set_list_group(day);
            CREATE TRIGGER IF NOT EXISTS set_day_added AFTER INSERT ON photo_set_day BEGIN
                UPDATE set_list_meta SET generation=generation+1, version=NULL;
            END;
            CREATE TRIGGER IF NOT EXISTS set_day_removed AFTER DELETE ON photo_set_day BEGIN
                UPDATE set_list_meta SET generation=generation+1, version=NULL;
                DELETE FROM set_list_day WHERE day=OLD.day;
                DELETE FROM set_list_group WHERE day=OLD.day;
            END;
            CREATE TABLE IF NOT EXISTS face_frame(source TEXT PRIMARY KEY, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS pose_frame(source TEXT PRIMARY KEY, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS origin(path TEXT PRIMARY KEY, source TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS restricted_origin(path TEXT PRIMARY KEY, source TEXT NOT NULL);
            """)
        try retireSemanticIndexes()
        try FaceIndexMigration.upgrade(db!)
        for profile in SemanticProfile.allCases {
            let names = profile.tables
            if profile.supportsMirror {
                try execute("""
                    CREATE TABLE IF NOT EXISTS mirror_\(profile.mirrorSuffix)(path TEXT PRIMARY KEY, source TEXT NOT NULL, vector BLOB NOT NULL);
                    CREATE INDEX IF NOT EXISTS mirror_source_\(profile.mirrorSuffix) ON mirror_\(profile.mirrorSuffix)(source);
                    CREATE TABLE IF NOT EXISTS mirror_checkpoint_\(profile.mirrorSuffix)(id INTEGER PRIMARY KEY, state BLOB NOT NULL);
                    """)
            }
            try execute("""
                CREATE TABLE IF NOT EXISTS \(names.images)(pixel TEXT PRIMARY KEY, vector BLOB NOT NULL);
                CREATE TABLE IF NOT EXISTS \(names.frames)(source TEXT PRIMARY KEY, pixel TEXT NOT NULL, version BLOB NOT NULL);
                CREATE INDEX IF NOT EXISTS \(names.byPixel) ON \(names.frames)(pixel);
                CREATE TRIGGER IF NOT EXISTS set_added_\(names.frames) AFTER INSERT ON \(names.frames)
                BEGIN UPDATE set_list_meta SET generation=generation+1, version=NULL; END;
                CREATE TRIGGER IF NOT EXISTS set_removed_\(names.frames) AFTER DELETE ON \(names.frames)
                BEGIN UPDATE set_list_meta SET generation=generation+1, version=NULL; END;
                """)
        }
    }

    // Only compiled Gemma versions can participate in a handover. A partially
    // built index must leave the last complete version (including offline
    // copies) searchable. Never promote a legacy SigLIP index.
    func replace(_ prior: SemanticProfile, activate: () throws -> Void) throws {
        guard profile != prior, profile.mirrorSuffix != prior.mirrorSuffix else {
            throw fault("不同语义版本必须使用独立索引")
        }
        let previousMirror = "mirror_" + prior.mirrorSuffix
        try transaction {
            let missing = try statement("""
                SELECT EXISTS(
                    SELECT source,pixel FROM \(prior.tables.frames)
                    EXCEPT SELECT source,pixel FROM \(frames) JOIN \(images) USING(pixel)
                    WHERE length(vector)=\(profile.byteCount)
                ) OR EXISTS(
                    SELECT path,source FROM \(previousMirror)
                    EXCEPT SELECT path,source FROM \(mirror) WHERE length(vector)=\(profile.byteCount)
                )
                """) { q in
                    try check(sqlite3_step(q) == SQLITE_ROW)
                    return sqlite3_column_int(q, 0) != 0
                }
            guard !missing, try mirrorState()?.complete != false else {
                throw fault("新版 Gemma 尚未覆盖已有画面，继续使用当前版本")
            }
            try activate()
            try execute("""
                DELETE FROM \(prior.tables.frames);
                DELETE FROM \(prior.tables.images);
                DELETE FROM \(previousMirror);
                DELETE FROM mirror_checkpoint_\(prior.mirrorSuffix);
                """)
        }
    }

    // Face, pose, annotations and current Gemma data live in the same file.
    // Check every open, including an older backup restored after this upgrade.
    private func retireSemanticIndexes() throws {
        let retired = ["frame", "image", "mirror", "mirror_checkpoint", "frame_256", "image_256",
                       "frame_l16_256", "image_l16_256", "mirror_l16_256", "mirror_checkpoint_l16_256"]
        let names = retired.map { "'\($0)'" }.joined(separator: ",")
        let needed = try statement("SELECT 1 FROM sqlite_master WHERE type='table' AND name IN (\(names))") { q in
            let step = sqlite3_step(q)
            try check(step == SQLITE_ROW || step == SQLITE_DONE)
            return step == SQLITE_ROW
        }
        guard needed else { return }
        try transaction {
            for table in retired { try execute("DROP TABLE IF EXISTS \(table)") }
        }
        // Reclaim pages without replacing or unlinking the shared database.
        try execute("VACUUM")
    }

    deinit { sqlite3_close(db) }

    private func check(_ ok: Bool) throws {
        if !ok { throw fault("本地语义索引 · " + String(cString: sqlite3_errmsg(db))) }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var q: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK)
        defer { sqlite3_finalize(q) }
        return try body(q!)
    }

    private func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func row(_ q: OpaquePointer, _ key: String) throws -> Bool {
        sqlite3_reset(q)
        try check(sqlite3_bind_text(q, 1, key, -1, transient) == SQLITE_OK)
        let code = sqlite3_step(q)
        try check(code == SQLITE_ROW || code == SQLITE_DONE)
        return code == SQLITE_ROW
    }

    func policyToken() throws -> String? {
        try statement("SELECT token FROM applied WHERE id=1") { q in
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { return nil }
            try check(step == SQLITE_ROW)
            return String(cString: sqlite3_column_text(q, 0))
        }
    }

    func policyEpoch() throws -> Int {
        try statement("SELECT epoch FROM applied WHERE id=1") { q in
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { return 0 }
            try check(step == SQLITE_ROW)
            return Int(sqlite3_column_int64(q, 0))
        }
    }

    func commitPolicy(_ token: String, epoch: Int) throws {
        if try policyToken() != token { try clearPreparedSets() }
        try statement("INSERT OR REPLACE INTO applied VALUES (1,?,?)") { q in
            sqlite3_bind_text(q, 1, token, -1, transient)
            sqlite3_bind_int64(q, 2, Int64(epoch))
            try check(sqlite3_step(q) == SQLITE_DONE)
        }
    }

    func contains(_ source: String) throws -> Bool {
        try statement("SELECT 1 FROM \(frames) WHERE source=?") { try row($0, source) }
    }

    func hasVector(for shot: Shot) throws -> Bool {
        guard let source = shot.frameVersion else { return false }
        return try statement(lookup("1")) { q in
            sqlite3_bind_text(q, 2, shot.id, -1, transient)
            return try row(q, source)
        }
    }

    // A missing scan row does not revoke a copy. Keep its last verified
    // frame until a positive replacement or recycle record supersedes it.
    func origins(_ photos: [Shot]) throws -> (known: [String: String], replaced: [String: Set<String>], restricted: Set<String>) {
        var replaced = [String: Set<String>]()
        var known = [String: String]()
        var restricted = Set<String>()
        try statement("SELECT o.path,o.source,r.path FROM origin o LEFT JOIN restricted_origin r USING(path,source)") { q in
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { break }
                try check(step == SQLITE_ROW)
                let path = String(cString: sqlite3_column_text(q, 0))
                known[path] = String(cString: sqlite3_column_text(q, 1))
                if sqlite3_column_type(q, 2) != SQLITE_NULL { restricted.insert(path) }
            }
        }
        try transaction {
            try statement("INSERT OR REPLACE INTO origin VALUES (?,?)") { q in
                for shot in photos {
                    // A receipt can carry an inherited exclusion before
                    // browsing has verified the current file again.
                    guard let source = shot.frameVersion ??
                        (shot.inheritedAIExclusion == true ? known[shot.id] : nil) else { continue }
                    let changed = known[shot.id] != source
                    if shot.inheritedAIExclusion == true {
                        if restricted.insert(shot.id).inserted || changed {
                            try rememberRestriction(shot.id, source)
                        }
                    } else if (changed || shot.inheritedAIExclusion == false), restricted.remove(shot.id) != nil {
                        try statement("DELETE FROM restricted_origin WHERE path=?") { _ = try row($0, shot.id) }
                    }
                    guard changed else { continue }
                    sqlite3_reset(q)
                    sqlite3_bind_text(q, 1, shot.id, -1, transient)
                    sqlite3_bind_text(q, 2, source, -1, transient)
                    try check(sqlite3_step(q) == SQLITE_DONE)
                    if let old = known.updateValue(source, forKey: shot.id) { replaced[shot.id, default: []].insert(old) }
                }
            }
        }
        return (known, replaced, restricted)
    }

    private func rememberRestriction(_ path: String, _ source: String) throws {
        try statement("INSERT OR REPLACE INTO restricted_origin VALUES (?,?)") { q in
            sqlite3_bind_text(q, 1, path, -1, transient)
            sqlite3_bind_text(q, 2, source, -1, transient)
            try check(sqlite3_step(q) == SQLITE_DONE)
        }
    }

    #if LUMA2
    func renameOrigin(from old: String, to new: String, frame: String) throws {
        try transaction {
            for table in ["origin", "restricted_origin"] {
                try statement("UPDATE OR REPLACE " + table + " SET path=? WHERE path=? AND source=?") { q in
                    sqlite3_bind_text(q, 1, new, -1, transient)
                    sqlite3_bind_text(q, 2, old, -1, transient)
                    sqlite3_bind_text(q, 3, frame, -1, transient)
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
            }
        }
    }
    #endif

    func rememberPreview(_ shot: Shot) throws {
        if shot.inheritedAIExclusion == true, let source = shot.frameVersion {
            try rememberRestriction(shot.id, source)
        }
        // Preserve an earlier vector origin so replacement cleanup can compare
        // the two versions on the next scan.
        try statement("INSERT OR IGNORE INTO origin VALUES (?,?)") { q in
            sqlite3_bind_text(q, 1, shot.id, -1, transient)
            sqlite3_bind_text(q, 2, shot.frameVersion ?? "", -1, transient)
            try check(sqlite3_step(q) == SQLITE_DONE)
        }
    }

    // Only store deduplication tokens. They cannot supply old candidates
    // after a reference is revoked, excluded, unavailable or corrected.
    func markCosHistory(_ result: inout CosHistory, verify: () throws -> Void) throws {
        try transaction {
            try statement("INSERT OR IGNORE INTO cos_seen VALUES (?,?)") { q in
                for i in result.rows.indices {
                    let item = result.rows[i]
                    guard let source = item.shot.frameVersion else { continue }
                    try rememberPreview(item.shot)
                    for label in item.labels {
                        sqlite3_reset(q)
                        let token = hashName(item.id.uuidString + label)
                        sqlite3_bind_text(q, 1, source, -1, transient)
                        sqlite3_bind_text(q, 2, token, -1, transient)
                        try check(sqlite3_step(q) == SQLITE_DONE)
                        if sqlite3_changes(db) > 0 { result.rows[i].added.insert(label) }
                    }
                }
            }
            try verify()
        }
    }

    private func removeOrphans(_ profile: SemanticProfile) throws {
        let names = profile.tables
        try execute("""
            DELETE FROM \(names.images) WHERE NOT EXISTS (
                SELECT 1 FROM \(names.frames) WHERE \(names.frames).pixel=\(names.images).pixel)
            """)
    }

    private func removeSources(_ sources: Set<String>, in tables: [String]) throws {
        for table in tables {
            try statement("DELETE FROM \(table) WHERE source=?") { q in
                for source in sources { _ = try row(q, source) }
            }
        }
    }

    func clear() throws {
        try transaction {
            try execute("UPDATE pose_epoch SET generation=generation+1")
            try clearPreparedSets()
            try execute("DELETE FROM cos_seen; DELETE FROM face_sample; DELETE FROM face_frame; DELETE FROM pose_frame; DELETE FROM restricted_origin; DELETE FROM origin")
            for profile in SemanticProfile.allCases {
                try execute("DELETE FROM \(profile.tables.frames); DELETE FROM \(profile.tables.images)")
            }
            for profile in SemanticProfile.allCases where profile.supportsMirror {
                try execute("DELETE FROM mirror_\(profile.mirrorSuffix); DELETE FROM mirror_checkpoint_\(profile.mirrorSuffix)")
            }
        }
    }

    // Call after revoking active jobs. Multiple source digests may share the
    // same upright pixels, so only orphaned vectors can be removed.
    func remove(frames: Set<String>, missing: Set<String> = []) throws {
        guard !frames.isEmpty || !missing.isEmpty else { return }
        try transaction {
            try execute("UPDATE pose_epoch SET generation=generation+1")
            try removePreparedDays(containing: frames)
            try removeSources(frames, in: ["pose_frame", "face_frame", "face_sample", "cos_seen"] +
                              SemanticProfile.allCases.map { $0.tables.frames })
            // A verified absence supersedes even an archive's retained-copy
            // receipt. Preserve that fact across offline starts.
            try statement("INSERT OR REPLACE INTO origin VALUES (?, '')") { q in
                for path in missing { _ = try row(q, path) }
            }
            for profile in SemanticProfile.allCases { try removeOrphans(profile) }
        }
    }

    func analyze(_ shot: Shot, access: AnalysisAccess, encoder: SemanticEncoder, authorized: () throws -> Bool) throws {
        guard encoder.profile == profile else { throw fault("分析模型与索引不匹配") }
        let epoch = try analysisGeneration()
        guard access.allows(shot), let source = shot.frameVersion, try authorized(),
              try policyToken() == access.token else {
            throw fault("未获准分析或照片身份未核验")
        }
        if try hasVector(for: shot) { return }
        // Require the approved digest even on a local volume. An external writer,
        // a replaced JPG or a stale snapshot must not poison this version.
        let stamps = try access.stamps(shot)
        let input = try access.verifiedInput(shot)
        let version = try JSONEncoder().encode(input.version)
        let pixel = "\(input.version.width)x\(input.version.height):" + input.version.digest
        let cached = try statement("SELECT 1 FROM \(images) WHERE pixel=?") { try row($0, pixel) }
        guard try authorized() else { throw fault("分析已取消") }
        let vector = cached ? nil : try encoder.image(input.image).bytes
        guard try authorized(), try access.stamps(shot) == stamps else {
            throw fault("分析输入或授权已变化，请刷新图库")
        }
        try transaction {
            guard try analysisGeneration() == epoch, try authorized(), try policyToken() == access.token else { throw fault("分析已取消") }
            try statement("INSERT OR REPLACE INTO origin VALUES (?,?)") { q in
                sqlite3_bind_text(q, 1, shot.id, -1, transient)
                sqlite3_bind_text(q, 2, source, -1, transient)
                try check(sqlite3_step(q) == SQLITE_DONE)
            }
            if let vector {
                try statement("INSERT OR IGNORE INTO \(images) VALUES (?,?)") { q in
                    sqlite3_bind_text(q, 1, pixel, -1, transient)
                    _ = vector.withUnsafeBytes { sqlite3_bind_blob(q, 2, $0.baseAddress, Int32($0.count), transient) }
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
            }
            try statement("INSERT OR IGNORE INTO \(frames) SELECT ?,pixel,? FROM \(images) WHERE pixel=?") { q in
                sqlite3_bind_text(q, 1, source, -1, transient)
                _ = version.withUnsafeBytes { sqlite3_bind_blob(q, 2, $0.baseAddress, Int32($0.count), transient) }
                sqlite3_bind_text(q, 3, pixel, -1, transient)
                try check(sqlite3_step(q) == SQLITE_DONE && sqlite3_changes(db) == 1)
            }
        }
    }

    struct SetFeatures {
        let faces, vector: Data?
    }

    // A single prepared lookup for both existing results. Shared inventory
    // entries use their granted mirror, never an open of the mounted path.
    // Local entries require stamped proof for every displayed file. In
    // particular, do not invoke poseStamps' fallback hash for unstamped files.
    func withSetFeatures(access: AnalysisAccess,
                         _ visit: ((Shot) throws -> SetFeatures?) throws -> Void) throws {
        let start = try revision()
        guard start.policy == access.token else { throw fault("套图检索授权已变化") }
        let state = try mirrorState()
        let mirrored = state?.complete == true && state?.service == access.shared?.service &&
            state?.root == access.shared?.root && state?.policy == access.token && state?.profile == profile.remoteID
        let sql = """
            SELECT (SELECT payload FROM face_frame WHERE source=?1),
                   CASE WHEN ?3 THEN (SELECT vector FROM \(mirror) WHERE source=?1 AND path=?2)
                        ELSE (SELECT vector FROM \(frames) JOIN \(images) USING(pixel) WHERE source=?1) END
            WHERE NOT EXISTS (SELECT 1 FROM restricted_origin WHERE path=?2)
            """
        try statement(sql) { q in
            try visit { shot in
                guard access.allows(shot), let source = shot.frameVersion else { return nil }
                let shared = shot.sharedRevision != nil
                if shared {
                    guard mirrored, let root = access.shared?.root, shot.id.hasPrefix(root + "/"),
                          (shot.sharedRevision ?? 0) > 0, let primary = shot.photoName,
                          let expected = shot.sharedDigests?[primary], shot.evidence?.digest == expected,
                          !shot.paired || shot.jpg.flatMap({ shot.sharedDigests?[$0] }) != nil else { return nil }
                } else {
                    guard shot.sharedDigests == nil, shot.evidence?.stamp != nil,
                          !shot.paired || shot.jpg.flatMap({ shot.evidence?.companions?[$0]?.stamp }) != nil
                    else { return nil }
                    if let root = access.shared?.root, shot.id.range(of: root + "/", options: [.caseInsensitive, .anchored]) != nil {
                        return nil
                    }
                }
                sqlite3_reset(q)
                try check(sqlite3_bind_text(q, 2, shot.id, -1, transient) == SQLITE_OK)
                try check(sqlite3_bind_int(q, 3, shared ? 1 : 0) == SQLITE_OK)
                guard try row(q, source), sqlite3_column_type(q, 0) != SQLITE_NULL || sqlite3_column_type(q, 1) != SQLITE_NULL,
                      shared || (try? access.stamps(shot)) != nil else { return nil }
                func bytes(_ column: Int32) -> Data? {
                    sqlite3_column_blob(q, column).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(q, column))) }
                }
                return SetFeatures(faces: bytes(0), vector: bytes(1))
            }
        }
        guard try revision().permits(start) else { throw fault("套图分析索引已变化，请重试") }
    }

    func reference(_ shot: Shot, access: AnalysisAccess) throws -> SemanticVector {
        guard access.allows(shot), try policyToken() == access.token,
              let source = shot.frameVersion else { throw fault("参考照片已删除或不允许分析") }
        return try statement(lookup("vector")) { q in
            sqlite3_bind_text(q, 2, shot.id, -1, transient)
            guard try row(q, source), sqlite3_column_bytes(q, 0) == profile.byteCount,
                  let bytes = sqlite3_column_blob(q, 0) else { throw fault("当前照片尚未分析") }
            return SemanticVector(profile: profile, bytes: Data(bytes: bytes, count: profile.byteCount))
        }
    }

    var isCurrentFile: Bool {
        var moved: Int32 = 1
        return sqlite3_file_control(db, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK && moved == 0
    }

    private struct Revision: Equatable {
        let external, own: Int64
        let generation, epoch: Int64
        let policy: String?
        let mirror: Data?

        // A worker may append new frames while this exact snapshot is read.
        // Removals, policy changes and mirror deltas supersede in-flight reads.
        func permits(_ earlier: Revision) -> Bool {
            generation == earlier.generation && epoch == earlier.epoch &&
                policy == earlier.policy && mirror == earlier.mirror
        }
    }

    private func revision() throws -> Revision {
        guard isCurrentFile else { throw fault("语义索引文件已替换，请重试") }
        // data_version is meaningful only on the same connection. Include
        // its own writes and read all revocation markers in the same snapshot.
        return try statement("""
            SELECT data_version,generation,epoch,token,state FROM pragma_data_version
            CROSS JOIN pose_epoch
            LEFT JOIN applied ON applied.id=1
            LEFT JOIN \(mirrorCheckpoint) ON \(mirrorCheckpoint).id=1
            WHERE pose_epoch.id=1
            """) { q in
            try check(sqlite3_step(q) == SQLITE_ROW)
            let policy = sqlite3_column_text(q, 3).map { String(cString: $0) }
            let mirror = sqlite3_column_blob(q, 4).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(q, 4))) }
            return Revision(external: sqlite3_column_int64(q, 0), own: sqlite3_total_changes64(db),
                            generation: sqlite3_column_int64(q, 1), epoch: sqlite3_column_int64(q, 2),
                            policy: policy, mirror: mirror)
        }
    }

    // Only compare SQLite data_version on the same connection. Appending
    // an authorized result leaves the revocation generation unchanged.
    func resultChanges() throws -> () -> Bool {
        let initial = try revision().external
        return { [self] in (try? revision().external) != initial }
    }

    struct Selection {
        let offsets: [Int]
        let access: AnalysisAccess
        let corrections: PhotoCorrections?
        var remote = [String: Float]()
    }

    // A group number never names a winning copy. Only memoize the identity
    // relation; strict eligibility, pending status and scores decide the
    // representative independently for every request.
    private final class Groups {
        let detached: [PhotoCopy: String]
        private var ids: [Int]
        private var byPhoto = [String: Int]()

        init(_ corrections: PhotoCorrections, count: Int) {
            detached = corrections.detached
            ids = Array(repeating: -1, count: count)
        }

        func id(_ offset: Int, photos: [Shot], identity: (Shot) -> String) -> Int {
            if ids[offset] < 0 {
                let key = identity(photos[offset])
                if let known = byPhoto[key] { ids[offset] = known }
                else {
                    ids[offset] = byPhoto.count
                    byPhoto[key] = ids[offset]
                }
            }
            return ids[offset]
        }
    }

    private final class Rows {
        let source: [Shot]
        let revision: Revision
        let folders: Set<String>
        let deleted: [String: [String: Int]]
        // 0 = not looked up, -1 = unavailable, positive = 1-based vector row.
        var locations: [Int]
        var bytes: Data
        var count = 0
        var groups: Groups?

        init(_ photos: [Shot], revision: Revision, access: AnalysisAccess, rowBytes: Int) {
            source = photos
            self.revision = revision
            folders = access.folders
            deleted = access.deleted
            locations = Array(repeating: 0, count: photos.count)
            bytes = Data(count: photos.count * rowBytes)
        }

        func matches(_ photos: [Shot], revision: Revision, access: AnalysisAccess) -> Bool {
            // Keeping the immutable value alive forces copy-on-write on any
            // path, frame, companion or shared revision change. Never keep
            // naked addresses as keys across the lifetime of an array.
            guard source.count == photos.count, self.revision == revision, folders == access.folders,
                  deleted == access.deleted else { return false }
            return source.withUnsafeBufferPointer { saved in
                photos.withUnsafeBufferPointer { $0.baseAddress == saved.baseAddress }
            }
        }
    }

    private struct Match {
        let offset: Int
        let score: Float // -infinity denotes a missing frame

        func beats(_ other: Match, in source: [Shot]) -> Bool {
            score == other.score ? source[offset].id > source[other.offset].id : score > other.score
        }
    }

    // Stable radix passes on the complete finite Float, with no rounding
    // or score bins. Positive magnitudes descend, negative magnitudes ascend.
    // Both signed zeros must reach the same path tie-break.
    private func sort(_ items: inout [Match], in photos: [Shot], flag: StopFlag) throws {
        guard items.count >= 4096, items[0].score.isFinite else {
            items.sort { $0.beats($1, in: photos) }
            return
        }
        func digit(_ score: Float, shift: Int) -> Int {
            let bits = score == 0 ? 0 : score.bitPattern
            let key = bits & 0x8000_0000 == 0 ? bits ^ 0x7fff_ffff : bits
            return Int((key >> shift) & 2047)
        }
        var scratch = [Match](repeating: items[0], count: items.count)
        for shift in [0, 11, 22] {
            try flag.checkpoint()
            var starts = [Int](repeating: 0, count: 2048)
            for item in items { starts[digit(item.score, shift: shift)] += 1 }
            var next = 0
            for i in starts.indices {
                let size = starts[i]
                starts[i] = next
                next += size
            }
            for item in items {
                let bucket = digit(item.score, shift: shift)
                scratch[starts[bucket]] = item
                starts[bucket] += 1
            }
            swap(&items, &scratch)
        }
        var first = 0
        while first < items.count {
            var end = first + 1
            while end < items.count && items[end].score == items[first].score { end += 1 }
            if end > first + 1 {
                items[first..<end].sort { photos[$0.offset].id > photos[$1.offset].id }
            }
            first = end
        }
    }

    private func cachedRows(_ candidates: [Shot], selection: Selection?, revision: Revision,
                            loadVectors: Bool) throws -> Rows? {
        guard let selection else { return nil }
        let access = selection.access
        guard revision.policy == access.token else { throw fault("语义索引的授权已变化，请重试") }
        guard cacheQueries else { return nil }
        if rows?.matches(candidates, revision: revision, access: access) != true { rows = nil }
        // One bounded working set per query queue. Large inventories on
        // smaller machines use the same exact SQLite lookup without retention.
        let budget = min(ProcessInfo.processInfo.physicalMemory / 16, 2 << 30)
        if rows == nil && loadVectors && !selection.offsets.isEmpty &&
            candidates.count <= Int(budget) / profile.byteCount {
            rows = Rows(candidates, revision: revision, access: access, rowBytes: profile.byteCount)
        }
        if let rows, let corrections = selection.corrections, rows.groups?.detached != corrections.detached {
            rows.groups = Groups(corrections, count: candidates.count)
        }
        return rows
    }

    // Keep the SQLite blob inside the lifetime of its statement row. Only
    // exact, authorized misses enter the working set, never query results.
    private func score(_ offset: Int, in photos: [Shot], query: UnsafePointer<Float>?, statement q: OpaquePointer,
                       cache: Rows?, bytes: UnsafeMutableRawBufferPointer?) throws -> Float {
        let location = cache?.locations[offset] ?? 0
        let vector: UnsafeRawPointer
        if location < 0 { return -.infinity }
        if location > 0, let bytes {
            vector = UnsafeRawPointer(bytes.baseAddress!).advanced(by: (location - 1) * profile.byteCount)
        } else {
            let shot = photos[offset]
            sqlite3_reset(q)
            try check(sqlite3_bind_text(q, 2, shot.id, -1, transient) == SQLITE_OK)
            guard let source = shot.frameVersion, try row(q, source) else {
                cache?.locations[offset] = -1
                return -.infinity
            }
            guard query != nil else { return 0 }
            guard sqlite3_column_bytes(q, 0) == profile.byteCount,
                  let data = sqlite3_column_blob(q, 0) else { throw fault("索引维度不匹配") }
            vector = data
            if let cache, let bytes {
                (bytes.baseAddress! + cache.count * profile.byteCount)
                    .copyMemory(from: data, byteCount: profile.byteCount)
                cache.count += 1
                cache.locations[offset] = cache.count
            }
        }
        guard let query else { return 0 }
        var result: Float = 0
        vDSP_dotpr(query, 1, vector.assumingMemoryBound(to: Float.self), 1, &result,
                   vDSP_Length(profile.dimensions))
        guard result.isFinite else { throw fault("索引向量异常") }
        return result
    }

    private func matches(_ photos: [Shot], query: Data?, flag: StopFlag, selection: Selection?,
                         identity: ((Shot) -> String)?, cache: Rows?) throws -> [Match] {
        let offsets = selection?.offsets
        let count = offsets?.count ?? photos.count
        let groups = selection?.corrections == nil ? nil : cache?.groups
        var byGroup = [Int](repeating: -1, count: groups == nil ? 0 : photos.count)
        var slots = [String: Int]()
        if identity != nil && groups == nil { slots.reserveCapacity(count) }
        var winners = [Match]()
        winners.reserveCapacity(count)
        try statement(lookup(query == nil ? "1" : "vector")) { q in
            func scan(_ vector: UnsafePointer<Float>?, _ bytes: UnsafeMutableRawBufferPointer?) throws {
                for i in 0..<count {
                    if i % 128 == 0 { try flag.checkpoint() }
                    let offset = offsets?[i] ?? i
                    let value: Float
                    if let remote = selection?.remote, !remote.isEmpty,
                       let frame = photos[offset].frameVersion, let score = remote[frame] {
                        value = score
                    } else {
                        value = try score(offset, in: photos, query: vector, statement: q, cache: cache, bytes: bytes)
                    }
                    let item = Match(offset: offset, score: value)
                    let slot: Int
                    if let identity, let groups {
                        let key = groups.id(offset, photos: photos, identity: identity)
                        slot = byGroup[key]
                        if slot < 0 { byGroup[key] = winners.count }
                    } else if let identity {
                        let key = identity(photos[offset])
                        slot = slots[key] ?? -1
                        if slot < 0 { slots[key] = winners.count }
                    } else { slot = -1 }
                    if slot < 0 { winners.append(item) }
                    else if item.beats(winners[slot], in: photos) { winners[slot] = item }
                }
            }
            func read(_ vector: UnsafePointer<Float>?) throws {
                if let cache { try cache.bytes.withUnsafeMutableBytes { try scan(vector, $0) } }
                else { try scan(vector, nil) }
            }
            if let query { try query.withUnsafeBytes { try read($0.bindMemory(to: Float.self).baseAddress) } }
            else { try read(nil) }
        }
        return winners
    }

    struct Order {
        let offsets: [Int]
        let coverage, eligible: Int
    }

    // nil query lists only pending or failed items in the same strict scope.
    func rank(_ candidates: [Shot], query: SemanticVector?, flag: StopFlag,
              identity: ((Shot) -> String)? = nil) throws -> SemanticHits {
        try rank(candidates, query: query, flag: flag, selection: nil, identity: identity) { order in
            var photos = [Shot]()
            photos.reserveCapacity(order.offsets.count)
            for offset in order.offsets {
                if photos.count % 512 == 0 { try flag.checkpoint() }
                photos.append(candidates[offset])
            }
            return SemanticHits(photos: photos, coverage: order.coverage)
        }
    }

    // Materialize and count the final list in one pass. Verify revocation
    // again after that work, outside the WAL snapshot, before publishing it.
    func rank<T>(_ candidates: [Shot], query: SemanticVector?, flag: StopFlag, selection: Selection?,
                 identity: ((Shot) -> String)? = nil, collect: (Order) throws -> T) throws -> T {
        try flag.checkpoint()
        if let query, query.profile != profile || query.bytes.count != profile.byteCount {
            throw fault("查询模型不匹配")
        }
        let identity = selection?.corrections?.identity ?? identity
        let before: Revision
        var winners: [Match]
        try execute("BEGIN")
        do {
            before = try revision()
            let cache = try cachedRows(candidates, selection: selection, revision: before, loadVectors: query != nil)
            winners = try matches(candidates, query: query?.bytes, flag: flag, selection: selection,
                                  identity: identity, cache: cache)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            rows = nil
            throw error
        }

        let eligible = winners.count
        winners.removeAll { $0.score.isFinite != (query != nil) }
        let coverage = query == nil ? eligible - winners.count : winners.count
        try flag.checkpoint()
        if query != nil || identity != nil { try sort(&winners, in: candidates, flag: flag) }
        try flag.checkpoint()
        let result = try collect(Order(offsets: winners.map(\.offset), coverage: coverage, eligible: eligible))
        try flag.checkpoint()
        let after = try revision()
        if after != before { rows = nil }
        guard after.permits(before) else { throw fault("语义索引已变化，请重试") }
        return result
    }
}

extension SemanticIndex {
    func mirrorState() throws -> MirrorState? {
        guard profile.supportsMirror else { return nil }
        return try statement("SELECT state FROM \(mirrorCheckpoint) WHERE id=1") { q in
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { return nil }
            try check(step == SQLITE_ROW)
            let data = Data(bytes: sqlite3_column_blob(q, 0)!, count: Int(sqlite3_column_bytes(q, 0)))
            return try JSONDecoder().decode(MirrorState.self, from: data)
        }
    }

    func dropMirror() throws {
        guard profile.supportsMirror else { return }
        try transaction {
            try clearPreparedSets()
            try execute("DELETE FROM \(mirror); DELETE FROM \(mirrorCheckpoint)")
        }
    }

    func apply(_ page: MirrorPage, state: MirrorState, replacing previous: MirrorState?,
               allowed: [String: String]) throws {
        guard profile.supportsMirror, state.profile == profile.remoteID,
              page.profile == state.profile, page.token == state.policy
        else { throw fault("NAS 语义索引版本或授权不匹配") }
        try transaction {
            guard try policyToken() == state.policy, try mirrorState() == previous else {
                throw fault("共享授权或索引已变化，请重试")
            }
            if page.reset || !page.rows.isEmpty || previous?.complete != state.complete {
                try execute("UPDATE set_list_meta SET generation=generation+1, version=NULL")
            }
            if page.reset { try execute("DELETE FROM \(mirror)") }
            try statement("DELETE FROM \(mirror) WHERE path=?") { q in
                for change in page.rows { _ = try row(q, state.root + "/" + change.location) }
            }
            try statement("INSERT INTO \(mirror) VALUES(?,?,?)") { q in
                for change in page.rows {
                    let path = state.root + "/" + change.location
                    guard let source = change.frame, allowed[path] == source else { continue }
                    guard let data = change.vector, profile.validUnitVector(data) else { throw fault("共享语义向量异常") }
                    sqlite3_reset(q)
                    sqlite3_bind_text(q, 1, path, -1, transient)
                    sqlite3_bind_text(q, 2, source, -1, transient)
                    _ = data.withUnsafeBytes { sqlite3_bind_blob(q, 3, $0.baseAddress, Int32($0.count), transient) }
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
            }
            try statement("INSERT OR REPLACE INTO \(mirrorCheckpoint) VALUES(1,?)") { q in
                let data = try JSONEncoder().encode(state)
                _ = data.withUnsafeBytes { sqlite3_bind_blob(q, 1, $0.baseAddress, Int32($0.count), transient) }
                try check(sqlite3_step(q) == SQLITE_DONE)
            }
        }
    }
}

// Store only detections with the exact analyzed frame. Person assignments
// are recomputed from the current annotation geometry, never list indices.
typealias PoseFrame = DetectionFrame<PoseDetection>
typealias FaceFrame = DetectionFrame<FaceDetection>

struct DetectionFrame<Detection: Codable>: Codable {
    let source: String
    let model: String
    let visual: VisualVersion
    let detections: [Detection]
    var photometry: Photometry?
}

extension SemanticIndex {
    // Sparse coverage is common. A hit is only a hint and still needs the
    // live per-copy authorization in poseFrame or faceFrame.
    func poseSources(flag: StopFlag) throws -> Set<String> {
        try detectionSources("pose_frame", flag: flag)
    }

    func faceSources(flag: StopFlag) throws -> Set<String> {
        try detectionSources("face_frame", flag: flag)
    }

    private func detectionSources(_ table: String, flag: StopFlag) throws -> Set<String> {
        try statement("SELECT source FROM \(table)") { q in
            var sources = Set<String>()
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { return sources }
                try check(step == SQLITE_ROW)
                if sources.count % 512 == 0 { try flag.checkpoint() }
                sources.insert(String(cString: sqlite3_column_text(q, 0)))
            }
        }
    }

    func analysisGeneration() throws -> Int64 {
        try statement("SELECT generation FROM pose_epoch WHERE id=1") { q in
            try check(sqlite3_step(q) == SQLITE_ROW)
            return sqlite3_column_int64(q, 0)
        }
    }

    func analyzePoses(_ shot: Shot, access: AnalysisAccess, photography: Bool = false,
                      detect: (CGImage) throws -> [PoseDetection] = PoseDetection.analyze,
                      authorized: () throws -> Bool) throws {
        try analyzeFrame(shot, access: access, table: "pose_frame", model: PoseDetection.version,
                         photography: photography, detect: detect, authorized: authorized)
    }

    func photographyPreview(on shot: Shot, access: AnalysisAccess,
                            authorized: () throws -> Bool) throws -> PhotographyPreview {
        let result = try analyzeFrame(shot, access: access, table: "pose_frame", model: PoseDetection.version,
                                      photography: true, reuse: true, detect: PoseDetection.analyze, authorized: authorized)
        return PhotographyPreview(frame: result.frame, stamps: result.stamps, image: result.image)
    }

    func poseFrame(on shot: Shot, access: AnalysisAccess) throws -> PoseFrame? {
        try detectionFrame(shot, access: access, table: "pose_frame", model: PoseDetection.version)
    }

    func analyzeFaces(_ shot: Shot, access: AnalysisAccess, detect: (CGImage) throws -> [FaceDetection],
                      authorized: () throws -> Bool) throws {
        try analyzeFrame(shot, access: access, table: "face_frame", model: FaceDetection.version,
                         detect: { input in
                             let faces = try detect(input)
                             guard FaceDetection.validFrame(faces) else { throw fault("LVFace-B 人脸模型输出异常") }
                             return faces
                         }, authorized: authorized)
    }

    func faceSampleSources(flag: StopFlag) throws -> Set<String> {
        try detectionSources("face_sample", flag: flag)
    }

    func isFaceSample(_ face: FaceMember) throws -> Bool {
        guard let source = face.shot.frameVersion, face.sampleKey != nil else { return false }
        return try statement("SELECT 1 FROM face_sample WHERE member=?1 AND source=?2") { q in
            sqlite3_bind_text(q, 2, source, -1, transient)
            return try face.sampleMarkers.contains { try row(q, $0) }
        }
    }

    func setFaceSample(_ face: FaceMember, enabled: Bool, access: AnalysisAccess) throws {
        try transaction {
            guard let key = face.sampleKey, let frame = try faceFrame(on: face.shot, access: access),
                  frame.detections.contains(face.detection) else { throw fault("样本画面或授权已变化") }
            if enabled {
                try statement("INSERT OR IGNORE INTO face_sample(source, member) VALUES (?,?)") { q in
                    sqlite3_bind_text(q, 1, frame.source, -1, transient)
                    sqlite3_bind_text(q, 2, key, -1, transient)
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
            } else {
                try statement("DELETE FROM face_sample WHERE member=?1 AND source=?2") { q in
                    sqlite3_bind_text(q, 2, frame.source, -1, transient)
                    for marker in face.sampleMarkers { _ = try row(q, marker) }
                }
            }
        }
    }

    func faceFrame(on shot: Shot, access: AnalysisAccess) throws -> FaceFrame? {
        let frame: FaceFrame? = try detectionFrame(shot, access: access, table: "face_frame", model: FaceDetection.version)
        guard let frame, FaceDetection.validFrame(frame.detections) else { return nil }
        return frame
    }

    @discardableResult
    private func analyzeFrame<T: Codable>(_ shot: Shot, access: AnalysisAccess, table: String, model: String,
                                           photography: Bool = false, reuse: Bool = false,
                                           detect: (CGImage) throws -> [T], authorized: () throws -> Bool) throws
        -> (frame: DetectionFrame<T>, stamps: [FileStamp], image: CGImage) {
        let epoch = try analysisGeneration()
        guard let source = shot.frameVersion, access.allows(shot), try authorized(),
              !RecycledCopies(directory: directory).visible([shot]).isEmpty,
              try policyToken() == access.token else { throw fault("未获准分析或照片身份未核验") }
        let stamps = try access.poseStamps(shot)
        let input = try access.verifiedInput(shot)
        guard input.fileName == (shot.jpg ?? shot.photoName), try authorized()
        else { throw fault("当前画面不可用或授权已变化") }
        if reuse, let stored: DetectionFrame<T> = try storedFrame(source, table: table, model: model),
           stored.visual == input.version, stored.photometry?.model == Photometry.version {
            guard try access.stamps(shot) == stamps, try authorized(), try analysisGeneration() == epoch,
                  try policyToken() == access.token else { throw fault("分析输入或授权已变化") }
            return (stored, stamps, input.image)
        }
        var frame = try DetectionFrame(source: source, model: model, visual: input.version, detections: detect(input.image))
        if photography { frame.photometry = try Photometry.analyze(input.image) }
        guard try access.stamps(shot) == stamps, try authorized() else { throw fault("分析输入或授权已变化") }
        try transaction {
            guard try analysisGeneration() == epoch, try policyToken() == access.token else { throw fault("分析已取消") }
            try statement("INSERT OR REPLACE INTO origin VALUES (?,?)") { q in
                sqlite3_bind_text(q, 1, shot.id, -1, transient)
                sqlite3_bind_text(q, 2, source, -1, transient)
                try check(sqlite3_step(q) == SQLITE_DONE)
            }
            if !photography, table == "pose_frame",
               let existing: DetectionFrame<T> = try storedFrame(source, table: table, model: model),
               existing.visual == frame.visual, existing.photometry?.model == Photometry.version {
                frame.photometry = existing.photometry
            }
            let payload = try JSONEncoder().encode(frame)
            try statement("INSERT OR REPLACE INTO \(table) VALUES (?,?)") { q in
                sqlite3_bind_text(q, 1, source, -1, transient)
                _ = payload.withUnsafeBytes { sqlite3_bind_blob(q, 2, $0.baseAddress, Int32($0.count), transient) }
                try check(sqlite3_step(q) == SQLITE_DONE)
            }
        }
        return (frame, stamps, input.image)
    }

    private func detectionFrame<T: Codable>(_ shot: Shot, access: AnalysisAccess, table: String,
                                              model: String) throws -> DetectionFrame<T>? {
        guard let source = shot.frameVersion, access.allows(shot), try policyToken() == access.token,
              try statement("SELECT 1 FROM \(table) WHERE source=?", { try row($0, source) }),
              !RecycledCopies(directory: directory).visible([shot]).isEmpty,
              (try? access.poseStamps(shot)) != nil else { return nil }
        return try storedFrame(source, table: table, model: model)
    }

    private func storedFrame<T: Codable>(_ source: String, table: String, model: String) throws -> DetectionFrame<T>? {
        try statement("SELECT payload FROM \(table) WHERE source=?") { q in
            guard try row(q, source), let data = sqlite3_column_blob(q, 0) else { return nil }
            let value = try JSONDecoder().decode(DetectionFrame<T>.self,
                from: Data(bytes: data, count: Int(sqlite3_column_bytes(q, 0))))
            return value.source == source && value.model == model ? value : nil
        }
    }
}

extension SemanticIndex {
    // Scope is a set of frame versions, so other copies sharing these
    // derived results become pending together. Preserve human annotations.
    func remove(_ module: LocalModule, sources: Set<String>) throws {
        guard !sources.isEmpty else { return }
        let tables: [String]
        switch module {
        case .semantic: tables = [frames]
        case .face: tables = ["face_sample", "face_frame"]
        case .pose: tables = ["pose_frame"]
        case .cos: tables = ["cos_seen"]
        }
        try transaction {
            try execute("UPDATE pose_epoch SET generation=generation+1")
            if module == .semantic || module == .face { try removePreparedDays(containing: sources) }
            try removeSources(sources, in: tables)
            if module == .semantic { try removeOrphans(profile) }
        }
    }
}

#if LUMA2
extension SemanticIndex {
    // Only locally encoded frames are eligible. The location mirror takes
    // precedence in reference(_:access:) and must never be echoed upstream.
    func gemmaSources(flag: StopFlag) throws -> Set<String> {
        guard profile == .gemma560 else { throw SharedResultFailure.incompatible }
        return try detectionSources(frames, flag: flag)
    }

    func cachedVisuals(for shot: Shot) throws -> [VisualVersion] {
        guard let source = shot.frameVersion else { return [] }
        var versions = [VisualVersion]()
        for model in SemanticProfile.allCases {
            try statement("SELECT version FROM \(model.tables.frames) WHERE source=?") { q in
                guard try row(q, source), let bytes = sqlite3_column_blob(q, 0) else { return }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(q, 0)))
                if let visual = try? JSONDecoder().decode(VisualVersion.self, from: data), !versions.contains(visual) {
                    versions.append(visual)
                }
            }
        }
        return versions
    }

    func authorizedOrigins(_ local: [Shot], remote: [Shot], flag: StopFlag) throws -> Set<String> {
        var current = [String: String]()
        for copy in local { current[copy.id] = copy.frameVersion }
        for copy in remote { current[copy.id] = copy.frameVersion }
        return try statement("SELECT path,source FROM origin o WHERE NOT EXISTS (SELECT 1 FROM restricted_origin r WHERE r.path=o.path AND r.source=o.source)") { q in
            var frames = Set<String>(), offset = 0
            while true {
                if offset % 512 == 0 { try flag.checkpoint() }
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { return frames }
                try check(step == SQLITE_ROW)
                let path = String(cString: sqlite3_column_text(q, 0))
                let source = String(cString: sqlite3_column_text(q, 1))
                if current[path] == source { frames.insert(source) }
                offset += 1
            }
        }
    }

    func mirroredVector(_ source: String, allowed: [String: String]) throws -> Data? {
        try statement("SELECT path,vector FROM \(mirror) WHERE source=?") { q in
            sqlite3_bind_text(q, 1, source, -1, transient)
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { return nil }
                try check(step == SQLITE_ROW)
                guard allowed[String(cString: sqlite3_column_text(q, 0))] == source,
                      sqlite3_column_bytes(q, 1) == profile.byteCount,
                      let bytes = sqlite3_column_blob(q, 1) else { continue }
                let data = Data(bytes: bytes, count: profile.byteCount)
                if profile.validUnitVector(data) { return data }
            }
        }
    }

    func hasMirror(_ path: String, source: String) throws -> Bool {
        guard profile.supportsMirror else { return false }
        return try statement("SELECT 1 FROM \(mirror) WHERE path=?1 AND source=?2") { q in
            try check(sqlite3_bind_text(q, 2, source, -1, transient) == SQLITE_OK)
            return try row(q, path)
        }
    }

    func gemmaVector(_ source: String) throws -> Data? {
        guard profile == .gemma560 else { throw SharedResultFailure.incompatible }
        return try statement("SELECT vector FROM \(frames) JOIN \(images) USING(pixel) WHERE source=?") { q in
            guard try row(q, source), sqlite3_column_bytes(q, 0) == profile.byteCount,
                  let bytes = sqlite3_column_blob(q, 0) else { return nil }
            let data = Data(bytes: bytes, count: profile.byteCount)
            return profile.validUnitVector(data) ? data : nil
        }
    }
}
#endif

extension SemanticIndex {
    // The index is authoritative for eligibility. Neither the full inventory
    // nor a face detection alone should add work to the day organizer.
    func indexedSetCopies(access: AnalysisAccess, flag: StopFlag) throws -> (Shot) -> Bool {
        let state = try mirrorState()
        let shared = state?.complete == true && state?.policy == access.token && state?.root == access.shared?.root &&
            state?.service == access.shared?.service && state?.profile == profile.remoteID
        var paths = [String: String]()
        if shared {
            try statement("""
                SELECT path,source FROM \(mirror) m WHERE length(vector)=\(profile.byteCount)
                AND NOT EXISTS (SELECT 1 FROM restricted_origin r WHERE r.path=m.path)
                """) { q in
                while true {
                    try flag.checkpoint()
                    let step = sqlite3_step(q)
                    if step == SQLITE_DONE { break }
                    try check(step == SQLITE_ROW)
                    paths[String(cString: sqlite3_column_text(q, 0))] = String(cString: sqlite3_column_text(q, 1))
                }
            }
        }
        let sources = try detectionSources(frames, flag: flag)
        return { shot in
            guard let frame = shot.frameVersion, access.allows(shot) else { return false }
            if shot.sharedRevision != nil { return paths[shot.id] == frame }
            return sources.contains(frame)
        }
    }

    // Reconciliation may repeatedly report unrelated excluded frames. Only
    // evict days that used a withdrawn frame. Path-only changes are covered
    // by the membership signature, and token changes still clear all days.
    private func removePreparedDays(containing sources: Set<String>) throws {
        guard !sources.isEmpty else { return }
        struct Inputs: Decodable { let frames: [String] }
        var stale = [String]()
        let decoder = JSONDecoder()
        try statement("SELECT day,payload FROM photo_set_day") { q in
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { break }
                try check(step == SQLITE_ROW)
                if let bytes = sqlite3_column_blob(q, 1) {
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(q, 1)))
                    if let inputs = try? decoder.decode(Inputs.self, from: data),
                       sources.isDisjoint(with: inputs.frames) { continue }
                }
                stale.append(String(cString: sqlite3_column_text(q, 0)))
            }
        }
        try statement("DELETE FROM photo_set_day WHERE day=?") { q in
            for day in stale { _ = try row(q, day) }
        }
    }

    func preparedDay(_ day: String, signature: String) throws -> PreparedPhotoSetDay? {
        try statement("SELECT payload FROM photo_set_day WHERE day=?1 AND signature=?2") { q in
            try check(sqlite3_bind_text(q, 2, signature, -1, transient) == SQLITE_OK)
            guard try row(q, day), let bytes = sqlite3_column_blob(q, 0) else { return nil }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(q, 0)))
            return try? JSONDecoder().decode(PreparedPhotoSetDay.self, from: data)
        }
    }

    func storePreparedDay(_ result: PreparedPhotoSetDay, policy: String, generation: Int64) throws {
        let data = try JSONEncoder().encode(result)
        try transaction {
            guard try policyToken() == policy, try analysisGeneration() == generation else { throw CancellationError() }
            try statement("INSERT OR REPLACE INTO photo_set_day VALUES(?,?,?)") { q in
                try check(sqlite3_bind_text(q, 1, result.day, -1, transient) == SQLITE_OK)
                try check(sqlite3_bind_text(q, 2, result.signature, -1, transient) == SQLITE_OK)
                try data.withUnsafeBytes { bytes in
                    try check(sqlite3_bind_blob(q, 3, bytes.baseAddress, Int32(bytes.count), transient) == SQLITE_OK)
                }
                try check(sqlite3_step(q) == SQLITE_DONE)
            }
        }
    }
}

// A disposable local projection of the synchronized decisions plus manual
// edits. Read the header and a page in the same WAL snapshot. The day key
// is stable across inserts and the empty key (unknown date) sorts last.
extension SemanticIndex {
    private func clearPreparedSets() throws {
        try execute("""
            DELETE FROM set_list_day;
            DELETE FROM set_list_group;
            UPDATE set_list_meta SET generation=generation+1, version=NULL;
            DELETE FROM photo_set_day;
            """)
    }

    static func hasSetList(in directory: URL, access: AnalysisAccess, version: SetPageVersion) throws -> Bool {
        do { return try readSetList(in: directory, access: access, version: version) { _, _ in true } }
        catch SetPageError.outdated { return false }
    }

    func setListGeneration() throws -> Int64 {
        try statement("SELECT generation FROM set_list_meta WHERE id=1") { q in
            try check(sqlite3_step(q) == SQLITE_ROW)
            return sqlite3_column_int64(q, 0)
        }
    }

    private func setPayload<T: Decodable>(_ type: T.Type, _ q: OpaquePointer, _ column: Int32 = 0) throws -> T {
        guard let bytes = sqlite3_column_blob(q, column) else { throw SetPageError.outdated }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(q, column)))
        guard let value = try? JSONDecoder().decode(type, from: data) else { throw SetPageError.outdated }
        return value
    }

    private static func readSetList<T>(in directory: URL, access: AnalysisAccess, version: SetPageVersion,
                                       _ read: (SemanticIndex, PhotoSetTotals) throws -> T) throws -> T {
        guard exists(in: directory) else { throw SetPageError.outdated }
        let index = try SemanticIndex(reading: directory)
        try index.execute("BEGIN DEFERRED")
        defer { try? index.execute("ROLLBACK") }
        guard try index.policyToken() == access.token else { throw fault("套图检索授权已变化") }
        guard sqlite3_table_column_metadata(index.db, nil, "set_list_meta", nil, nil, nil, nil, nil, nil) == SQLITE_OK
        else { throw SetPageError.outdated }
        let totals = try index.statement("SELECT version,totals FROM set_list_meta WHERE id=1") { q in
            guard sqlite3_step(q) == SQLITE_ROW, try index.setPayload(SetPageVersion.self, q) == version
            else { throw SetPageError.outdated }
            return try index.setPayload(PhotoSetTotals.self, q, 1)
        }
        return try read(index, totals)
    }

    static func setPage(in directory: URL, access: AnalysisAccess, version: SetPageVersion,
                        before: String?, limit: Int) throws -> (PhotoSetTotals, [SetDaySummary], Bool) {
        try readSetList(in: directory, access: access, version: version) { index, totals in
            let query = "SELECT payload FROM set_list_day WHERE day < ? ORDER BY day DESC LIMIT ?"
            return try index.statement(query) { q in
                sqlite3_bind_int64(q, 2, Int64(limit + 1))
                var next = try index.row(q, before ?? "~"), days = [SetDaySummary]()
                while next && days.count < limit {
                    days.append(try index.setPayload(SetDaySummary.self, q))
                    let code = sqlite3_step(q)
                    try index.check(code == SQLITE_ROW || code == SQLITE_DONE)
                    next = code == SQLITE_ROW
                }
                return (totals, days, next)
            }
        }
    }

    static func setDetails(in directory: URL, access: AnalysisAccess, version: SetPageVersion,
                           id: String?, day: String?) throws -> [SetGroupDetail] {
        try readSetList(in: directory, access: access, version: version) { index, _ in
            let predicate = id == nil ? "day=? ORDER BY rowid" : "id=?"
            return try index.statement("SELECT payload FROM set_list_group WHERE " + predicate) { q in
                guard let key = id ?? day, try index.row(q, key) else { throw SetPageError.outdated }
                var groups = [SetGroupDetail]()
                while true {
                    groups.append(try index.setPayload(SetGroupDetail.self, q))
                    let step = sqlite3_step(q)
                    if step == SQLITE_DONE { return groups }
                    try index.check(step == SQLITE_ROW)
                }
            }
        }
    }

    func saveSetList(_ wall: PhotoSetWall, groups: [SemanticPhotoSet], version: SetPageVersion,
                     generation: Int64, access: AnalysisAccess, corrections: PhotoCorrections, flag: StopFlag,
                     replacing prior: SetPageVersion? = nil, totals: PhotoSetTotals? = nil) throws {
        // Encode before taking the writer lock. A changed input discards this
        // build without exposing a partial page to a reader.
        let encoder = JSONEncoder()
        let days = try wall.days.map { ($0.id, try encoder.encode(SetDaySummary($0, wall: wall, corrections: corrections))) }
        let details = try groups.map { group -> (String, String, Data) in
            try flag.checkpoint()
            return (group.id, group.day ?? "", try encoder.encode(SetGroupDetail(group, corrections: corrections)))
        }
        func bind(_ data: Data, _ q: OpaquePointer, _ column: Int32) throws {
            try data.withUnsafeBytes {
                try check(sqlite3_bind_blob(q, column, $0.baseAddress, Int32($0.count), transient) == SQLITE_OK)
            }
        }
        try transaction {
            try flag.checkpoint()
            guard try policyToken() == access.token, try setListGeneration() == generation else { throw SetPageError.outdated }
            if let prior {
                try statement("SELECT version FROM set_list_meta WHERE id=1") { q in
                    guard sqlite3_step(q) == SQLITE_ROW, try setPayload(SetPageVersion.self, q) == prior
                    else { throw SetPageError.outdated }
                }
                for table in ["set_list_day", "set_list_group"] {
                    try statement("DELETE FROM \(table) WHERE day=?") { q in
                        for (key, _) in days { _ = try row(q, key) }
                    }
                }
            } else {
                try execute("DELETE FROM set_list_day; DELETE FROM set_list_group")
            }
            try statement("INSERT INTO set_list_day VALUES(?,?)") { q in
                for (key, data) in days {
                    sqlite3_reset(q)
                    try bind(data, q, 2)
                    _ = try row(q, key)
                }
            }
            try statement("INSERT INTO set_list_group VALUES(?,?,?)") { q in
                for (id, day, data) in details {
                    sqlite3_reset(q)
                    try check(sqlite3_bind_text(q, 2, day, -1, transient) == SQLITE_OK)
                    try bind(data, q, 3)
                    _ = try row(q, id)
                }
            }
            try statement("UPDATE set_list_meta SET version=?,totals=? WHERE id=1") { q in
                try bind(encoder.encode(version), q, 1)
                try bind(encoder.encode(totals ?? wall.totals), q, 2)
                try check(sqlite3_step(q) == SQLITE_DONE)
            }
        }
    }
}
