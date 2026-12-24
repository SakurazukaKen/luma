#if LUMA2
import CryptoKit
import Foundation
import SQLite3

// Only the explicit photo comparison may populate this cache. The caller
// verifies the original and the selection even when recognition is reusable.
struct SAMPhotoCache {
    private let directory: URL
    private let shot: Shot
    private let visual: VisualVersion
    private let focal35: Double?
    private let epoch: Int64
    private let access: AnalysisAccess
    private let generation: UInt64

    // Snapshot in memory only. No lock is held while calling back to the
    // main thread. Clear and commit use the same short-lived critical section.
    private static let io = NSLock()
    private static let gate = NSLock()
    private static var generations = [String: UInt64]()
    private static func generation(in directory: URL) -> UInt64 {
        gate.withLock { generations[BrowseDirectory.pinnedPath(directory.path)] ?? 0 }
    }

    init(directory: URL, shot: Shot, visual: VisualVersion, focal35: Double?, epoch: Int64, access: AnalysisAccess) {
        self.directory = directory
        self.shot = shot
        self.visual = visual
        self.focal35 = focal35
        self.epoch = epoch
        self.access = access
        generation = Self.generation(in: directory)
    }

    private static let format = "mhr-lod1-v1"
    private static let profile = Data((RTMPose.guidedModel + "/" + format + "/focal35-v1").utf8)

    // Logical SQLite file size, including indexes, shared topology and free
    // pages. Counting never decodes meshes and never creates a database.
    static func usage(in directory: URL) throws -> (people: Int, bytes: Int64) {
        try io.withLock {
            guard let size = try CacheDB.size(directory), size > 0 else { return (0, 0) }
            let db = try CacheDB(directory, write: false)
            return (try db.count(profile), size)
        }
    }

    static func clear(in directory: URL) throws {
        try io.withLock {
            gate.withLock { generations[BrowseDirectory.pinnedPath(directory.path), default: 0] &+= 1 }
            try CacheDB.remove(directory)
        }
    }

    // The registry lives in the cache, not in SemanticIndex.origin. Hash
    // every ancestor once on manual save so excluding an offline or read-only
    // copy needs neither a library scan nor storing a path in plain text.
    private static func folderToken(_ folder: String) -> Data {
        token(BrowseDirectory.pinnedPath(folder).folding(options: .caseInsensitive, locale: nil))
    }

    static func remove(in directory: URL, folders: Set<String> = [], recycled: [BinEntry] = [],
                       copies: Set<String> = [], replaced: [String: Set<String>] = [:]) throws {
        guard !folders.isEmpty || !recycled.isEmpty || !copies.isEmpty || !replaced.isEmpty else { return }
        try io.withLock {
            gate.withLock { generations[BrowseDirectory.pinnedPath(directory.path), default: 0] &+= 1 }
            guard try CacheDB.size(directory) != nil else { return }
            let db = try CacheDB(directory, write: true)
            try db.execute("BEGIN IMMEDIATE")
            for copy in copies {
                try db.execute("DELETE FROM recognition WHERE copy=?", [token(copy)])
            }
            for folder in folders {
                try db.execute("DELETE FROM recognition WHERE frame IN (SELECT frame FROM scope WHERE ancestor=?)",
                               [folderToken(folder)])
            }
            for (copy, sources) in replaced {
                for source in sources {
                    try db.execute("DELETE FROM recognition WHERE copy=? AND source=?", [token(copy), token(source)])
                }
            }
            for entry in recycled {
                for (copy, source) in recycledFrames(entry.members) {
                    try db.execute("DELETE FROM recognition WHERE copy=? AND source=?", [token(copy), token(source.stored)])
                }
            }
            try db.execute("COMMIT")
        }
    }

    private struct Version: Encodable {
        let profile = SAMPhotoCache.profile
        let copy, source: String
        let visual: VisualVersion
        let focal35: Double?
    }

    // A v39 recognition carried only the dimension and body fields. Keep
    // those bytes readable by older builds. The optional camera descriptor
    // contains no copy, original digest, label, face or photo pixels.
    private struct Camera: Codable {
        let visual: VisualVersion
        let focal35: Double?
        let browseKey: String?
    }

