import Foundation
import SQLite3

enum SharedRatingMode: String, Codable, CaseIterable {
    case automatic, manual, off

    var title: String {
        switch self {
        case .automatic: return "自动"
        case .manual: return "手动"
        case .off: return "关闭"
        }
    }
}

struct LibraryCheckpoint: Codable {
    let root: String
    let cursor: String
    let total: Int
    let complete: Bool
    let lastSync: Date?
    let excluded: [String]
    var aiExcluded: [String]
    var ratingsReconciled: Bool?
    var protected: Bool?
    var ratingService: String?
    var ratingMode: SharedRatingMode?
    #if LUMA2
    var resultSelection: SharedResultSelection?
    var revoked: Bool?
    var thumbnails: Bool?
    #endif

    func folders(_ rules: [String]) -> Set<String> {
        Set(rules.map { $0 == "." ? root : root + "/" + $0 })
    }
}

struct SharedSnapshot {
    let state: LibraryCheckpoint
    let photos: [Shot]
}

private struct LibraryPage: Decodable {
    struct Member: Decodable {
        let path: String
        let sha256: String
        let aiExcluded: Bool?
        let size: Int64?
        let frame: String?
    }
    struct Group: Decodable {
        let revision: Int?
        let location: String
        let files: [Member]
        let capture: Capture?

        func photo(root: String) throws -> Shot {
            let folder = (location as NSString).deletingLastPathComponent
            let names = files.map { ($0.path as NSString).lastPathComponent }
            let shots = assemble([[folder] + names], root: root)
            guard LibraryPage.valid(location), files.allSatisfy({
                Data(base64Encoded: $0.sha256)?.count == 32 &&
                ($0.frame.map { Data(base64Encoded: $0)?.count == 32 } ?? true) && LibraryPage.valid($0.path) && ($0.path as NSString).deletingLastPathComponent == folder
            }), Set(names).count == files.count, shots.count == 1,
                var shot = shots.first, shot.files.count == names.count, shot.id == root + "/" + location,
                let name = shot.photoName,
                let main = files.first(where: { $0.path == (folder.isEmpty ? "" : folder + "/") + name })
            else { throw fault("共享照片组路径或身份异常，请重新核对") }
            shot.inheritedAIExclusion = files.contains { $0.aiExcluded == true }
            shot.sharedRevision = revision
            shot.sharedDigests = Dictionary(uniqueKeysWithValues: zip(names, files.map(\.sha256)))
            shot.evidence = PhotoEvidence(digest: main.sha256, stamp: nil, changeSeconds: -1, changeNanos: -1, capture: capture, sharedSize: main.size)
            if shot.paired, let jpg = shot.jpg {
                shot.evidence?.jpegFrame = files.first { ($0.path as NSString).lastPathComponent == jpg }?.frame
            }
            return shot
        }
    }
    let reset: Bool
    let count: Int
    let groups: [Group]
    let invalidate: [String]
    let complete: Bool
    let cursor: String
    let excluded: [String]
    let aiExcluded: [String]

    static func valid(_ path: String) -> Bool {
        !path.isEmpty && !path.utf8.contains(0) &&
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

protocol LibraryDevice {
    var serviceID: String { get }
    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any]
}

extension MacDevice: LibraryDevice {}

// A separate connection keeps network waits and page commits off the UI thread.
// Only the derived NAS index is replaceable. Local edits never enter this table.
final class SharedLibrary {
    // A manual AI exchange must never make a folder open in shared browsing mode.
    enum Inventory: String { case shared, results }
    let inventory: Inventory
    private var photoTable: String { inventory.rawValue + "_photo" }
    private var checkpointTable: String { inventory.rawValue + "_checkpoint" }
    private var db: OpaquePointer?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private(set) var archive: URL
    private var prepared = false
    let policyURL: URL
    private var activePolicy: Int?

    init(_ url: URL, inventory: Inventory = .shared) throws {
        self.inventory = inventory
        policyURL = url.appendingPathExtension("protection")
        archive = url.deletingLastPathComponent()
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            throw fault("无法打开共享索引")
        }
        sqlite3_busy_timeout(db, 1500)
    }

    deinit { sqlite3_close(db) }

