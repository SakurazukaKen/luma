import AppKit
import CryptoKit
import SQLite3

let fm = FileManager.default
let prefs = UserDefaults.standard
let defaultRoot = "/Volumes/media/photos"
let home = fm.homeDirectoryForCurrentUser
let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(
    "Luma", isDirectory: true)
let cacheBase = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(
    "local.sakura.Luma", isDirectory: true)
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

struct Shot {
    let folder: String
    let stem: String
    let files: [String]
    let raw: String?
    let jpg: String?
    let id: String
    let format: String
    var date: String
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
func scan(_ root: String, progress: (String) -> Void, cancelled: () -> Bool) throws -> Snapshot {
    var rows = Snapshot()
    func visit(_ rel: String) throws {
        if cancelled() { throw fault("已停止扫描") }
        let path = root + (rel.isEmpty ? "" : "/" + rel)
        progress(rel)
        guard let d = opendir(path) else { throw fault("无法打开 \(path) · \(String(cString:strerror(errno)))") }
        var files = [String]()
        var dirs = [String]()
        defer { closedir(d) }
        while true {
            errno = 0
            guard let ent = readdir(d) else {
                if errno != 0 { throw fault("目录读取中断 · " + path) }
                break
            }
            let name = withUnsafePointer(to: &ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 1024) { String(cString: $0) }
            }
            if name.hasPrefix(".") { continue }
            var kind = Int32(ent.pointee.d_type)
            if kind == DT_UNKNOWN {
                var st = stat()
                if lstat(path + "/" + name, &st) != 0 { throw fault("无法读取 " + name) }
                kind = Int32((st.st_mode & S_IFMT) >> 12)
            }
            if kind == DT_DIR { dirs.append(name) }
            if kind == DT_REG {
                let e = ext(name)
                if rawTypes.contains(e) || otherTypes.contains(e) || ["xmp", "acr"].contains(e) {
                    files.append(name)
                }
            }
        }
        if !files.isEmpty { rows.append([rel] + files) }
        for s in dirs.sorted(by: >) { try visit(rel.isEmpty ? s : rel + "/" + s) }
    }
    try visit("")
    return rows
}

final class Ratings {
    private var db: OpaquePointer?
    var stars = [String: Int]()
    var copies = [String: Int]()
    var locations = [String: String]()
    var catalogStars = [String: Int]()
    var present = Set<String>()
    func value(_ shot: Shot) -> Int {
        stars[shot.id] ?? catalogStars[shot.id] ?? 0
    }
    func onDisk(_ shot: Shot) -> Bool {
        present.contains(shot.id) || (locations[shot.id].map { present.contains($0) } ?? false)
    }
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
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw fault("无法打开评分库") }
        sqlite3_busy_timeout(db, 1500)
        guard
            sqlite3_exec(
                db,
                "PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS locations(remote TEXT PRIMARY KEY,local TEXT); CREATE TABLE IF NOT EXISTS rating(id TEXT PRIMARY KEY,stars INTEGER DEFAULT 0, copied INTEGER DEFAULT 0);",
                nil, nil, nil) == SQLITE_OK
        else { throw error() }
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
    private func error() -> NSError { fault(String(cString: sqlite3_errmsg(db))) }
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
    private var stopped = false
    func stop() { lock.withLock { stopped = true } }
    var value: Bool { lock.withLock { stopped } }
}
