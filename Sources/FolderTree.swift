#if LUMA2
import AppKit

struct FolderAIScope: Equatable {
    let nas: String?
    let paths: Set<String>
}

// The paired archive and the Mac receiving directory share a relative
// outline. Other libraries keep their absolute keys. Never use a display
// path for file operations or for evaluating a physical path predicate.
struct FolderLocations {
    private var relative = [String: String]()
    private var copies = [String: [String]]()
    private var physical = [String: Set<String>]()
    private var source = "", target = ""
    private var aliases = [String: Set<String>]()
    private var redirected = [String: String]()
    private var ambiguous = Set<String>()

    init() {}

    init(source: String, target: String, library: UnifiedLibrary, folders: inout Set<String>) {
        self.source = source
        self.target = target
        var imports = Set<String>()
        for folder in folders {
            if folder == source || folder.hasPrefix(source + "/") {
                relative[folder] = String(folder.dropFirst(source.count + 1))
            } else if !target.isEmpty && (folder == target || folder.hasPrefix(target + "/")) {
                imports.insert(folder)
                relative[folder] = Self.importKey(String(folder.dropFirst(target.count + 1)))
            }
        }
        // The same original can still be in an old Mac directory after a
        // NAS rename. Follow confirmed identities, including manual splits.
        var visible = Set<String>()
        var projected = [String: Set<String>]()
        if !imports.isEmpty {
            for id in library.local.first.keys {
                let archive = Set(library.source.copies(id).compactMap { relative[$0.folder] })
                for shot in library.local.copies(id) where imports.contains(shot.folder) {
                    if archive.isEmpty || relative[shot.folder].map(archive.contains) == true { visible.insert(shot.folder) }
                    if !archive.isEmpty {
                        copies[shot.id] = Array(archive)
                        projected[shot.folder, default: []].formUnion(archive)
                    }
                }
            }
        }
        for folder in visible {
            if let name = relative[folder] { projected[folder, default: []].insert(name) }
        }
        indexAliases(projected)
        folders = Set(folders.compactMap { folder in
            guard let name = relative[folder] else { return folder }
            let local = imports.contains(folder)
            if local && !visible.contains(folder) { return nil }
            let base = local ? target : source
            var path = folder, key = name
            while path != base && !key.isEmpty {
                if !physical[key, default: []].insert(path).inserted { break }
                path = (path as NSString).deletingLastPathComponent
                key = (key as NSString).deletingLastPathComponent
            }
            return name
        })
    }

    private static func importKey(_ name: String) -> String {
        guard let first = name.split(separator: "/").first, first.count == 6,
              let day = canonicalDate(String(first)) else { return name }
        return String(day.prefix(4)) + "/" + day + String(name.dropFirst(first.count))
    }

    private static func valid(_ key: String) -> Bool {
        // Match dispatch_jobs.mac_folder, including Python's isprintable().
        guard !key.isEmpty, key.utf8.count <= 4096,
              key.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).allSatisfy({
                  !$0.isEmpty && $0.first != UInt8(ascii: ".") && $0.count <= 255
              }) else { return false }
        return key.unicodeScalars.allSatisfy { scalar in
            if scalar == "\\" || scalar == ":" { return false }
            switch scalar.properties.generalCategory {
            case .spaceSeparator: return scalar == " "
            case .control, .format, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator:
                return false
            default: return true
            }
        }
    }

    // One physical folder can contain shots projected into several archive
    // branches. A folder rule must never silently include those other branches.
    // Index this once per inventory, independently of the current search.
    private mutating func indexAliases(_ projected: [String: Set<String>]) {
        var members = [String: Set<String>]()
        for (folder, keys) in projected {
            var path = folder
            while path.hasPrefix(target + "/") {
                members[path, default: []].formUnion(keys)
                path = (path as NSString).deletingLastPathComponent
            }
            for key in keys where Self.valid(key) {
                var branch = key, alias = folder
                while !branch.isEmpty {
                    let mirror = target + "/" + branch
                    if folder == mirror || folder.hasPrefix(mirror + "/") { break }
                    aliases[branch, default: []].insert(alias)
                    // 260308/night follows 2026/2026-03-08/night. For an
                    // identity-only redirect never assume its parent matches.
                    let parent = (alias as NSString).deletingLastPathComponent
                    if relative[folder] == key && parent != target { alias = parent }
                    branch = (branch as NSString).deletingLastPathComponent
                }
            }
        }
        func within(_ path: String, _ key: String) -> Bool {
            members[path]?.allSatisfy { $0 == key || $0.hasPrefix(key + "/") } == true
        }
        for (path, keys) in members {
            let actual = String(path.dropFirst(target.count + 1))
            let key = Self.importKey(actual)
            if key != actual && !within(path, actual) { ambiguous.insert(actual) }
            if !within(path, key) {
                ambiguous.insert(key)
                if keys.count == 1, let only = keys.first, only == actual || aliases[only]?.contains(path) == true {
                    redirected[path] = only
                }
            }
        }
        for (key, paths) in aliases {
            if !paths.allSatisfy({ within($0, key) && Self.valid(String($0.dropFirst())) }) {
                ambiguous.insert(key)
            }
        }
    }

    func aiScope(_ key: String) -> FolderAIScope? {
        if key.hasPrefix("/") {
            guard Self.valid(String(key.dropFirst())), ![source, target].contains(where: {
                !$0.isEmpty && (key == $0 || key.hasPrefix($0 + "/") || $0.hasPrefix(key + "/"))
            }) else { return nil }
            return FolderAIScope(nas: nil, paths: [key])
        }
        guard Self.valid(key), !ambiguous.contains(key), source.hasPrefix("/"), source != "/",
              target.hasPrefix("/"), target != "/", source != target,
              !source.hasPrefix(target + "/"), !target.hasPrefix(source + "/") else { return nil }
        var paths = aliases[key] ?? []
        paths.insert(source + "/" + key)
        paths.insert(target + "/" + key)
        return FolderAIScope(nas: key, paths: paths)
    }

    func aiKey(for path: String) -> String? {
        guard !source.isEmpty, !target.isEmpty else { return nil }
        let key: String
        if path.hasPrefix(source + "/") { key = String(path.dropFirst(source.count + 1)) }
        else if path.hasPrefix(target + "/") {
            let actual = String(path.dropFirst(target.count + 1))
            guard Self.valid(actual) else { return nil }
            key = redirected[path] ?? Self.importKey(actual)
        } else { return nil }
        return aiScope(key)?.nas
    }

    func aiAliases() -> [String: [String]] {
        aliases.filter { !ambiguous.contains($0.key) }.mapValues { $0.sorted() }
    }

    func paths(_ shot: Shot) -> [String] {
        copies[shot.id] ?? [relative[shot.folder] ?? shot.folder]
    }

    func contains(_ shot: Shot, in path: String) -> Bool {
        path.isEmpty || paths(shot).contains { $0 == path || $0.hasPrefix(path + "/") }
    }

    func directories(_ key: String) -> Set<String> {
        key.hasPrefix("/") ? [key] : physical[key] ?? []
    }
}