    private func check(_ ok: Bool) throws {
        if !ok { throw fault(String(cString: sqlite3_errmsg(db))) }
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    func prepare(automatic: Bool = false) throws {
        guard !prepared else { return }
        // A first-pairing backup may predate years of local edits. Take a
        // fresh, WAL-consistent snapshot before enrolling an existing library.
        let table = automatic ? "paired_backup" : "shared_backup"
        let prior: UUID?
        if sqlite3_table_column_metadata(db, nil, table, nil, nil, nil, nil, nil, nil) == SQLITE_OK {
            prior = try read("SELECT archive FROM \(table)", UUID.self).first
        } else {
            prior = nil
        }
        func directory(_ id: UUID) -> URL { archive.appendingPathComponent("BeforeSync-" + id.uuidString) }
        if let prior,
           let expected = try? Data(contentsOf: directory(prior).appendingPathComponent("sha256")),
           let actual = try? streamHash(directory(prior).appendingPathComponent("ratings.sqlite")),
           actual == expected {
            archive = directory(prior)
        } else {
            let id = UUID()
            let destination = directory(id)
            try Ratings.writeBackup(db, to: destination)
            try execute("CREATE TABLE IF NOT EXISTS \(table)(id INTEGER PRIMARY KEY, archive BLOB NOT NULL)")
            try statement("INSERT OR REPLACE INTO \(table) VALUES (1,?)") { try write($0, id) }
            archive = destination
        }
        try execute("""
            CREATE TABLE IF NOT EXISTS \(photoTable)(location TEXT PRIMARY KEY, photo BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS \(checkpointTable)(id INTEGER PRIMARY KEY, state BLOB NOT NULL);
            """)
        prepared = true
    }

    private func statement(_ sql: String, _ operation: (OpaquePointer) throws -> Void) throws {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        try operation(stmt!)
    }

    private func read<T: Decodable>(_ sql: String, _ type: T.Type, binding: [String] = []) throws -> [T] {
        var values = [T]()
        try statement(sql) { q in
            for (offset, value) in binding.enumerated() {
                try check(sqlite3_bind_text(q, Int32(offset + 1), value, -1, transient) == SQLITE_OK)
            }
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { break }
                try check(step == SQLITE_ROW)
                let data = Data(bytes: sqlite3_column_blob(q, 0), count: Int(sqlite3_column_bytes(q, 0)))
                values.append(try decoder.decode(type, from: data))
            }
        }
        return values
    }

    private func write<T: Encodable>(_ q: OpaquePointer, _ value: T) throws {
        try encoder.encode(value).withUnsafeBytes {
            try check(sqlite3_bind_blob(q, 1, $0.baseAddress, Int32($0.count), transient) == SQLITE_OK)
        }
        try check(sqlite3_step(q) == SQLITE_DONE)
    }

    func checkpoint() throws -> LibraryCheckpoint? { try checkpoint(in: inventory) }

    private func checkpoint(in scope: Inventory) throws -> LibraryCheckpoint? {
        let checkpointTable = scope.rawValue + "_checkpoint"
        guard sqlite3_table_column_metadata(db, nil, checkpointTable, nil, nil, nil, nil, nil, nil) == SQLITE_OK
        else { return nil }
        return try read("SELECT state FROM \(checkpointTable)", LibraryCheckpoint.self).first
    }

    // A complete inventory alone says nothing about the subsequent rating sync.
    // Each new page clears this flag, including an empty incremental page.
    func finishRatings(cursor: String, mode: SharedRatingMode = .manual) throws {
        _ = try updateCheckpoint(cursor: cursor) { state in
            guard state.complete else { throw fault("请先完成共享图库同步") }
            state.ratingsReconciled = mode != .off
            state.ratingMode = mode
        }
    }