    private struct Record: Codable {
        let width, height: Int
        let bodies: [RTMPose.Recognition.Body]
        let camera: Data?
    }

    private static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    private func recognition(_ db: CacheDB, _ id: Data) throws -> [PoseDetection]? {
        guard let data = try db.read("SELECT payload,seal FROM recognition WHERE frame=?", [id], verified: true)
        else { return nil }
        return try decode(data)
    }

    // Fixed little-endian UInt16 LOD1 topology from Semantic/MHR.md.
    private static func canonical(_ faces: Data) -> Bool {
        let signature = digest(faces).base64EncodedString()
        #if LUMA_TESTING
        // The isolated PhotoPose worker emits the deterministic i % 18439 fixture.
        if signature == "Qzcg2jYXJ90hCNwedccHpUaJw56bzoeuAH3b9yxPSlo=" { return true }
        #endif
        return signature == "8qwfAxo03E/UdbXXNZBKZcLNG3ajfHf/LETLd1l6XDY="
    }

    private static func token(_ value: String) -> Data {
        digest(Data(value.precomposedStringWithCanonicalMapping.utf8))
    }

    private func key() throws -> Data? {
        guard generation == Self.generation(in: directory),
              let source = shot.frameVersion, shot.sharedDigests == nil, shot.sharedRevision == nil,
              try SemanticIndex.temporaryPoseEpoch(on: shot, in: directory, access: access) == epoch
        else { return nil }
        return try Self.digest(Self.encode(Version(copy: shot.id, source: source, visual: visual, focal35: focal35)))
    }

    private func decode(_ data: Data) throws -> [PoseDetection] {
        try RTMPose.decodeDetections(data, width: visual.width, height: visual.height, guided: true)
    }

    // The worker accepts a tolerance during matching. A cache hit needs
    // an exact guide, and no second candidate inside the worker tolerance.
    private func unique(_ guide: [String: [Double]], in bodies: [PoseDetection]) -> Bool {
        let candidates = bodies.compactMap(\.guide)
        guard candidates.contains(guide) else { return false }
        return candidates.filter { candidate in
            guide.allSatisfy { name, ray in
                zip(ray, candidate[name] ?? []).allSatisfy { abs($0 - $1) <= 1e-5 }
            }
        }.count == 1
    }

    func detections() -> [PoseDetection]? {
        Self.io.withLock {
            guard let id = try? key(), let db = try? CacheDB(directory, write: false),
                  let bodies = try? recognition(db, id) else { return nil }
            return bodies
        }
    }

    // A new person request uses the latest checked policy. Pin it before
    // starting the worker so a clear during generation still fences writes.
    func rechecked(_ policy: AnalysisAccess) -> SAMPhotoCache? {
        guard policy.canCachePhotoPose(shot),
              let current = try? SemanticIndex.temporaryPoseEpoch(on: shot, in: directory, access: policy)
        else { return nil }
        return SAMPhotoCache(directory: directory, shot: shot, visual: visual, focal35: focal35,
                             epoch: current, access: policy)
    }

    func surface(guide: [String: [Double]]) -> [String: Any]? {
        Self.io.lock()
        defer { Self.io.unlock() }
        guard let id = try? key(), let db = try? CacheDB(directory, write: false),
              let bodies = try? recognition(db, id), unique(guide, in: bodies),
              let person = try? Self.digest(Self.encode(guide)),
              let vertices = try? db.read("SELECT vertices,seal FROM mesh WHERE frame=? AND guide=?",
                                          [id, person], verified: true),
              let faces = try? db.read("SELECT faces FROM topology WHERE id=1", []), Self.canonical(faces)
        else { return nil }
        let output: [String: Any] = ["format": Self.format, "width": visual.width, "height": visual.height,
            "vertices": vertices.base64EncodedString(), "faces": faces.base64EncodedString()]
        return try? checked(output)
    }

    private func checked(_ surface: [String: Any]) throws -> [String: Any]? {
        guard JSONSerialization.isValidJSONObject(surface) else { return nil }
        let data = try JSONSerialization.data(withJSONObject: surface, options: .withoutEscapingSlashes)
        return try RTMPose.decodeSurface(data, width: visual.width, height: visual.height)
    }

