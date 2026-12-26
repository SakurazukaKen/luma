import AppKit
import CryptoKit
import SQLite3

let rawTypes: Set<String> = [
    "arw", "raf", "cr2", "cr3", "nef", "nrw", "dng", "orf", "rw2", "srw", "pef", "rwl", "3fr",
]
let otherTypes: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "avif"]
func hashName(_ s: String) -> String {
    SHA256.hash(data: Data(s.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
}
func indexURL(_ root: String) -> URL { support.appendingPathComponent(hashName(root) + ".json") }
func dir(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }
func file(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: false) }
func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }
func fault(_ s: String) -> NSError { NSError(domain: "Luma", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }

struct Shot: Codable, Equatable {
    let folder: String
    let stem: String
    let files: [String]
    let raw: String?
    let jpg: String?
    let id: String
    let format: String
    var date: String
    var evidence: PhotoEvidence?
    var sharedRevision: Int?
    var inheritedAIExclusion: Bool?
    var sharedDigests: [String: String]?
    var unidentified: Bool?
    #if LUMA2
    var browseVersion: BrowseVersion?
    #endif
    var paired: Bool { raw != nil && jpg != nil }
    var main: String { raw ?? jpg ?? files[0] }
    func path(_ name: String) -> String { folder + "/" + name }
}
typealias Snapshot = [[String]]
func assemble(_ rows: Snapshot, root: String) -> [Shot] {
    var result = [Shot]()
    for row in rows.sorted(by: { ($0.first ?? "") > ($1.first ?? "") }) {
        guard let rel = row.first else { continue }
        let folder = root + (rel.isEmpty ? "" : "/" + rel)
        if isRecyclePath(folder) { continue }
        let date = String(rel.split(separator: "/").first ?? "根目录")
        var groups = [String: [String]]()
        for f in row.dropFirst() {
            let e = ext(f)
            if rawTypes.contains(e) || otherTypes.contains(e) || e == "xmp" || e == "acr" {
                groups[(f as NSString).deletingPathExtension.lowercased(), default: []].append(f)
            }
        }
        for key in groups.keys.sorted() {
            let files = groups[key]!.sorted()
            let raw = files.first { rawTypes.contains(ext($0)) }
            let jpg = files.first { ["jpg", "jpeg"].contains(ext($0)) }
            guard let first = raw ?? jpg ?? files.first(where: { otherTypes.contains(ext($0)) }) else { continue }
            let stem = (first as NSString).deletingPathExtension
            let format = files.map { ext($0).uppercased() }.filter { !["XMP", "ACR"].contains($0) }.joined(
                separator: " + ")
            result.append(
                Shot(
                    folder: folder, stem: stem, files: files, raw: raw, jpg: jpg, id: folder + "/" + key,
                    format: format, date: date))
        }
    }
    return result
}

// readdir supplies the file type on macOS SMB. Avoid stat calls per image.
func photoFolderContents(_ path: String, pinned: Bool = false, videos: Bool = false, cancelled: () -> Bool) throws
    -> (folders: [String], files: [String]) {
    let d: UnsafeMutablePointer<DIR>
    if pinned {
        let fd = open(safeParentPath(path), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw fault("无法打开照片文件夹") }
        guard let opened = fdopendir(fd) else { close(fd); throw fault("无法读取照片文件夹") }
        d = opened
    } else {
        guard let opened = opendir(path) else { throw fault("无法打开 \(path) · \(String(cString:strerror(errno)))") }
        d = opened
    }
    var files = [String]()
    var dirs = [String]()
    var markers = Set<String>()
    defer { closedir(d) }
    while true {
        if cancelled() { throw fault("已停止扫描") }
        errno = 0
        guard let ent = readdir(d) else {
            if errno != 0 { throw fault("目录读取中断 · " + path) }
            break
        }
        let name = withUnsafePointer(to: &ent.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
        }
        if name.hasPrefix(".luma-transfer-") { markers.insert(name) }
        if name.hasPrefix(".") { continue }
        var kind = Int32(ent.pointee.d_type)
        if kind == DT_UNKNOWN {
            var st = stat()
            if lstat(path + "/" + name, &st) != 0 { throw fault("无法读取 " + name) }
            kind = Int32((st.st_mode & S_IFMT) >> 12)
        }
        if kind == DT_DIR && name.lowercased() != "#recycle" { dirs.append(name) }
        if kind == DT_REG {
            let e = ext(name)
            if rawTypes.contains(e) || otherTypes.contains(e) || ["xmp", "acr"].contains(e) ||
                (videos && (VideoArchive.formats.contains(e) || VideoArchive.companions.contains(e))) {
                files.append(name)
            }
        }
    }
    files = TransferReceipt.visible(files, in: path, markers: markers)
    return (dirs.sorted(by: >), files)
}

func scan(_ root: String, videos: Bool = false, excluding: Set<String> = [], pinned: Bool = false, progress: (String) -> Void, cancelled: () -> Bool) throws -> Snapshot {
    var rows = Snapshot()
    func visit(_ rel: String) throws {
        if cancelled() { throw fault("已停止扫描") }
        let path = root + (rel.isEmpty ? "" : "/" + rel)
        if isRecyclePath(path) || excluding.contains(path) { return }
        progress(rel)
        let (dirs, files) = try photoFolderContents(path, pinned: pinned, videos: videos, cancelled: cancelled)
        if !files.isEmpty { rows.append([rel] + files) }
        for s in dirs { try visit(rel.isEmpty ? s : rel + "/" + s) }
    }
    try visit("")
    return rows
}

final class Ratings {
    private(set) var db: OpaquePointer?
    private(set) var identities: PhotoIdentities!
    private(set) var colorSearch: ColorSearch!
    var legacy = LegacyReport(snapshot: Data(), matches: [:])
    let url: URL
    let directory: URL
    var legacyLoaded = false
    var stars = [String: Int]() { didSet { legacyLoaded = false } }
    var backupState = [String: Filter]()
    var copies = [String: Int]()
    var locations = [String: String]()
    var catalogStars = [String: Int]()
    var present = Set<String>()
    func value(_ shot: Shot) -> Int { rating(shot).stars }
    func onDisk(_ shot: Shot) -> Bool { RatingSnapshot(self).onDisk(shot) }
    func link(_ remote: String, _ local: String) throws {
        var q: OpaquePointer?
        guard
            sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO locations(remote,local) VALUES(?,?)", -1, &q, nil)
                == SQLITE_OK
        else { throw error() }
        defer { sqlite3_finalize(q) }
        sqlite3_bind_text(q, 1, remote, -1, transient)
        sqlite3_bind_text(q, 2, local, -1, transient)
        guard sqlite3_step(q) == SQLITE_DONE else { throw error() }
        locations[remote] = local
        present.insert(local)
    }
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    init(_ url: URL) throws {
        self.url = url
        directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw fault("无法打开评分库") }
        sqlite3_busy_timeout(db, 1500)
        guard
            sqlite3_exec(
                db,
                "PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS locations(remote TEXT PRIMARY KEY,local TEXT); CREATE TABLE IF NOT EXISTS rating(id TEXT PRIMARY KEY,stars INTEGER DEFAULT 0, copied INTEGER DEFAULT 0);",
                nil, nil, nil) == SQLITE_OK
        else { throw error() }
        identities = try PhotoIdentities(db!, url: url)
        try preparePeople()
        try preparePhotoSets()
        colorSearch = ColorSearch(url)
        try prepareViews()
        try preparePoses()
        var links: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT remote,local FROM locations", -1, &links, nil) == SQLITE_OK else {
            throw error()
        }
        defer { sqlite3_finalize(links) }
        while sqlite3_step(links) == SQLITE_ROW {
            locations[String(cString: sqlite3_column_text(links, 0))] = String(
                cString: sqlite3_column_text(links, 1))
        }
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id,stars,copied FROM rating", -1, &q, nil) == SQLITE_OK else {
            throw error()
        }
        defer { sqlite3_finalize(q) }
        while sqlite3_step(q) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(q, 0))
            stars[id] = Int(sqlite3_column_int(q, 1))
            copies[id] = Int(sqlite3_column_int(q, 2))
        }
    }
    func error() -> NSError { fault(String(cString: sqlite3_errmsg(db))) }
    func set(_ id: String, _ value: Int, export: Bool = false) throws {
        var q: OpaquePointer?
        let col = export ? "copied" : "stars"
        guard
            sqlite3_prepare_v2(
                db,
                "INSERT INTO rating(id,\(col)) VALUES (?,?) ON CONFLICT(id) DO UPDATE SET \(col)=excluded.\(col)",
                -1, &q, nil) == SQLITE_OK
        else { throw error() }
        defer { sqlite3_finalize(q) }
        sqlite3_bind_text(q, 1, id, -1, transient)
        sqlite3_bind_int(q, 2, Int32(value))
        guard sqlite3_step(q) == SQLITE_DONE else { throw error() }
        if export { copies[id] = value } else { stars[id] = value }
    }
    deinit { sqlite3_close(db) }
}
final class StopFlag {
    private let lock = NSLock()
    private var paused = false
    // Set before dispatch. Never block an owner queue or UI callback.
    var pausedByTask: (() -> Bool)?
    var isPaused: Bool { lock.withLock { paused } || pausedByTask?() == true }
    func togglePause() { lock.withLock { paused.toggle() } }
    func checkpoint() throws {
        while isPaused && !value { Thread.sleep(forTimeInterval: 0.1) }
        if value { throw fault("已停止，已核验的照片可在重试时复用") }
    }
    private var stopped = false
    func stop() { lock.withLock { stopped = true } }
    var value: Bool { lock.withLock { stopped } }
}

extension Ratings {

    static func backupLegacy(from source: URL, to directory: URL) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(source.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_exec(handle, "SELECT id,stars,copied FROM rating LIMIT 0; SELECT remote,local FROM locations LIMIT 0", nil, nil, nil) == SQLITE_OK
        else { throw fault("无法读取旧评分库及位置关联") }
        try writeBackup(handle, to: directory)
    }

    static func writeBackup(_ db: OpaquePointer?, to directory: URL) throws {
        let stage = directory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let snapshot = stage.appendingPathComponent("ratings.sqlite")
        // VACUUM INTO includes committed WAL pages across both tables in one snapshot.
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "VACUUM INTO ?", -1, &statement, nil) == SQLITE_OK else { throw fault(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, snapshot.path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_DONE else { throw fault(String(cString: sqlite3_errmsg(db))) }
        let digest = SHA256.hash(data: try Data(contentsOf: snapshot))
        try Data(digest).write(to: stage.appendingPathComponent("sha256"))
        try fm.moveItem(at: stage, to: directory)
    }
}
