#if LUMA2
import AppKit

// The empty path is the synthetic "all" node. Every other key is an
// absolute physical directory, including the selected library roots.
struct FolderTree {
    private(set) var parents = [String: String]()
    private var progress = [String: DateProgress]()
    private(set) var children = [String: [String]]()
    private var outline = [DateRow]()
    private var collapsed = Set<String>()

    init(roots: Set<String> = [], folders: Set<String> = []) {
        var known = Set<String>()
        for folder in roots.union(folders) where !folder.isEmpty {
            var path = folder
            let base = roots.filter { folder == $0 || folder.hasPrefix($0 + "/") }
                .min { $0.count < $1.count } ?? folder
            while known.insert(path).inserted {
                let parent = path == base ? "" : (path as NSString).deletingLastPathComponent
                parents[path] = parent
                children[parent, default: []].append(path)
                if parent.isEmpty { break }
                path = parent
            }
        }
        for path in children.keys { children[path]?.sort(by: >) }
    }

    mutating func include(_ shot: Shot, id: String, stars: Int) {
        var path = shot.folder
        while true {
            progress[path, default: DateProgress()].include(id, stars: stars)
            guard let parent = parents[path] else { break }
            path = parent
        }
    }

    mutating func update(_ copies: [Shot], id: String, rated: Bool) {
        for shot in copies {
            var path = shot.folder
            while true {
                progress[path]?.update(id, rated: rated)
                guard let parent = parents[path] else { break }
                path = parent
            }
        }
    }

    func label(_ path: String) -> String { progress[path]?.label ?? "0 / 0" }

    mutating func rows(folded: Set<String>) -> [DateRow] {
        if collapsed == folded && !outline.isEmpty { return outline }
        var rows = [DateRow]()
        func append(_ path: String, depth: Int) {
            let name = path.isEmpty ? "全部" : (path as NSString).lastPathComponent
            rows.append(DateRow(path: path, title: name, count: nil, depth: depth, folder: true))
            if !folded.contains(path) {
                for child in children[path] ?? [] { append(child, depth: depth + 1) }
            }
        }
        append("", depth: 0)
        collapsed = folded
        outline = rows
        return rows
    }
}

// Retain only copies that passed the committed query. A path change
// projects the ranked identities locally, without re-encoding the query.
struct FolderMatches {
    private let result: SearchScope.Results
    private var alternatives = [String: [Shot]]()
    private(set) var counts = [String: Int]()

    init(_ browser: Browser, _ global: SearchScope.Results) {
        result = global
        for hit in global.photos {
            let copies = browser.combined.copies(browser.db.identity(hit))
            var paths = Set<String>()
            for copy in copies where copy.id == hit.id || global.qualifyingPaths.contains(copy.id) {
                if copy.id != hit.id { alternatives[hit.id, default: []].append(copy) }
                var path = copy.folder
                while paths.insert(path).inserted {
                    counts[path, default: 0] += 1
                    guard let parent = browser.folderTree.parents[path] else { break }
                    path = parent
                }
            }
        }
    }

    func localCopy(of hit: Shot, in path: String, scope: SearchScope) -> Shot? {
        alternatives[hit.id]?.first { copy in
            (path.isEmpty || copy.folder == path || copy.folder.hasPrefix(path + "/")) &&
                copy.frameVersion == hit.frameVersion && scope.available(copy)
        }
    }

    func selection(_ path: String, scope: SearchScope) -> SearchScope.Results {
        guard !path.isEmpty else { return result }
        var subset = result
        let prefix = path + "/"
        func inside(_ shot: Shot) -> Bool { shot.folder == path || shot.folder.hasPrefix(prefix) }
        subset.photos = []
        subset.selected = nil
        subset.counts.offline = 0
        subset.counts.migratable = 0
        for (i, hit) in result.photos.enumerated() {
            guard let shot = inside(hit) ? hit : alternatives[hit.id]?.first(where: inside) else { continue }
            if result.selected == i { subset.selected = subset.photos.count }
            if !scope.available(shot) { subset.counts.offline += 1 }
            else if scope.migratable(shot) { subset.counts.migratable += 1 }
            subset.photos.append(shot)
        }
        return subset
    }
}