    func store(detections: [PoseDetection], guide: [String: [Double]], surface: [String: Any],
               stop: StopFlag? = nil, authorized: () -> Bool) {
        do {
            let bodies = detections.map { RTMPose.Recognition.Body(joints: $0.joints, guide: $0.guide, turn: $0.turn) }
            let camera = try Self.encode(Camera(visual: visual, focal35: focal35, browseKey: shot.browseVersion?.key))
            let payload = try Self.encode(Record(width: visual.width, height: visual.height, bodies: bodies, camera: camera))
            guard try unique(guide, in: decode(payload)),
                  let valid = try checked(surface),
                  let encoded = valid["vertices"] as? String, let vertices = Data(base64Encoded: encoded),
                  let topology = valid["faces"] as? String, let faces = Data(base64Encoded: topology),
                  Self.canonical(faces), authorized() else { return }
            let person = try Self.digest(Self.encode(guide))
            Self.io.lock()
            defer { Self.io.unlock() }
            guard let id = try key(), let source = shot.frameVersion else { return }
            try stop?.checkpoint()
            let db = try CacheDB.writer(directory)
            // Fail before writing any derived data, including a replacement
            // for a previously valid mesh. A failed mark is not corruption.
            try db.excludeFromBackup()
            try db.execute("BEGIN IMMEDIATE")
            if try db.read("SELECT faces FROM topology WHERE id=1", []) != faces {
                try db.execute("INSERT OR REPLACE INTO topology VALUES (1,?)", [faces])
            }
            let copy = Self.token(shot.id)
            try db.execute("DELETE FROM recognition WHERE copy=? AND frame<>?", [copy, id])
            try db.execute("""
                INSERT INTO recognition VALUES (?,?,?,?,?,?)
                ON CONFLICT(frame) DO UPDATE SET payload=excluded.payload, seal=excluded.seal
                """, [id, Self.profile, copy, Self.token(source), payload, CacheDB.seal([id], payload)])
            var folder = shot.folder
            while !folder.isEmpty {
                try db.execute("INSERT OR IGNORE INTO scope VALUES (?,?)", [Self.folderToken(folder), id])
                if folder == "/" { break }
                folder = (folder as NSString).deletingLastPathComponent
            }
            try db.execute("INSERT OR REPLACE INTO mesh VALUES (?,?,?,?)",
                           [id, person, vertices, CacheDB.seal([id, person], vertices)])
            try stop?.checkpoint()
            try db.execute("COMMIT")
            // Some filesystems drop the attribute on modification.
            try db.excludeFromBackup()
        } catch {
            // Closing the connection rolls back an incomplete write. Saving a
            // derived result must never prevent viewing a successful inference.
        }
    }
}

extension SAMPhotoCache {
    // Read the small identity columns once. Do not load vertices until a
    // specific, currently allowed Mac copy has an exact NAS counterpart.
    struct Inventory {
        fileprivate struct Row {
            let frame, source: Data
            var people: Int
        }
        fileprivate let rows: [Data: Row]
        var people: Int { rows.values.reduce(0) { $0 + $1.people } }

        // A copy token plus a unique source token only narrows the candidates.
        // match() still needs the stored browse stamp or the actual original.
        func candidateFrames(_ copies: [Shot], targets: [String: Shot]) -> [String: String] {
            var wanted = [String: Row]()
            for copy in copies where copy.frameVersion == nil && copy.browseVersion != nil {
                wanted[copy.id] = rows[token(copy.id)]
            }
            guard !wanted.isEmpty else { return [:] }
            var versions = [Data: String]()
            let keys = Set(wanted.values.map(\.source))
            for frame in targets.keys {
                let value = token(frame)
                if keys.contains(value) { versions[value] = frame }
            }
            return wanted.compactMapValues { versions[$0.source] }
        }

        private func record(_ frame: Data, in directory: URL) throws -> Record {
            try io.withLock {
                let db = try CacheDB(directory, write: false)
                guard let data = try db.read("SELECT payload,seal FROM recognition WHERE frame=?", [frame],
                                             verified: true) else { throw fault("白模缓存已变化") }
                return try JSONDecoder().decode(Record.self, from: data)
            }
        }

