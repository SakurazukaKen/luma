import AppKit
import SQLite3

struct CatalogPhoto: Equatable {
    let id: Int64
    let name: String
    var rating: Int
    let date: String
}

struct CatalogGroup: Equatable {
    var originals = [CatalogPhoto]()
    var hasStars: Bool { originals.contains { $0.rating > 0 } }

    func main(_ shot: Shot) -> CatalogPhoto? {
        guard let name = shot.photoName else { return nil }
        let matches = originals.filter { $0.name == name }
        return matches.count == 1 ? matches[0] : nil
    }
}

// Keep the master lookup, import candidates and star filters on one catalog
// snapshot. A plug-in readback can be newer than the read-only SQLite scan.
struct CatalogIndex {
    let observed = Date()
    var url: URL?
    var data = [String: CatalogGroup]()
    var ratings = [String: Int]()
    var ids = Set<String>()
    var rows = 0

    mutating func include(_ id: String, _ main: CatalogPhoto) {
        ratings[id] = main.rating
        ids.insert(id)
        rows += data[id]?.originals.count ?? 0
    }
}

struct LocalIndex {
    var photos = [Shot]()
    var warnings = [String]()
    var scannedRoots = Set<String>()
    var incomplete = false
    // Checked source receipts outside the loaded folder rule out "only on
    // this Mac". They grant no access to other folders or their originals.
    var knownSourceIdentities = Set<String>()
    var previousOnly = Set<String>()
    var managedPhotos: [Shot] {
        previousOnly.isEmpty ? photos : photos.filter { !previousOnly.contains($0.id) }
    }
    static let readOnlyNotice = "本机副本的原片只读。若要管理原片，请先在图库设置中添加本地文件夹。"
    var bytes = [String: Int64]()
    var requestedCatalog: URL?
    var catalogIndex = CatalogIndex()
    var catalog: URL? { catalogIndex.url }
    var catalogRows: Int { catalogIndex.rows }
    var catalogData: [String: CatalogGroup] { catalogIndex.data }
    var catalogIDs: Set<String> { catalogIndex.ids }
    var ratings: [String: Int] { catalogIndex.ratings }

