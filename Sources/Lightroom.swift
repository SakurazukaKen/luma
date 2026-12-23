import AppKit

struct ImportItem {
    let path: String
    let pair: String
    let rating: Int
    init(shot: Shot, folder: URL, rating: Int) {
        path = folder.appendingPathComponent(shot.main, isDirectory: false).path
        pair = shot.paired ? folder.appendingPathComponent(shot.jpg!, isDirectory: false).path : ""
        self.rating = rating
    }
}

struct Lightroom {
    #if LUMA_PREVIEW
    static let folder = support.appendingPathComponent("DisabledBridge", isDirectory: true)
    static var active: URL? { nil }
    static var separateJPG: Bool { false }
    static func selectedCatalog(_ store: PreferenceStore = prefs) -> URL? { nil }
    static func selectCatalog(_ url: URL, store: PreferenceStore = prefs) {}
    static func enqueue(_ items: [ImportItem], catalog: URL, in box: URL = folder, id: UUID = UUID()) throws -> URL {
        throw fault("试用版已停用 Lightroom")
    }
    static func submit(_ items: [ImportItem], catalog: URL) -> String { "试用版已停用 Lightroom" }
    static func awaitReport(_ job: URL, expected: Int, catalog: URL) -> String { "试用版已停用 Lightroom" }
    #else
    static let bundleID = "com.adobe.LightroomClassicCC7"
    static let folder = support.appendingPathComponent("Bridge", isDirectory: true)
    static let plugin = home.appendingPathComponent(
        "Library/Application Support/Adobe/Lightroom/Modules/" + bridgeName + ".lrplugin", isDirectory: true)
    static var running: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }
    // A missing designated catalog must not fall back to another open catalog.
    static func selectedCatalog(_ store: PreferenceStore = prefs) -> URL? {
        #if LUMA2
        guard let path = store.string(forKey: "ratingCatalog"), path.hasPrefix("/"), ext(path) == "lrcat" else { return nil }
        return file(path)
        #else
        store.string(forKey: "ratingCatalog").map(file) ?? active
        #endif
    }

    static func selectCatalog(_ url: URL, store: PreferenceStore = prefs) {
        if url.path != store.string(forKey: "ratingCatalog") {
            store.removeObject(forKey: "ratingSyncMode")
        }
        store.set(url.path, forKey: "ratingCatalog")
    }

    static var active: URL? {
        #if LUMA2
        return selectedCatalog()
        #else
        let hint = try? String(contentsOf: folder.appendingPathComponent("active"), encoding: .utf8)
        #if LUMA_TESTING
        return resolveCatalog(hint: hint, preferred: nil, running: false)
        #else
        let preferred = UserDefaults(suiteName: bundleID)?.string(forKey: "libraryToLoad20")
        return resolveCatalog(hint: hint, preferred: preferred, running: running)
        #endif
        #endif
    }

    static func resolveCatalog(hint: String?, preferred: String?, running: Bool) -> URL? {
        // The plug-in records the last open catalog. Its lock normally disappears on quit.
        let paths = [hint, preferred].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        for path in paths where path.hasPrefix("/") && ext(path) == "lrcat" {
            guard fm.fileExists(atPath: path) else { continue }
            if !running || fm.fileExists(atPath: path + ".lock") { return file(path) }
        }
        return nil
    }
    #if !LUMA2
    static var separateJPG: Bool {
        #if LUMA_TESTING
        false
        #else
        UserDefaults(suiteName: bundleID)?.bool(forKey: "AgImport_treatJPEGSidecarsAsSeparatePhotos") ?? false
        #endif
    }
    #endif
    static func enqueue(_ items: [ImportItem], catalog: URL, in box: URL = folder, id: UUID = UUID()) throws -> URL {
        #if LUMA2
        guard selectedCatalog() == catalog else { throw fault("请先在「LrC 主照片评分核对」中指定并确认目标目录") }
        #endif
        guard !items.isEmpty, catalog.pathExtension == "lrcat", fm.fileExists(atPath: catalog.path) else {
            throw fault("找不到目标 LrC 目录")
        }
        try fm.createDirectory(at: box, withIntermediateDirectories: true)
        let job = box.appendingPathComponent(id.uuidString + ".job", isDirectory: false)
        var body = catalog.path + "\n"
        let invalid = CharacterSet(charactersIn: "\t\n\r")
        for item in items {
            guard (0...5).contains(item.rating) else { throw fault("导入星级必须为 0–5") }
            guard
                [catalog.path, item.path, item.pair].allSatisfy({ $0.rangeOfCharacter(from: invalid) == nil })
            else {
                throw fault("文件路径包含无法传递的字符")
            }
            body += "\(item.rating)\t\(item.path)\t\(item.pair)\n"
        }
        try Data(body.utf8).write(to: job, options: .atomic)
        return job
    }
    static func report(_ job: URL, expected: Int) -> String? {
        guard let result = try? String(contentsOf: job.appendingPathExtension("result"), encoding: .utf8) else {
            return nil
        }
        let rows = result.split(separator: "\n")
        let ok = rows.filter { $0.hasPrefix("OK\t") }.count
        if ok == expected && ok == rows.count { return "LrC 已确认 \(ok) 组照片，已核对指定的星级。" }
        let problem = rows.first { !$0.hasPrefix("OK\t") }?.split(separator: "\t").dropFirst().first
        return "LrC 已确认 \(ok) / \(expected) 组。" + (problem.map(String.init) ?? "请查看导入记录。")
    }
    // A pending job is pinned to the selected catalog even if the user changes catalogs mid-copy.
    static func submit(_ items: [ImportItem], catalog: URL) -> String {
        let job: URL
        do { job = try enqueue(items, catalog: catalog) } catch {
            return "未提交到 LrC · " + error.localizedDescription
        }
        return awaitReport(job, expected: items.count, catalog: catalog)
    }
    static func awaitReport(_ job: URL, expected: Int, catalog: URL) -> String {
        #if !LUMA2 && !LUMA_TESTING
        DispatchQueue.main.async {
            if !running { NSWorkspace.shared.open(catalog) }
        }
        #endif
        let limit = Date().addingTimeInterval(18)
        while Date() < limit {
            if let text = report(job, expected: expected) { return text }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return "已排队，等待 LrC 确认。仅在打开 \(catalog.lastPathComponent) 且插件已启用时导入。可在「图库 → LrC 导入状态」查看。"
    }
    static func status() {
        let files =
            (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]))
            ?? []
        let waiting = files.filter {
            $0.pathExtension == "job" && !fm.fileExists(atPath: $0.appendingPathExtension("result").path)
        }
        let last = files.filter { $0.pathExtension == "result" }.max {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast)
                < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                    ?? .distantPast)
        }
        var lines = [active?.path ?? "未检测到 Lightroom Classic 目录", "待导入 \(waiting.count) 批"]
        if let pending = waiting.first,
            let path = try? String(contentsOf: pending, encoding: .utf8).split(separator: "\n").first
        {
            lines.append("等待打开 " + String(path))
        }
        if let last, let body = try? String(contentsOf: last, encoding: .utf8) {
            let count = body.split(separator: "\n").count
            if let summary = report(last.deletingPathExtension(), expected: count) {
                lines.append("最近一次 · " + summary)
            }
        }
        #if LUMA2
        lines.append("请在 Lightroom Classic 的增效工具管理器中手动添加 Luma2Bridge.lrplugin，并在「图库 → LrC 主照片评分核对」中指定目录。")
        #else
        if !fm.fileExists(atPath: plugin.path) { lines.append("未安装 Luma 导入插件。") }
        if separateJPG { lines.append("要让 RAW 与 JPG 合并显示，请在 LrC 偏好设置里关闭把 JPEG 视为单独照片。") }
        #endif
        let a = NSAlert()
        a.messageText = "Lightroom Classic 导入状态"
        a.informativeText = lines.joined(separator: "\n\n")
        a.addButton(withTitle: "关闭")
        a.addButton(withTitle: "查看导入记录")
        if a.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(folder) }
    }
    #endif
}
