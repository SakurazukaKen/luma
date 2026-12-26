import AppKit

extension Set where Element == String {
    func excludingFolder(_ folder: String) -> String? {
        lazy.filter { folder == $0 || folder.hasPrefix($0 == "/" ? "/" : $0 + "/") }
            .max { $0.count < $1.count }
    }
}

extension Browser {
    var effectiveExclusions: Set<String> { excluded.union(sharedExcluded) }

    // A transfer retry or external reference can arrive before the background
    // index loader has published the last shared checkpoint.
    func currentAnalysisAccess() throws -> AnalysisAccess {
        try analysisAccessReader()()
    }

    // In-flight inventory requests are not a policy change. Readers can use
    // the last applied snapshot until quarantine or a new policy supersedes it.
    // New analysis, exports and writes still use currentAnalysisAccess().
    func browsingAnalysisAccess() throws -> AnalysisAccess {
        try analysisAccessReader(readingSnapshot: true)()
    }

    // Capture only values on the UI thread. People browsing can resolve the
    // stored policy on the same background queue as its inventory.
    func analysisAccessReader(readingSnapshot: Bool = false) -> () throws -> AnalysisAccess {
        let url = db.url, root = root, previous = mac.previousOnly, syncing = sharedSync != nil
        let local = localAIExcluded, shared = sharedAIExcluded
        return {
            guard !syncing || readingSnapshot else { throw fault("请等待共享保护记录核对完成") }
            let library = try SharedLibrary(url)
            if let protection = try library.protection() {
                if syncing && protection.pending { throw fault("正在应用新的共享保护记录") }
                var access = protection.access(local: local, currentRoot: root)
                access.browseOnly = previous
                return access
            }
            let stored = try library.checkpoint()
            if syncing, stored?.ratingService != nil { throw fault("共享图库还没有可核对的保护记录") }
            if stored?.protected == true { throw fault("缺少授权记录，请同步共享图库") }
            let folders = stored.map { $0.folders($0.aiExcluded) } ?? []
            return AnalysisAccess(folders: local.union(shared).union(folders), browseOnly: previous)
        }
    }

    func aiExclusion(_ folder: String) -> String? {
        sharedAIExcluded.excludingFolder(folder) ?? localAIExcluded.excludingFolder(folder)
    }

    func exclusion(_ folder: String) -> String? {
        sharedExcluded.excludingFolder(folder) ?? excluded.excludingFolder(folder)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        #if LUMA2
        if embedded { return memberMenu(at: point) }
        #endif
        guard let row = folderRows.first(where: { $0.0.contains(point) })?.1 else { return nil }
        #if LUMA2
        if row.path.isEmpty {
            let menu = NSMenu()
            menu.addItem(withTitle: "浏览 · 全部", action: #selector(browseAllFolders), keyEquivalent: "").target = self
            return menu
        }
        let paths = folderTree.locations.directories(row.path)
        #else
        let date = row.path
        var paths = Set((scopeDays[date] ?? []).map(\.folder))
        if !unified && !onMac && date != "根目录" { paths.insert(root + "/" + date) }
        #endif
        let menu = NSMenu()
        #if LUMA2
        addFolderAIItems(to: menu, key: row.path)
        if !paths.isEmpty { menu.addItem(.separator()) }
        if let scope = folderTree.locations.aiScope(row.path), let key = scope.nas {
            let direct = scope.paths.filter { folderTree.locations.aiKey(for: $0) == key }
            let inherited = effectiveExclusions.subtracting(direct).union(sharedExcluded)
            let locked = direct.contains { inherited.excludingFolder($0) != nil }
            let keep = !direct.isSubset(of: excluded)
            let title = locked ? "已由上级或共享规则保留本机副本" :
                keep ? "保留本机副本，跳过自动和搜索批量传输" : "取消保留本机副本"
            let entry = menu.addItem(withTitle: title, action: locked ? nil : #selector(toggleFolderRetention(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = (key, direct, keep)
            entry.image = NSImage(systemSymbolName: "externaldrive.badge.checkmark", accessibilityDescription: nil)
            return menu
        }
        #endif
        for path in Set(paths.map { exclusion($0) ?? $0 }).sorted() {
            let title = (excluded.contains(path) ? "取消排除" : "排除此文件夹") + " · " + path
            let item = menu.addItem(withTitle: title, action: #selector(toggleFolder(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = path
        }
        return menu
    }

    #if LUMA2
    @objc private func toggleFolderRetention(_ item: NSMenuItem) {
        guard let (key, direct, keep) = item.representedObject as? (String, Set<String>, Bool),
              let scope = folderTree.locations.aiScope(key), scope.nas == key,
              direct == scope.paths.filter({ folderTree.locations.aiKey(for: $0) == key }) else {
            toast("目录已变化，请重新选择"); return
        }
        if !keep && !confirm("取消保留本机副本？", key + " 将恢复自动和搜索批量传输。符合条件的未评分照片也可在释放空间时回收。", "取消保留") { return }
        let result = keep ? excluded.union(direct) : excluded.subtracting(direct)
        var settings = LibrarySettings()
        settings.exclusions = result.sorted()
        settings.saveExclusions()
        applyExclusions(result)
        toast(keep ? "已保留本机副本 · 仍可手动迁移文件夹" : "已取消保留本机副本")
    }
    #endif

    @objc func toggleFolder(_ item: NSMenuItem) {
        guard let path = item.representedObject as? String else { return }
        setExcluded(path, !excluded.contains(path))
    }

    func setExcluded(_ path: String, _ enabled: Bool) {
        let folder = dir(path).standardizedFileURL.path
        guard !sharedExcluded.contains(folder) else { toast("请在 Server 上调整共享排除目录"); return }
        var settings = LibrarySettings()
        var paths = excluded
        if enabled { paths.insert(folder) } else { paths.remove(folder) }
        settings.exclusions = paths.sorted()
        settings.saveExclusions()
        applyExclusions(paths)
    }

    func applyExclusions(_ paths: Set<String>) {
        guard paths != excluded else { return }
        excluded = paths
        #if LUMA2
        stopExcludedAutomaticTransfer()
        #endif
        recount()
        rebuild(current?.id, at: index)
    }

    func recount(reusingLocal: Bool = false) {
        let reuse = reusingLocal && combined.ratingRevision == db.identities.ratingRevision &&
            combined.exclusions == effectiveExclusions && combined.local.photos.count == mac.photos.count
        #if LUMA2
        let previous = combined
        #endif
        combine(reusingLocal: reuse)
        #if LUMA2
        if let filter = peopleFilter, filter.matches == nil || !combined.samePeopleCopies(as: previous) {
            peopleFilter?.refresh = .copies
        }
        updateDateProgress(reusingLocal: reuse)
        updateFolderTree()
        #endif
        markedRemote = Set(library.lazy.filter { self.exclusion($0.folder) != nil }.map(\.date))
        let remote = library.filter { exclusion($0.folder) == nil }
        eligibleCount = remote.filter { db.conflict($0) == nil && $0.unidentified != true }.count
        countRated = remote.filter { db.value($0) > 0 }.count
        if reuse { return }
        markedLocal = Set(mac.photos.lazy.filter { self.exclusion($0.folder) != nil }.map(\.date))
        let local = mac.photos.filter { exclusion($0.folder) == nil }
        macEligibleCount = local.filter { db.conflict($0) == nil && $0.unidentified != true }.count
        macRated = local.filter { db.value($0) > 0 }.count
        lrZeroCount = local.filter { Filter.lrZero.accepts($0, db) }.count
    }
}