    #if LUMA2
    // The inventories have separate cursors but share a single applied
    // protection epoch. Revoke both grants before advancing that epoch.
    func revokeMeshFollowing(service: String) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            for scope in [Inventory.shared, .results] {
                guard var state = try checkpoint(in: scope), state.ratingService == service,
                      let selection = state.resultSelection, selection.meshes else { continue }
                state.resultSelection = selection.gemma ? SharedResultSelection(gemma: true) : nil
                try statement("UPDATE \(scope.rawValue)_checkpoint SET state=? WHERE id=1") { try write($0, state) }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func configureResults(_ selection: SharedResultSelection?, for checkpoint: LibraryCheckpoint) throws -> LibraryCheckpoint {
        sqlite3_busy_timeout(db, 0)
        defer { sqlite3_busy_timeout(db, 1500) }
        return try updateCheckpoint(cursor: checkpoint.cursor) { state in
            // A stopped download never prevents withdrawing a prior follow-up grant.
            let onlyRevoking = state.resultSelection?.retaining(selection) == selection
            guard state.complete || (inventory == .results && onlyRevoking),
                  state.protected == true, state.root == checkpoint.root,
                  state.ratingService != nil, state.ratingService == checkpoint.ratingService else {
                throw fault("共享来源已更改，请重新同步图库")
            }
            state.resultSelection = selection?.isEmpty == false ? selection : nil
        }
    }
    #endif

    func configureRatings(_ mode: SharedRatingMode, for checkpoint: LibraryCheckpoint) throws -> LibraryCheckpoint {
        // A settings change should fail promptly if a page commit is in progress.
        sqlite3_busy_timeout(db, 0)
        defer { sqlite3_busy_timeout(db, 1500) }
        return try updateCheckpoint(cursor: checkpoint.cursor) { state in
            guard state.root == checkpoint.root, state.ratingService == checkpoint.ratingService else {
                throw fault("共享来源已更改，请重新核对")
            }
            if state.ratingService == nil {
                // A checkpoint from an older release has no automatic consent.
                guard let saved = try protection(), saved.root == state.root else {
                    throw fault("请先完成一次共享图库同步")
                }
                state.ratingService = saved.service
            }
            state.aiExcluded = checkpoint.aiExcluded
            state.ratingMode = mode
        }
    }

    private func updateCheckpoint(cursor: String, change: (inout LibraryCheckpoint) throws -> Void) throws -> LibraryCheckpoint {
        try execute("BEGIN IMMEDIATE")
        do {
            guard var state = try checkpoint(), state.cursor == cursor else {
                throw fault("图库已更新，请重新核对共享评分")
            }
            try change(&state)
            try statement("UPDATE \(checkpointTable) SET state=? WHERE id=1") { try write($0, state) }
            try execute("COMMIT")
            return state
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    #if LUMA2
    // Keep the server cursor unchanged. The next inventory page owns the
    // actual NAS revision. Never reuse the old location's revision for a
    // download, deletion or worker authorization at the new path.
    func relocate(_ old: String, to new: Shot, verified: [BinMember]) throws {
        guard let state = try checkpoint(), old.hasPrefix(state.root + "/"),
              new.id.hasPrefix(state.root + "/"), state.revoked != true else { throw fault("共享图库已变化") }
        let before = String(old.dropFirst(state.root.count + 1))
        let after = String(new.id.dropFirst(state.root.count + 1))
        try execute("BEGIN IMMEDIATE")
        do {
            let rows = try read("SELECT photo FROM \(photoTable) WHERE location IN (?,?)", Shot.self, binding: [before, after])
            if let prior = rows.first(where: { $0.id == old }) {
                guard rows.count == 1, prior.matches(verified), prior.frameVersion == new.frameVersion else {
                    throw fault("共享索引已有更新，请核对原片")
                }
                try statement("UPDATE \(photoTable) SET photo=?,location=? WHERE location=?") { q in
                    try check(sqlite3_bind_text(q, 2, after, -1, transient) == SQLITE_OK)
                    try check(sqlite3_bind_text(q, 3, before, -1, transient) == SQLITE_OK)
                    try write(q, new)
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
    #endif

    func snapshot(root: String, locations: [String]? = nil) throws -> SharedSnapshot? {
        try execute("BEGIN")
        defer { try? execute("ROLLBACK") }
        guard var state = try checkpoint(), state.root == root else { return nil }
        // A task inspector reads just the requested copies, even in a large library.
        let scope = locations.map { paths in
            paths.isEmpty ? " WHERE 0" : " WHERE location IN (" + paths.map { _ in "?" }.joined(separator: ",") + ")"
        } ?? ""
        let photos = try read("SELECT photo FROM \(photoTable)\(scope) ORDER BY location", Shot.self,
                              binding: locations ?? [])
        let saved = try protection()
        // A protection-only refresh can be newer than the inventory cursor.
        if let saved, saved.root == root {
            state.aiExcluded = saved.pending ? ["."] : saved.page?.folders ?? state.aiExcluded
            #if LUMA2
            if saved.revokedPairing != nil {
                state.revoked = true
                return SharedSnapshot(state: state, photos: [])
            }
            #endif
        }
        let policy = saved?.access(local: [])
        return SharedSnapshot(state: state, photos: policy.map { photos.filter($0.visible) } ?? photos)
    }

    #if LUMA2
    func resultInventory(_ device: LibraryDevice, root: String, flag: StopFlag, locations: [String]? = nil,
                         progress: (Int) -> Void) throws -> SharedSnapshot {
        guard inventory == .results else { throw SharedResultFailure.inventory }
        var pages = 0
        while true {
            try flag.checkpoint()
            let state = try autoreleasepool { try receive(device, root: root, flag: flag) }
            pages += 1
            progress(pages)
            try flag.checkpoint()
            guard state.complete else { continue }
            guard let snapshot = try snapshot(root: root, locations: locations), snapshot.state.cursor == state.cursor else {
                throw SharedResultFailure.inventory
            }
            return snapshot
        }
    }
    #endif

    func receive(_ device: LibraryDevice, root: String, flag: StopFlag? = nil,
                 firstRatingMode: SharedRatingMode? = nil, priorityFolder: String? = nil) throws -> LibraryCheckpoint {
        // Validate components lexically. Foundation can block on a stale SMB
        // mount or change the spelling of an existing, already granted root.
        guard root.hasPrefix("/"), LibraryPage.valid(String(root.dropFirst()))
        else { throw fault("请先设置 NAS 照片来源") }
        try prepare()
        let previous = try checkpoint()
        let current = previous?.root == root ? previous : nil
        let response: [String: Any]
        do {
            if activePolicy == nil { activePolicy = try reconcileProtection(device, root: root, flag: flag) }
            var payload: [String: Any] = ["policy": activePolicy!]
            if let current { payload["cursor"] = current.cursor }
            else if let folder = priorityFolder, folder.hasPrefix(root + "/") {
                let relative = String(folder.dropFirst(root.count + 1))
                if LibraryPage.valid(relative) { payload["priority"] = relative }
            }
            try flag?.checkpoint()
            response = try device.call("library.sync", payload)
            if response["changed"] as? Bool == true {
                activePolicy = nil
                try quarantine(root: root, device: device)
                throw fault("共享保护记录已变更，请重试")
            }
        } catch DeviceFailure.unauthorized {
            try quarantine(root: root, device: device)
            throw DeviceFailure.unauthorized
        }
        guard response["online"] as? Bool == true else { throw fault("NAS 暂不可用，保留上次索引") }
        let page = try decoder.decode(LibraryPage.self, from: JSONSerialization.data(withJSONObject: response))
        guard (page.excluded + page.aiExcluded).allSatisfy({ $0 == "." || LibraryPage.valid($0) }),
              page.reset || current != nil else { throw fault("共享索引范围异常") }
        let aiExcluded = try protection()?.page?.folders ?? page.aiExcluded
        var state = LibraryCheckpoint(root: root, cursor: page.cursor, total: page.count,
            complete: page.complete, lastSync: page.complete ? Date() : current?.lastSync,
            excluded: page.excluded, aiExcluded: aiExcluded, protected: true, ratingService: device.serviceID,
            ratingMode: current?.ratingService == device.serviceID ? current?.ratingMode : firstRatingMode)
        try execute("BEGIN IMMEDIATE")
        do {
            let stored = try checkpoint()
            guard stored?.cursor == previous?.cursor else { throw fault("图库已更新，请重新同步") }
            #if LUMA2
            state.thumbnails = response["thumbnails"] as? Int == 1
            // Reconciliation or a local opt-out can narrow a grant without
            // changing its inventory cursor while this page is in flight.
            if stored?.root == root, stored?.ratingService == device.serviceID {
                state.resultSelection = stored?.resultSelection
            }
            // Only the first completed, explicitly requested shared inventory can
            // take over a matching AI preference. Consume it in this transaction.
            if inventory == .shared, state.complete, let saved = try checkpoint(in: .results),
               saved.root == root, saved.ratingService == device.serviceID, saved.protected == true {
                state.resultSelection = saved.resultSelection
                try execute("DELETE FROM results_checkpoint; DELETE FROM results_photo")
            }
            #endif
            if page.reset { try execute("DELETE FROM \(photoTable)") }
            try statement("DELETE FROM \(photoTable) WHERE location=?") { q in
                for path in page.invalidate {
                    sqlite3_reset(q)
                    try check(sqlite3_bind_text(q, 1, path, -1, transient) == SQLITE_OK)
                    try check(sqlite3_step(q) == SQLITE_DONE)
                }
            }
            try statement("INSERT OR REPLACE INTO \(photoTable)(photo,location) VALUES (?,?)") { q in
                for group in page.groups {
                    sqlite3_reset(q)
                    try check(sqlite3_bind_text(q, 2, group.location, -1, transient) == SQLITE_OK)
                    try write(q, group.photo(root: root))
                }
            }
            try statement("INSERT OR REPLACE INTO \(checkpointTable) VALUES (1,?)") { try write($0, state) }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        if state.complete { activePolicy = nil }
        return state
    }
}

#if LUMA2
// The preview, EXIF and full-size readers often request the same member
// concurrently. Only readers of that exact version wait for one another.
private final class SharedMemberRead {
    private static let lookup = NSLock()
    private static let recent: NSCache<NSString, SharedMemberRead> = {
        let cache = NSCache<NSString, SharedMemberRead>()
        cache.countLimit = 256
        return cache
    }()
    private let lock = NSLock()
    private var digest: Data?

    static func digest(_ url: URL, revision: Int, read: (URL) throws -> Data) throws -> Data {
        func version() throws -> BrowseVersion.Member {
            var info = stat()
            guard lstat(url.path, &info) == 0, let member = BrowseVersion.Member(info) else {
                throw fault("共享原片不可读 · " + url.path)
            }
            return member
        }
        let before = try version()
        // Member includes the device, inode, size, birth, modification and change times.
        let key = "\(revision):\(before.token):\(url.path)" as NSString
        let member = lookup.withLock {
            if let cached = recent.object(forKey: key) { return cached }
            let value = SharedMemberRead()
            recent.setObject(value, forKey: key)
            return value
        }
        return try member.lock.withLock {
            let value = try member.digest ?? read(url)
            guard try version() == before else { throw fault("共享原片已变化 · " + url.path) }
            member.digest = value
            return value
        }
    }
}
#endif

extension Shot {
    // A mounted path can now point at a replacement or an unrelated share.
    // Never display or copy a new file under the snapshot's old rating.
    func validateShared(_ name: String, digest: Data? = nil,
                        read: (URL) throws -> Data = { try streamHash($0) }) throws {
        guard let expected = sharedDigests?[name] else { return }
        func readOriginal() throws -> Data {
            let url = file(path(name))
            #if LUMA2
            if let sharedRevision { return try SharedMemberRead.digest(url, revision: sharedRevision, read: read) }
            #endif
            return try read(url)
        }
        let actual = try digest ?? readOriginal()
        guard actual.base64EncodedString() == expected else {
            throw ImportConflict(message: "共享原片已变化，请重新同步 · " + path(name))
        }
    }
}

#if LUMA2
extension SharedLibrary {
    // Derived data only. No checkpoint/page rewrite or backup of the ratings
    // database on the archive path. No open transaction during file I/O.
    func prepareSamples() throws {
        try execute("CREATE TABLE IF NOT EXISTS file_samples_v1(sha256 TEXT PRIMARY KEY, value BLOB NOT NULL)")
    }

    func sample(for digest: String) throws -> ArchiveSample? {
        try read("SELECT value FROM file_samples_v1 WHERE sha256=?", ArchiveSample.self, binding: [digest]).first
    }

    func samples(for digests: Set<String>) throws -> [String: ArchiveSample] {
        let keys = Array(digests)
        var result = [String: ArchiveSample]()
        for start in stride(from: 0, to: keys.count, by: 512) {
            let chunk = keys[start..<min(start + 512, keys.count)]
            let params = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            try statement("SELECT sha256,value FROM file_samples_v1 WHERE sha256 IN (\(params))") { q in
                for (i, key) in chunk.enumerated() {
                    try check(sqlite3_bind_text(q, Int32(i + 1), key, -1, transient) == SQLITE_OK)
                }
                while true {
                    let step = sqlite3_step(q)
                    if step == SQLITE_DONE { break }
                    try check(step == SQLITE_ROW)
                    guard let key = sqlite3_column_text(q, 0), let blob = sqlite3_column_blob(q, 1) else { continue }
                    let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(q, 1)))
                    result[String(cString: key)] = try decoder.decode(ArchiveSample.self, from: data)
                }
            }
        }
        return result
    }

    func saveSamples(_ samples: [String: ArchiveSample]) throws {
        guard !samples.isEmpty else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            try statement("INSERT OR REPLACE INTO file_samples_v1(value,sha256) VALUES (?,?)") { q in
                for (digest, sample) in samples {
                    sqlite3_reset(q)
                    try check(sqlite3_bind_text(q, 2, digest, -1, transient) == SQLITE_OK)
                    try write(q, sample)
                }
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
#endif
