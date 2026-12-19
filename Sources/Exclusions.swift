import AppKit

extension Browser {
    func exclusion(_ folder: String) -> String? {
        excluded.filter { folder == $0 || folder.hasPrefix($0 == "/" ? "/" : $0 + "/") }
            .max { $0.count < $1.count }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let date = folderRows.first(where: { $0.0.contains(point) })?.1 else { return nil }
        let folders = Set((scopeDays[date] ?? []).map(\.folder))
        var paths = folders
        if !onMac && date != "根目录" { paths.insert(root + "/" + date) }
        let menu = NSMenu()
        for path in Set(paths.map { exclusion($0) ?? $0 }).sorted() {
            let title = (excluded.contains(path) ? "取消排除" : "排除此文件夹") + " · " + path
            let item = menu.addItem(withTitle: title, action: #selector(toggleFolder(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = path
        }
        return menu
    }

    @objc func toggleFolder(_ item: NSMenuItem) {
        guard let path = item.representedObject as? String else { return }
        setExcluded(path, !excluded.contains(path))
    }

    func setExcluded(_ path: String, _ enabled: Bool) {
        let folder = dir(path).standardizedFileURL.path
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
        recount()
        rebuild(current?.id, at: index)
    }

    func recount() {
        markedLocal = Set(mac.photos.lazy.filter { self.exclusion($0.folder) != nil }.map(\.date))
        markedRemote = Set(library.lazy.filter { self.exclusion($0.folder) != nil }.map(\.date))
        let remote = library.filter { exclusion($0.folder) == nil }
        let local = mac.photos.filter { exclusion($0.folder) == nil }
        eligibleCount = remote.count
        macEligibleCount = local.count
        countRated = remote.filter { (db.stars[$0.id] ?? 0) > 0 }.count
        macRated = local.filter { db.value($0) > 0 }.count
        lrZeroCount = local.filter { Filter.lrZero.accepts($0, db) }.count
    }
}