        func match(_ shot: Shot, directory: URL, access: AnalysisAccess, epoch: Int64, index: SemanticIndex,
                   remote: Shot, candidateOnly: Bool, verifyLegacy: Bool, check: () throws -> Void) throws -> SAMPhotoCache? {
            guard let source = shot.frameVersion, let row = rows[token(shot.id)], row.source == token(source),
                  access.allows(shot), shot.sharedDigests == nil, shot.sharedRevision == nil else { return nil }
            let record = try record(row.frame, in: directory)
            func validated(_ visual: VisualVersion, _ focal35: Double?) throws -> SAMPhotoCache? {
                let cache = SAMPhotoCache(directory: directory, shot: shot, visual: visual, focal35: focal35,
                                          epoch: epoch, access: access)
                guard visual.preprocessing == "sRGB-2560-v1", Data(base64Encoded: visual.digest)?.count == 32,
                      focal35.map({ (1...65535).contains($0) }) ?? true,
                      try cache.key() == row.frame else { return nil }
                return cache
            }
            if let bytes = record.camera {
                let camera = try JSONDecoder().decode(Camera.self, from: bytes)
                if candidateOnly {
                    guard let key = camera.browseKey, key == shot.browseVersion?.key else { return nil }
                }
                return try validated(camera.visual, camera.focal35)
            }
            // A catalog visual can recover a v39 key only when this copy has
            // independent evidence. It cannot identify a newly listed file.
            if !candidateOnly {
                for visual in try index.cachedVisuals(for: shot) {
                    for focal in Set([shot.capture?.equivalent, remote.capture?.equivalent, nil]) {
                        if let cache = try validated(visual, focal) { return cache }
                    }
                }
            }
            guard verifyLegacy, access.canCachePhotoPose(shot) else { return nil }
            try check()
            return try autoreleasepool {
                guard try SemanticIndex.temporaryPoseEpoch(on: shot, in: directory, access: access) == epoch,
                      let stamps = try? access.poseStamps(shot),
                      let input = try? access.verifiedInput(shot, forPhotoPose: true),
                      input.fileName == (shot.jpg ?? shot.photoName),
                      (try? access.stillShows(shot, stamps: stamps)) == true else { return nil }
                try check()
                return try validated(input.version, input.focal35)
            }
        }
    }

    static func inventory(in directory: URL) throws -> Inventory {
        try io.withLock {
            guard let size = try CacheDB.size(directory), size > 0 else { return Inventory(rows: [:]) }
            return try CacheDB(directory, write: false).inventory(profile)
        }
    }

    struct ReceiptTarget: Encodable {
        let service, policy, copy: String
        let revision: Int?

        // Preserve the ordered string array already committed to by sent.target.
        func encode(to encoder: Encoder) throws {
            var values = encoder.unkeyedContainer()
            try values.encode(service)
            try values.encode(policy)
            try values.encode(copy)
            try values.encode(String(revision ?? 0))
        }
    }

    // Receipts live and die with the exact mesh. The frame commits to
    // model, visual version and camera. Do not persist a NAS or Mac path.
    func acknowledged(_ guide: [String: [Double]], by destination: ReceiptTarget, save: Bool = false) -> Bool {
        Self.io.withLock {
            do {
                guard let frame = try key(), try CacheDB.size(directory) != nil else { return false }
                let person = try Self.digest(Self.encode(guide))
                let target = try Self.digest(Self.encode(destination))
                let db = try CacheDB(directory, write: save)
                if save {
                    try db.excludeFromBackup()
                    try db.execute("INSERT OR REPLACE INTO sent VALUES (?,?,?)", [frame, person, target])
                    try db.excludeFromBackup()
                }
                return try db.read("SELECT target FROM sent WHERE frame=? AND guide=?", [frame, person]) == target
            } catch { return false }
        }
    }