struct FolderTree {
    let locations: FolderLocations
    private(set) var parents = [String: String]()
    private var progress = [String: DateProgress]()
    private(set) var children = [String: [String]]()
    private var outline = [DateRow]()
    private var collapsed = Set<String>()

    init(roots: Set<String> = [], folders: Set<String> = [], locations: FolderLocations = FolderLocations()) {
        self.locations = locations
        var known = Set<String>()
        for folder in roots.union(folders) where !folder.isEmpty {
            var path = folder
            let base = roots.filter { folder == $0 || folder.hasPrefix($0 + "/") }
                .min { $0.count < $1.count } ?? (folder.hasPrefix("/") ? folder : "")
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
        for var path in locations.paths(shot) {
            while true {
                progress[path, default: DateProgress()].include(id, stars: stars)
                guard let parent = parents[path] else { break }
                path = parent
            }
        }
    }

    mutating func update(_ copies: [Shot], id: String, rated: Bool) {
        for shot in copies {
            for var path in locations.paths(shot) {
                while true {
                    progress[path]?.update(id, rated: rated)
                    guard let parent = parents[path] else { break }
                    path = parent
                }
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
    private let locations: FolderLocations
    private let result: SearchScope.Results
    private var alternatives = [String: [Shot]]()
    private(set) var counts = [String: Int]()

    init(_ browser: Browser, _ global: SearchScope.Results) {
        result = global
        locations = browser.folderTree.locations
        for hit in global.photos {
            let copies = browser.combined.copies(browser.db.identity(hit))
            var paths = Set<String>()
            for copy in copies where copy.id == hit.id || global.qualifyingPaths.contains(copy.id) {
                if copy.id != hit.id { alternatives[hit.id, default: []].append(copy) }
                for var path in locations.paths(copy) {
                    while paths.insert(path).inserted {
                        counts[path, default: 0] += 1
                        guard let parent = browser.folderTree.parents[path] else { break }
                        path = parent
                    }
                }
            }
        }
    }

    func localCopy(of hit: Shot, in path: String, scope: SearchScope) -> Shot? {
        alternatives[hit.id]?.first { copy in
            locations.contains(copy, in: path) &&
                copy.frameVersion == hit.frameVersion && scope.available(copy)
        }
    }

    func selection(_ path: String, scope: SearchScope) -> SearchScope.Results {
        guard !path.isEmpty else { return result }
        var subset = result
        func inside(_ shot: Shot) -> Bool { locations.contains(shot, in: path) }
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
    func priorityFolder(under base: String) -> String {
        guard !folderPath.isEmpty, !folderPath.hasPrefix("/") else { return folderPath }
        return folderTree.locations.directories(folderPath).filter { $0.hasPrefix(base + "/") }.sorted().first ?? ""
    }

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
            if indexCoverage != nil && (!path.hasPrefix("/") || path == root || path.hasPrefix(root + "/")) {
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
        var locations = FolderLocations()
        if !singlePhoto, !root.isEmpty, sharedCheckpoint != nil {
            let destination = target.standardizedFileURL.path
            roots.remove(root)
            roots.remove(destination)
            locations = FolderLocations(source: root, target: destination, library: combined, folders: &paths)
        }
        if let rules = folderRules, !macLoading, !mac.incomplete, sharedCheckpoint?.complete == true {
            rules.remember(locations.aiAliases(), target: target.standardizedFileURL.path)
            refreshFolderRules()
        }
        folderTree = FolderTree(roots: roots, folders: paths, locations: locations)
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
        openingPosition = nil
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
                let symbol = path.isEmpty ? "square.grid.2x2" : branch && !fold ? "folder.fill" : "folder"
                let blocked = folderAIBlocked(path)
                icon(blocked ? "lock.fill" : symbol, R(x: x + 16, y: y, width: 20, height: height), 12,
                     folderTree.locations.directories(path).contains(where: { exclusion($0) != nil }) ? gold : selected ? accent : sub)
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