extension Browser {
    var indexCoverage: String? {
        var parts = [String]()
        func progress(_ title: String, _ count: Int, _ total: Int) -> String {
            let percentage = total > 0 ? "（\(min(100, Int(100 * Double(count) / Double(total))))%）" : ""
            return "\(title) \(count) / \(total)" + percentage
        }
        if let detail = peopleFilter?.detail, !detail.isEmpty { parts.append(detail) }
        if let state = sharedCheckpoint, !state.complete {
            parts.append(progress("共享索引", library.count, state.total))
        }
        if mac.incomplete || macLoading { parts.append("本机索引未完成") }
        if !root.isEmpty && sharedCheckpoint == nil && indexedFolders == nil && !singlePhoto && (sourceFolder != nil || !online) {
            parts.append("仅已加载范围")
        }
        if resultCounts.localSearch { parts.append("离线检索") }
        if semanticQuery != nil && (resultCounts.localSearch || resultCounts.coverage < resultCounts.eligible) {
            parts.append(progress("语义索引", resultCounts.coverage, resultCounts.eligible))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var incompleteSearch: String? {
        guard !query.isEmpty, !searching, list.isEmpty else { return nil }
        if let issue = peopleFilter?.issue { return issue }
        if let issue = resultCounts.semanticIssue { return issue }
        if resultCounts.localSearch, resultCounts.coverage == resultCounts.eligible,
           sharedCheckpoint?.complete == true, !mac.incomplete, !macLoading { return nil }
        guard let indexCoverage else { return nil }
        return "暂无匹配结果 · 索引未完成 · " + indexCoverage
    }

    func folderLabel(_ path: String) -> String {
        if query.isEmpty {
            let value = folderTree.label(path)
            if indexCoverage != nil && (path.isEmpty || path == root || path.hasPrefix(root + "/")) {
                return value == "0 / 0" ? "…" : value + "⁺"
            }
            return value
        }
        guard !searching, resultCounts.semanticIssue == nil, let folderMatches else { return "…" }
        let count = folderMatches.counts[path] ?? 0
        return count == 0 && indexCoverage != nil ? "…" : String(count)
    }

    func updateFolderTree() {
        var roots = mac.scannedRoots
        var paths = Set(combined.local.photos.map(\.folder))
        paths.formUnion(combined.source.photos.map(\.folder))
        if !root.isEmpty && !singlePhoto {
            roots.insert(root)
            if let indexedFolders {
                paths.formUnion(indexedFolders)
            } else {
                for row in sourceSidebar.sections.values.joined() where row.folder && !row.path.isEmpty {
                    paths.insert(root + "/" + row.path)
                }
            }
        }
        folderTree = FolderTree(roots: roots, folders: paths)
        let ratings = RatingSnapshot(db)
        for index in [combined.local, combined.source] {
            for shot in index.photos {
                folderTree.include(shot, id: ratings.corrections.identity(shot), stars: ratings.rating(shot).stars)
            }
        }
    }

    @objc func browseAllFolders() { selectFolder("") }

    func selectFolder(_ path: String) {
        guard !singlePhoto else { return }
        selectingPhotos()
        if scanning !== indexingFolders { stopSourceNavigation() }
        day = nil
        if !root.isEmpty { unified = true; onMac = false }
        if !path.isEmpty { previousFolderPath = path }
        folderPath = path
        checkedPhotos = []
        if indexedFolders == nil { indexFolders() }
        // An in-flight global query will project into the latest folder at
        // publication. Changing the path must not start another encoding.
        if searching && !query.isEmpty && list.isEmpty { needsDisplay = true; return }
        if let folderMatches {
            let result = folderMatches.selection(path, scope: SearchScope(self))
            list = result.photos
            resultCounts = result.counts
            updateAvailability()
            gridY = 0
            stripX = 0
            select(0, reset: true)
        } else { rebuild() }
    }

    // The explicit page picker can start before an unpaired directory has
    // an inventory. Once the user requests the tree, collect its file versions
    // off-main. Paired libraries always use the protected shared snapshot.
    func indexFolders() {
        guard sourceFolder?.root == root, sharedCheckpoint == nil, sharedSync == nil,
              scanning == nil, !singlePhoto, online else { return }
        let base = root, flag = holds.flag(.scan), cached = db.identities.cached
        let directory = db.directory, jobs = sourceReceiptJobs
        indexingFolders = flag
        scanning = flag
        job = "正在读取文件夹树"
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result { () -> ([Shot], Set<String>) in
                var pending = [""], photos = [Shot](), folders = Set<String>()
                while let path = pending.popLast() {
                    try flag.checkpoint()
                    let level = try SourceFolder(root: base, relative: path, flag: flag, cached: cached)
                    photos += level.photos
                    if !path.isEmpty { folders.insert(base + "/" + path) }
                    for child in level.folders { pending.append(path.isEmpty ? child : path + "/" + child) }
                }
                return (RecycledCopies(directory: directory).visible(photos), folders)
            }
            let receipts = photoReceipts(jobs)
            DispatchQueue.main.async { [self] in
                guard indexingFolders === flag else { return }
                indexingFolders = nil
                guard scanning === flag, !flag.value else { return }
                scanning = nil
                job = ""
                guard unified, root == base, sharedCheckpoint == nil else { return }
                do {
                    let (photos, folders) = try result.get()
                    try db.index(photos, receipts: receipts)
                    let keep = current?.id
                    loadedSource = nil
                    indexedFolders = folders
                    library = photos
                    byDate = Dictionary(grouping: photos, by: \.date)
                    dates = byDate.keys.sorted(by: >)
                    recount(reusingLocal: true)
                    rebuild(keep, at: index, preserveView: true)
                    reconcileCopies()
                } catch {
                    indexedFolders = nil
                    toast("文件夹索引未完成 · " + error.localizedDescription)
                }
            }
        }
    }

    func drawFolderTree(_ clip: R) -> CGFloat {
        let rows = folderTree.rows(folded: folded)
        let height: CGFloat = 28
        let length = CGFloat(rows.count) * height
        maxSide = max(0, length - clip.height)
        sideY = min(sideY, maxSide)
        var y = clip.minY - sideY
        withClip(clip) {
            for row in rows {
                let path = row.path
                let frame = R(x: 10, y: y, width: sidebar - 20, height: height - 1)
                defer { y += height }
                guard frame.intersects(clip) else { continue }
                let visible = frame.intersection(clip)
                folderRows.append((visible, row))
                let selected = currentSource == nil && day == nil && folderPath == path
                if selected || frame.contains(hover) { box(frame, selected ? active : over, 6) }
                let x = 12 + CGFloat(min(row.depth, 5)) * 10
                let branch = !path.isEmpty && folderTree.children[path] != nil
                let fold = folded.contains(path)
                if branch {
                    icon(fold ? "chevron.right" : "chevron.down", R(x: x, y: y, width: 16, height: height), 9, sub)
                    hit(R(x: frame.minX, y: y, width: x + 16 - frame.minX, height: frame.height).intersection(clip)) { [unowned self] in
                        if fold { folded.remove(path) } else { folded.insert(path) }
                        needsDisplay = true
                    }
                }
                let symbol = path.isEmpty ? "square.grid.2x2" : branch && !fold ? "folder.open" : "folder"
                icon(symbol, R(x: x + 16, y: y, width: 20, height: height), 12,
                     exclusion(path) != nil ? gold : selected ? accent : sub)
                let progress = folderLabel(path)
                let width = ceil((progress as NSString).size(withAttributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
                ]).width) + 2
                label(progress, R(x: frame.maxX - width - 6, y: y, width: width, height: height),
                      11, selected ? accent : sub, .medium, .right, mono: true)
                label(row.title, R(x: x + 40, y: y, width: frame.maxX - x - 50 - width, height: height),
                      12, selected ? accent : ink, .medium)
                let start = branch ? x + 16 : frame.minX
                hit(R(x: start, y: y, width: frame.maxX - start, height: frame.height).intersection(clip)) { [unowned self] in
                    selectFolder(path)
                }
            }
        }
        return length
    }
}
#endif