    // Short, read-only query. Open the live catalog with its WAL so recent ratings are included.
    static func catalogInfo(_ url: URL) throws -> [String: CatalogGroup] {
        try requireLiveLibrary()
        var db: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(db) }
        guard code == SQLITE_OK else { throw fault("无法读取当前 LrC 目录") }
        sqlite3_busy_timeout(db, 1500)
        let sql = """
            SELECT r.absolutePath,d.pathFromRoot,f.idx_filename,substr(i.captureTime,1,10),ifnull(i.rating,0),i.id_local
            FROM AgLibraryRootFolder r JOIN AgLibraryFolder d ON d.rootFolder=r.id_local
            JOIN AgLibraryFile f ON f.folder=d.id_local JOIN Adobe_images i ON i.rootFile=f.id_local
            WHERE i.masterImage IS NULL
            """
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { throw fault("LrC 目录暂不可读") }
        defer { sqlite3_finalize(q) }
        var grouped = [String: CatalogGroup]()
        func col(_ index: Int32) -> String {
            guard let raw = sqlite3_column_text(q, index) else { return "" }
            return String(cString: raw)
        }
        while true {
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw fault("读取 LrC 星级时发生错误") }
            guard col(0).hasPrefix("/") else { continue }
            let folder = dir(col(0)).appendingPathComponent(col(1), isDirectory: true).standardizedFileURL.path
            let name = col(2)
            guard !name.isEmpty, !name.contains("/") else { continue }
            let id = folder + "/" + (name as NSString).deletingPathExtension.lowercased()
            let stars = sqlite3_column_double(q, 4)
            guard [SQLITE_FLOAT, SQLITE_INTEGER].contains(sqlite3_column_type(q, 4)),
                  let rating = Int(exactly: stars), (0...5).contains(rating),
                  sqlite3_column_type(q, 5) == SQLITE_INTEGER else { throw fault("LrC 主照片数据无效") }
            grouped[id, default: CatalogGroup()].originals.append(
                CatalogPhoto(id: sqlite3_column_int64(q, 5), name: name, rating: rating, date: col(3)))
        }
        return grouped
    }

    static func read(catalog: URL?, roots: [URL], linkedFolders: Set<String> = [],
                     cached: [String: PhotoEvidence] = [:]) -> LocalIndex {
        var result = LocalIndex()
        result.requestedCatalog = catalog
        if let catalog {
            do {
                result.catalogIndex = CatalogIndex(url: catalog, data: try catalogInfo(catalog))
            } catch {
                result.warnings.append(error.localizedDescription)
            }
        } else {
            #if !LUMA2
            result.warnings.append("没有找到 LrC 目录")
            #endif
        }
        var folders = [String: [String]]()
        for url in roots {
            let base = url.standardizedFileURL.resolvingSymlinksInPath()
            guard fm.fileExists(atPath: base.path), base.path != "/", base.path != home.path,
                (try? base.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
            else { result.incomplete = true; continue }
            do {
                let rows = try scan(base.path, progress: { _ in }, cancelled: { false })
                result.scannedRoots.insert(base.path)
                for row in rows {
                    let path = row[0].isEmpty ? base.path : base.path + "/" + row[0]
                    folders[path] = Array(row.dropFirst())
                }
            } catch { result.incomplete = true; result.warnings.append(error.localizedDescription) }
        }
        // Only index catalogued groups outside the user's photo roots.
        let extras = Set(result.catalogData.keys.map { ($0 as NSString).deletingLastPathComponent }).union(linkedFolders)
        let scanned = Set(folders.keys)
        for folder in extras where folders[folder] == nil && !folder.hasPrefix("/Volumes/") {
            guard let names = try? fm.contentsOfDirectory(atPath: folder) else { continue }
            folders[folder] = TransferReceipt.visible(names, in: folder, markers: Set(names.filter { $0.hasPrefix(".luma-transfer-") }))
        }
        for (folder, files) in folders {
            let fallback = folder.split(separator: "/").reversed().compactMap { canonicalDate(String($0)) }.first
            for var s in assemble([[""] + files], root: folder) {
                let meta = result.catalogData[s.id]?.main(s)
                guard scanned.contains(folder) || meta != nil || linkedFolders.contains(folder) else { continue }
                var valid = true
                var size: Int64 = 0
                #if LUMA2
                var members = [String: BrowseVersion.Member]()
                #endif
                for name in s.files {
                    var st = stat()
                    if lstat(s.path(name), &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG {
                        valid = false
                        break
                    }
                    size += st.st_size
                    #if LUMA2
                    members[name] = BrowseVersion.Member(st)
                    #endif
                }
                guard valid else { result.incomplete = true; continue }
                #if LUMA2
                s = s.browsed(cached[s.id]) { members[$0] }
                #endif
                let marker = dir(folder).appendingPathComponent(TransferReceipt.name(s.stem), isDirectory: false)
                s.inheritedAIExclusion = (try? TransferReceipt.read(marker))?.aiExcluded
                if let meta { result.catalogIndex.include(s.id, meta) }
                let date = meta.flatMap { canonicalDate($0.date) } ?? fallback
                s.date = date.map { String($0.dropFirst(2)).replacingOccurrences(of: "-", with: "") } ?? "其他"
                result.photos.append(s)
                result.bytes[s.id] = size
            }
        }
        result.sortPhotos()
        return result
    }

    mutating func sortPhotos() {
        photos.sort { a, b in
            if a.date != b.date { return a.date > b.date }
            if a.stem != b.stem { return a.stem < b.stem }
            return a.id < b.id
        }
    }
}

extension Browser {
    var combinesCopies: Bool {
        #if LUMA2
        return unified || showsSourceSidebar || (onMac && root.isEmpty)
        #else
        return unified
        #endif
    }
    var scopeDates: [String] { unified ? combined.dates : onMac ? macDates : dates }
    var scopeDays: [String: [Shot]] {
        #if LUMA2
        if showsSourceSidebar {
            guard let loadedSource, loadedSource.folder.isDayLevel else { return macDays }
            var days = macDays
            days[loadedSource.folder.cullingDay] = combined.folderPhotos
            return days
        }
        #endif
        return unified ? combined.days : onMac ? macDays : byDate
    }
    var scopePhotos: [Shot] {
        #if LUMA2
        if showsSourceSidebar, let day { return macDays[day] ?? [] }
        if showsSourceSidebar, let loadedSource {
            return loadedSource.localPreview ? loadedSource.folder.photos : combined.folderPhotos
        }
        #endif
        return unified ? combined.photos : onMac ? mac.photos : library
    }
    var selectionPhotos: [Shot] {
        #if LUMA2
        if !folderPath.isEmpty {
            return scopePhotos.filter { folderTree.locations.contains($0, in: folderPath) }
        }
        #endif
        guard let day else { return scopePhotos }
        let photos = scopeDays[day] ?? []
        guard unified else { return photos }
        // The date selects identities. LrC, the NAS and the Mac import
        // directory can assign a different date to the same original.
        var seen = Set<String>()
        var related = [Shot]()
        for shot in photos {
            let id = db.identity(shot)
            guard seen.insert(id).inserted else { continue }
            for copy in combined.copies(id) {
                #if LUMA2
                if copy.cullingDay != day { related.append(copy) }
                #else
                if copy.date != day { related.append(copy) }
                #endif
            }
        }
        return related.isEmpty ? photos : photos + related
    }
    var scopeRated: Int { resultCounts.choices?.rated ?? (unified ? combined.rated : onMac ? macRated : countRated) }
    var scopeUnrated: Int {
        let eligible = resultCounts.choices?.members.count ?? (unified ? combined.eligible : onMac ? macEligibleCount : eligibleCount)
        return eligible - scopeRated
    }
    var lastKey: String { unified && sharedCheckpoint == nil ? "allLast" : onMac ? "macLast" : "last." + hashName(root) }
    var dayKey: String { unified && sharedCheckpoint == nil ? "allDay" : onMac ? "macDay" : "day." + hashName(root) }
    func switchLibrary(_ local: Bool, filter choice: Filter = .all) {
        #if LUMA2
        folderPath = ""
        if local { stopSourceNavigation() }
        if !local && singlePhoto {
            guard copying == nil, sharedSync == nil, !transfers.busy else { toast("请等待传输或同步完成"); return }
            if LibrarySettings.resumeFolder() {
                applySettings(opening: true)
                return
            }
        }
        if !local && sourceFolder != nil {
            closeWorkspace(forSelection: true)
            side = true
            if !onMac && !unified {
                if loadedSource == nil && scanning == nil { openInitialDate() }
                needsDisplay = true
                return
            }
        }
        #endif
        if !local && root.isEmpty { settings(); return }
        stopSlide()
        let changing = unified || local != onMac
        unified = false
        prefs.set(false, forKey: "unified")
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
        #if LUMA2
        if !local && loadedSource == nil && scanning == nil { openInitialDate() }
        #endif
    }

    func loadMac(refresh: Bool = false, catalog: URL? = Lightroom.selectedCatalog(), roots: [URL]? = nil,
                 reviewCatalog: Bool = false, completion: (() -> Void)? = nil) {
        #if LUMA_PREVIEW
        completion?()
        #else
        catalogSync.cancel()
        let generation = UUID()
        macGeneration = generation
        macLoading = true
        needsDisplay = true
        #if LUMA2
        let settings = LibrarySettings()
        localThumbnails?.stop()
        localThumbnails = nil
        let includePrevious = roots == nil && !singlePhoto && root == settings.source
        let roots = roots ?? Set(settings.localRoots).map(dir)
        // Old transfer links remain evidence, never a grant to rescan a removed directory.
        let links = Set<String>()
        #else
        let roots = roots ?? Set([target.path] + LibrarySettings().folders).map(dir)
        let links = Set(db.locations.values.map { ($0 as NSString).deletingLastPathComponent })
        #endif
        let cached = db.identities.cached
        let jobs = transfers.jobs
        DispatchQueue.global(qos: .userInitiated).async {
            var index = LocalIndex.read(catalog: catalog, roots: roots, linkedFolders: links, cached: cached)
            let receipts = photoReceipts(jobs)
            #if LUMA2
            let previous: PreviousCopies
            if includePrevious, let target = settings.previousTarget() {
                previous = index.includePreviousCopies(directory: self.db.directory, root: settings.source, target: target)
            } else { previous = PreviousCopies() }
            if reviewCatalog {
                let masters = index.catalogIDs
                index.photos = index.photos.map { photo in
                    guard masters.contains(photo.id) else { return photo }
                    return (try? photo.identifiedForAction()) ?? photo
                }
            }
            #else
            index.photos = index.photos.map { s in
                autoreleasepool { s.identified(refresh ? nil : cached[s.id], checkGroup: true) }
            }
            #endif
            index.photos = RecycledCopies(directory: self.db.directory).visible(index.photos, replacements: receipts)
            let result = index
            let groups = Dictionary(grouping: result.photos, by: \.date)
            DispatchQueue.main.async { [self] in
                guard generation == macGeneration else { return }
                let keep = current?.id ?? prefs.string(forKey: "macLast")
                macLoading = false
                if refresh && result.warnings.isEmpty { pipe.reset("") }
                do { try db.index(result.photos, receipts: receipts) } catch { alert("身份索引未保存", error.localizedDescription); return }
                #if LUMA2
                db.identities.installPreviousCopies(previous, source: library, local: result.photos)
                if scanning == nil { pollProtection() }
                #endif
                db.catalogStars = result.ratings
                mac = result
                macDays = groups
                macDates = groups.keys.sorted(by: >)
                db.present = Set(mac.photos.map(\.id))
                recount()
                scheduleSemanticAnalysis()
                refreshBackupStates()
                countCopied = mac.photos.count
                if onMac || combinesCopies {
                    #if LUMA2
                    if firstOpen && root.isEmpty && onMac {
                        firstOpen = false
                        if day == nil { openingPosition = BrowsePosition(lastKey: lastKey) }
                    }
                    #endif
                    if let day, scopeDays[day] == nil { self.day = nil }
                    rebuild(keep, at: self.index, preserveView: true)
                } else if filter.usesBackupState { rebuild(current?.id) }
                #if LUMA2
                reconcileCopies()
                cacheLocalThumbnails()
                #endif
                if !result.warnings.isEmpty { toast(result.warnings.first!) }
                needsDisplay = true
                completion?()
            }
        }
        #endif
    }
}
