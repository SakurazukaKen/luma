import AppKit

func checkFolderTree(_ parent: URL, jpeg: Data) throws {
    try fm.createDirectory(at: parent.appendingPathComponent("路径浏览"), withIntermediateDirectories: true)
    let root = parent.appendingPathComponent("路径浏览").standardizedFileURL.resolvingSymlinksInPath()
    let database = parent.appendingPathComponent("路径索引")
    try fm.createDirectory(at: database, withIntermediateDirectories: true)
    let db = try Ratings(database.appendingPathComponent("tree.sqlite"))
    let left = root.appendingPathComponent("2026-01-01")
    let night = left.appendingPathComponent("外拍/夜场")
    let right = root.appendingPathComponent("2026-01-01 补拍/夜场")
    func photo(_ folder: URL, _ name: String, _ byte: UInt8) throws -> Shot {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try (jpeg + Data([byte])).write(to: folder.appendingPathComponent(name))
        return assemble([["", name]], root: folder.path)[0].identified(nil, checkGroup: true)
    }
    let a = try photo(left, "A.jpg", 1)
    let b = try photo(night, "B.jpg", 2)
    let c = try photo(right, "C.jpg", 3)
    let copy = try photo(right, "B副本.jpg", 2)
    try db.index([a, b, c, copy], receipts: [:])
    try db.set(b, 4)

    var view = Browser(db)
    view.root = ""
    view.onMac = true
    let window = NSWindow(contentRect: R(x: 0, y: 0, width: 1300, height: 940),
                          styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    window.contentView = view
    view.loadMac(catalog: nil, roots: [root])
    waitForPhotos(view)
    func click(_ folder: URL?) {
        view.layoutSubtreeIfNeeded()
        let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: image)
        for y in stride(from: 150, to: Int(view.bounds.height), by: 8) {
            let point = view.convert(NSPoint(x: 93, y: y), to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            let menu = view.menu(for: event(.rightMouseDown))
            guard menu?.items.contains(where: { $0.title.hasSuffix(" · " + (folder?.path ?? "全部")) }) == true else { continue }
            view.mouseDown(with: event(.leftMouseDown))
            waitForPhotos(view)
            return
        }
        expect(false, "左栏未找到 " + (folder?.path ?? "全部"))
    }
    click(left)
    expect(Set(view.list.map(\.id)) == [a.id, b.id], "即使日期前缀相同也只打开指定目录及子目录")
    click(night)
    expect(view.list.map(\.id) == [b.id], "任意层级能独立选中")
    click(right)
    expect(Set(view.list.map(\.id)) == [copy.id, c.id], "同名目录各自返回范围内的副本")
    click(nil)
    expect(view.list.count == 3 && Set(view.list.map(db.identity)) == Set([a, b, c].map(db.identity)),
           "全部恢复全库，跨路径副本只出现一次")
    print("PASS · 按完整路径单选同名目录及子树，全库去重")
    expect(view.accessibilityLabel()?.contains("文件夹 · 全部 · 已评分 1 / 3") == true, "全库按照片身份展示真实已评分数和总数")
    view.applySearch(PhotoSearch(include: [.filename("B")]))
    view.search()
    view.searchField.stringValue = "未提交"
    click(left)
    expect(view.list.map(\.id) == [b.id] && view.accessibilityLabel()?.contains(left.path + " · 命中 1") == true,
           "切换目录只限定已提交条件的命中，输入草稿不生效")
    click(right)
    expect(view.list.map(\.id) == [copy.id], "跨目录搜索可查看同一照片另一份匹配的副本")
    click(nil)
    expect(view.list.count == 1 && view.searchField.stringValue == "未提交", "根部仅恢复已提交结果，草稿仍可用")
    view.applySearch(PhotoSearch(include: [.filename("副本")]))
    click(left)
    expect(view.list.isEmpty, "同一身份的其他路径不能代替实际匹配路径")
    click(nil)
    expect(view.list.map(\.id) == [copy.id], "切回全部不丢其他目录的命中")
    click(night)
    view.applySearch(PhotoSearch(include: [.filename("C.jpg")]))
    expect(view.list.map(\.id) == [c.id] && view.accessibilityLabel()?.contains("文件夹 · 全部 · 命中 1") == true,
           "提交下一次搜索恢复根部，无须手动清除目录范围")
    print("PASS · 在已提交结果中切换范围，保留搜索草稿和匹配的副本")

    let nas = parent.appendingPathComponent("离线目录")
    let shared = try SharedLibrary(db.url)
    _ = try shared.receive(TreeDevice(digest: b.evidence!.digest), root: nas.path)
    view = Browser(try Ratings(db.url))
    view.root = nas.path
    window.contentView = view
    view.load(checkShared: false)
    waitForPhotos(view)
    view.loadMac(catalog: nil, roots: [root])
    waitForPhotos(view)
    click(nil)
    expect(view.list.count == 3 && view.offlineCount == 0, "配对图库优先展示可读本地副本，跨端去重")
    click(nas.appendingPathComponent("1999-11-10"))
    expect(view.current?.capture?.day == "2026-01-01" && view.offlineCount == 1 && view.list.count == 1,
           "真实路径与相机日期独立，离线副本可浏览")
    view.applySearch(PhotoSearch(include: [.filename("不存在")]))
    click(nil)
    let summary = view.accessibilityLabel() ?? ""
    expect(summary.contains("暂无匹配结果 · 索引未完成") && summary.contains("1 / 7") && !summary.contains("命中 0"),
           "未同步完整时说明范围，不把未知内容计为零命中")
    print("PASS · 配对图库跨端去重，错误日期目录按路径单选，索引覆盖与原片离线分别提示")
}

private struct TreeDevice: LibraryDevice {
    let serviceID = "tree-fixture"
    let digest: String
    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        switch operation {
        case "protection.sync":
            return ["epoch": 1, "token": "tree", "folders": [], "history": [:], "cleared": 0, "deletions": []]
        case "protection.ack": return ["accepted": true]
        case "library.sync":
            let group: [String: Any] = ["location": "1999-11-10/夜场/b", "revision": 1,
                "files": [["path": "1999-11-10/夜场/B.jpg", "sha256": digest]], "capture": ["day": "2026-01-01"]]
            return ["online": true, "reset": true, "groups": [group], "count": 7, "complete": false,
                    "cursor": "1", "excluded": [], "aiExcluded": [], "invalidate": []]
        default: throw TestError("未预期的设备请求 " + operation)
        }
    }
}