    // Rebuild the allowlisted wire representation. Never send the raw
    // recognition payload or the user's local camera descriptor.
    func publication(_ guide: [String: [Double]]) throws -> [String: Any]? {
        guard let detections = detections(), unique(guide, in: detections), let mesh = surface(guide: guide)
        else { return nil }
        let bodies = detections.map { RTMPose.Recognition.Body(joints: $0.joints, guide: $0.guide, turn: $0.turn) }
        let pose: [String: Any] = ["width": visual.width, "height": visual.height, "digest": visual.digest,
                                   "bodies": try JSONSerialization.jsonObject(with: Self.encode(bodies))]
        var result: [String: Any] = ["profile": RTMPose.guidedModel, "pose": pose, "guide": guide, "mesh": mesh]
        result["focal35"] = focal35
        return result
    }
}

// A short-lived local connection. Never add SAM results to the ratings,
// shared journals or semantic index.
private final class CacheDB {
    private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let failure = fault("无法读写本机白模缓存")

    private static let name = "SAMPhotoCache.sqlite"
    private struct DamagedHeader: Error {}

    // Rebuild only on a verified private file with an unreadable SQLite
    // header. A lock, disk-full error or denied write must not erase good rows.
    static func writer(_ directory: URL) throws -> CacheDB {
        do { return try CacheDB(directory, write: true) }
        catch is DamagedHeader {
            try remove(directory)
            return try CacheDB(directory, write: true)
        }
    }

