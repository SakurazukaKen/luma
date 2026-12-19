import AppKit
import SQLite3

struct LocalIndex {
    var photos = [Shot]()
    var ratings = [String: Int]()
    var warnings = [String]()
    var bytes = [String: Int64]()
    var catalog: URL?
    var catalogRows = 0
    var catalogIDs = Set<String>()

    // Short, read-only query. Open the live catalog with its WAL so recent ratings are included.
    static func catalogInfo(_ url: URL) throws -> [String: (rating: Int, date: String, files: Set<String>)] {
        var db: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        guard code == SQLITE_OK else { throw fault("无法读取当前 LrC 目录") }
        sqlite3_busy_timeout(db, 1500)
        let sql = """
            SELECT r.absolutePath,d.pathFromRoot,f.idx_filename,substr(i.captureTime,1,10),ifnull(i.rating,0)
            FROM AgLibraryRootFolder r JOIN AgLibraryFolder d ON d.rootFolder=r.id_local
            JOIN AgLibraryFile f ON f.folder=d.id_local JOIN Adobe_images i ON i.rootFile=f.id_local
            """
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { throw fault("LrC 目录暂不可读") }
        defer { sqlite3_finalize(q) }
        var grouped = [String: (rating: Int, date: String, files: Set<String>)]()
        func col(_ index: Int32) -> String {
            guard let raw = sqlite3_column_text(q, index) else { return "" }
            return String(cString: raw)
        }
        while true {
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw fault("读取 LrC 星级时发生错误") }
            let folder = dir(col(0)).appendingPathComponent(col(1), isDirectory: true).standardizedFileURL.path
            let name = col(2)
            guard !name.isEmpty, !name.contains("/"), !folder.hasPrefix("/Volumes/") else { continue }
            let id = folder + "/" + (name as NSString).deletingPathExtension.lowercased()
            var record = grouped[id] ?? (0, col(3), Set<String>())
            record.rating = max(record.rating, min(5, Int(sqlite3_column_int(q, 4))))
            record.files.insert(name.lowercased())
            grouped[id] = record
        }
        return grouped
    }

    static func read(catalog: URL?, roots: [URL], linkedFolders: Set<String> = []) -> LocalIndex {
        var result = LocalIndex()
        result.catalog = catalog
        var catalogData = [String: (rating: Int, date: String, files: Set<String>)]()
        if let catalog {
            do { catalogData = try catalogInfo(catalog) } catch {
                result.warnings.append(error.localizedDescription)
            }
        } else {
            result.warnings.append("没有找到 LrC 目录")
        }
        var folders = [String: [String]]()
        for url in roots {
            let base = url.standardizedFileURL.resolvingSymlinksInPath()
            guard fm.fileExists(atPath: base.path), base.path != "/", base.path != home.path,
                (try? base.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
            else { continue }
            do {
                let rows = try scan(base.path, progress: { _ in }, cancelled: { false })
                for row in rows {
                    let path = row[0].isEmpty ? base.path : base.path + "/" + row[0]
                    folders[path] = Array(row.dropFirst())
                }
            } catch { result.warnings.append(error.localizedDescription) }
        }
        // Only index catalogued groups outside the user's photo roots.
        let extras = Set(catalogData.keys.map { ($0 as NSString).deletingLastPathComponent }).union(linkedFolders)
        let scanned = Set(folders.keys)
        for folder in extras where folders[folder] == nil && !folder.hasPrefix("/Volumes/") {
            guard let names = try? fm.contentsOfDirectory(atPath: folder) else { continue }
            folders[folder] = names.filter { !$0.hasPrefix(".") }
        }
        for (folder, files) in folders {
            let fallback = folder.split(separator: "/").reversed().compactMap { canonicalDate(String($0)) }.first
            for var s in assemble([[""] + files], root: folder) {
                let meta = catalogData[s.id]
                guard scanned.contains(folder) || meta != nil || linkedFolders.contains(folder) else { continue }
                var valid = true
                var size: Int64 = 0
                for name in s.files {
                    var st = stat()
                    if lstat(s.path(name), &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG {
                        valid = false
                        break
                    }
                    size += st.st_size
                }
                guard valid else { continue }
                if let meta, s.files.contains(where: { meta.files.contains($0.lowercased()) }) {
                    result.ratings[s.id] = meta.rating
                    result.catalogIDs.insert(s.id)
                    result.catalogRows += meta.files.count
                }
                let date = meta.flatMap { canonicalDate($0.date) } ?? fallback
                s.date = date.map { String($0.dropFirst(2)).replacingOccurrences(of: "-", with: "") } ?? "其他"
                result.photos.append(s)
                result.bytes[s.id] = size
            }
        }
        result.photos.sort { a, b in
            if a.date != b.date { return a.date > b.date }
            if a.stem != b.stem { return a.stem < b.stem }
            return a.id < b.id
        }
        return result
    }
}

extension Browser {
    var scopeDates: [String] { onMac ? macDates : dates }
    var scopeDays: [String: [Shot]] { onMac ? macDays : byDate }
    var scopePhotos: [Shot] { onMac ? mac.photos : library }
    var scopeRated: Int { onMac ? macRated : countRated }
    var lastKey: String { onMac ? "macLast" : "last." + hashName(root) }
    var dayKey: String { onMac ? "macDay" : "day." + hashName(root) }
    func switchLibrary(_ local: Bool, filter choice: Filter = .all) {
        if !local && root.isEmpty { settings(); return }
        stopSlide()
        let changing = local != onMac
        if changing {
            history.removeAll()
            cancelWarm()
        }
        onMac = local
        pipe.source = local ? "" : root
        prefs.set(local, forKey: "onMac")
        filter = choice
        day = nil
        query = ""
        sideY = 0
        folded.removeAll()
        if changing && !local, let lastDay=prefs.string(forKey:dayKey),byDate[lastDay] != nil {
            day=lastDay
        } else {
            prefs.removeObject(forKey:dayKey)
        }
        rebuild(changing ? prefs.string(forKey: lastKey) : nil)
        if local { loadMac() }
    }

    func loadMac() {
        let generation = UUID()
        macGeneration = generation
        macLoading = true
        needsDisplay = true
        let catalog = Lightroom.active
        let roots = Set([target.path] + LibrarySettings().folders).map(dir)
        let links = Set(db.locations.values.map { ($0 as NSString).deletingLastPathComponent })
        DispatchQueue.global(qos: .userInitiated).async {
            let result = LocalIndex.read(catalog: catalog, roots: roots, linkedFolders: links)
            let groups = Dictionary(grouping: result.photos, by: \.date)
            DispatchQueue.main.async { [self] in
                guard generation == macGeneration else { return }
                let keep = current?.id ?? prefs.string(forKey: "macLast")
                macLoading = false
                mac = result
                macDays = groups
                macDates = groups.keys.sorted(by: >)
                db.catalogStars = result.ratings
                macRated = mac.photos.reduce(0) { $0 + (db.value($1) > 0 ? 1 : 0) }
                lrZeroCount = mac.photos.filter { Filter.lrZero.accepts($0, db) }.count
                db.present = Set(mac.photos.map(\.id))
                countCopied = mac.photos.count
                if onMac {
                    if let day, groups[day] == nil { self.day = nil }
                    rebuild(keep)
                }
                if !result.warnings.isEmpty { toast(result.warnings.first!) }
                needsDisplay = true
            }
        }
    }
}