    private static func path(_ directory: URL) throws -> String? {
        guard directory.isFileURL else { throw failure }
        let parent = BrowseDirectory.pinnedPath(directory.path)
        let fd = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw failure }
        defer { close(fd) }
        var st = stat(), volume = statfs()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o022 == 0,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw failure }
        return parent + "/" + name
    }

    static func size(_ directory: URL) throws -> Int64? {
        guard let path = try Self.path(directory) else { return nil }
        var st = stat()
        if lstat(path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw failure
        }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_uid == geteuid(), st.st_nlink == 1,
              st.st_mode & 0o077 == 0 else { throw failure }
        return st.st_size
    }

    static func remove(_ directory: URL) throws {
        guard let path = try Self.path(directory), try size(directory) != nil else { return }
        for file in [path + "-journal", path] {
            if unlink(file) != 0 && errno != ENOENT { throw failure }
        }
    }

    func excludeFromBackup() throws {
        guard let file = sqlite3_db_filename(db, "main") else { throw Self.failure }
        let path = String(cString: file)
        var url = URL(fileURLWithPath: path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        let fresh = URL(fileURLWithPath: path)
        if try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true { return }
        // On macOS an already-excluded parent (including /private/tmp)
        // can mask a successful per-file exclusion in URLResourceValues.
        var bytes = [UInt8](repeating: 0, count: 256)
        let n = getxattr(path, "com.apple.metadata:com_apple_backup_excludeItem", &bytes, bytes.count, 0, XATTR_NOFOLLOW)
        guard n > 0,
              try PropertyListSerialization.propertyList(from: Data(bytes.prefix(n)), format: nil) as? String == "com.apple.backupd"
        else { throw Self.failure }
    }

    init(_ directory: URL, write: Bool) throws {
        guard let path = try Self.path(directory) else { throw Self.failure }
        if write {
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
            if fd >= 0 { close(fd) }
            else if errno != EEXIST { throw Self.failure }
        }
        guard try Self.size(directory) != nil else { throw Self.failure }
        let mode = (write ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(path, &db, mode, nil) == SQLITE_OK else { throw Self.failure }
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 1024 * 1024)
        try execute("PRAGMA trusted_schema=OFF")
        if write {
            let code = sqlite3_exec(db, "PRAGMA schema_version", nil, nil, nil)
            if code == SQLITE_NOTADB || code == SQLITE_CORRUPT { throw DamagedHeader() }
            guard code == SQLITE_OK else { throw Self.failure }
            try execute("PRAGMA journal_mode=DELETE")
            try execute("PRAGMA secure_delete=ON")
            try execute("PRAGMA foreign_keys=ON")
            try execute("CREATE TABLE IF NOT EXISTS topology(id INTEGER PRIMARY KEY, faces BLOB NOT NULL)")
            try execute("""
                CREATE TABLE IF NOT EXISTS recognition(frame BLOB PRIMARY KEY, profile BLOB NOT NULL,
                    copy BLOB NOT NULL UNIQUE, source BLOB NOT NULL, payload BLOB NOT NULL, seal BLOB NOT NULL)
                """)
            try execute("""
                CREATE TABLE IF NOT EXISTS scope(ancestor BLOB NOT NULL, frame BLOB NOT NULL,
                    PRIMARY KEY(ancestor,frame), FOREIGN KEY(frame) REFERENCES recognition(frame) ON DELETE CASCADE)
                """)
            try execute("CREATE INDEX IF NOT EXISTS scope_frame ON scope(frame)")
            try execute("""
                CREATE TABLE IF NOT EXISTS mesh(frame BLOB NOT NULL, guide BLOB NOT NULL,
                    vertices BLOB NOT NULL, seal BLOB NOT NULL, PRIMARY KEY(frame,guide),
                    FOREIGN KEY(frame) REFERENCES recognition(frame) ON DELETE CASCADE)
                """)
            try execute("""
                CREATE TABLE IF NOT EXISTS sent(frame BLOB NOT NULL, guide BLOB NOT NULL, target BLOB NOT NULL,
                    PRIMARY KEY(frame,guide), FOREIGN KEY(frame,guide) REFERENCES mesh(frame,guide) ON DELETE CASCADE)
                """)
        }
    }

    deinit { sqlite3_close(db) }

    private func statement<T>(_ sql: String, _ values: [Data], _ work: (OpaquePointer) throws -> T) throws -> T {
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK, let q else { throw Self.failure }
        defer { sqlite3_finalize(q) }
        for (index, value) in values.enumerated() {
            let code = value.withUnsafeBytes {
                sqlite3_bind_blob(q, Int32(index + 1), $0.baseAddress, Int32($0.count), transient)
            }
            guard code == SQLITE_OK else { throw Self.failure }
        }
        return try work(q)
    }

    func execute(_ sql: String, _ values: [Data] = []) throws {
        try statement(sql, values) { q in
            let step = sqlite3_step(q)
            guard step == SQLITE_DONE || step == SQLITE_ROW else { throw Self.failure }
        }
    }

    func inventory(_ profile: Data) throws -> SAMPhotoCache.Inventory {
        try statement("""
            SELECT copy,source,frame,count(*) FROM recognition JOIN mesh USING(frame)
            WHERE profile=? GROUP BY copy,source,frame
            """, [profile]) { q in
            var rows = [Data: SAMPhotoCache.Inventory.Row]()
            func read(_ column: Int32) throws -> Data {
                guard sqlite3_column_bytes(q, column) == 32, let bytes = sqlite3_column_blob(q, column)
                else { throw Self.failure }
                return Data(bytes: bytes, count: 32)
            }
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { return SAMPhotoCache.Inventory(rows: rows) }
                guard step == SQLITE_ROW else { throw Self.failure }
                rows[try read(0)] = try .init(frame: read(2), source: read(1), people: Int(sqlite3_column_int(q, 3)))
            }
        }
    }

    func count(_ profile: Data) throws -> Int {
        try statement("""
            SELECT count(*) FROM mesh JOIN recognition USING(frame)
            WHERE profile=? AND length(vertices)=221268
            AND EXISTS(SELECT 1 FROM topology WHERE id=1 AND length(faces)=221244)
            """, [profile]) { q in
            guard sqlite3_step(q) == SQLITE_ROW else { throw Self.failure }
            return Int(sqlite3_column_int64(q, 0))
        }
    }

    // Each identity is a fixed-width digest. Include them in the checksum so
    // even a valid-looking payload copied to another row cannot be reused.
    static func seal(_ identities: [Data], _ bytes: Data) -> Data {
        var hash = SHA256()
        for identity in identities { hash.update(data: identity) }
        hash.update(data: bytes)
        return Data(hash.finalize())
    }

    func read(_ sql: String, _ values: [Data], verified: Bool = false) throws -> Data? {
        try statement(sql, values) { q in
            guard sqlite3_step(q) == SQLITE_ROW, let bytes = sqlite3_column_blob(q, 0) else { return nil }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(q, 0)))
            if verified {
                guard sqlite3_column_bytes(q, 1) == 32, let seal = sqlite3_column_blob(q, 1),
                      Self.seal(values, data) == Data(bytes: seal, count: 32) else { return nil }
            }
            return data
        }
    }
}
#endif
