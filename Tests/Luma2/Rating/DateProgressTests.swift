import AppKit

func checkDateProgress(_ root: URL, jpeg: Data) throws {
    let source = root.appendingPathComponent("按日期选片", isDirectory: true)
    let day = "260301"
    let folder = source.appendingPathComponent(day, isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    // Only B and its two named copies below share the same content.
    try (jpeg + Data("root".utf8)).write(to: source.appendingPathComponent("根目录.jpg"))
    for name in ["A.jpg", "A.arw", "B.jpg"] {
        try (name == "B.jpg" ? jpeg : jpeg + Data(name.utf8)).write(to: folder.appendingPathComponent(name))
    }
    let browser = Browser(try Ratings(root.appendingPathComponent("date-progress.sqlite")))
    try browser.openSource(source)
    waitForPhotos(browser)
    browser.auto = false
    browser.setFrameSize(NSSize(width: 1010, height: 640))
    func narrowTitle() -> Data {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1010, pixelsHigh: 58, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        box(R(x: 0, y: 0, width: 1010, height: 58), bar)
        browser.drawSidebar()
        browser.drawTop()
        NSGraphicsContext.restoreGraphicsState()
        return Data(bytes: bitmap.bitmapData!, count: bitmap.bytesPerPlane)
    }
    let empty = narrowTitle()
    browser.rate(1)
    expect(narrowTitle() != empty, "最小窗口标题也展示当前日期评分变化")
    browser.setFrameSize(NSSize(width: 1330, height: 840))
    browser.setFilter(.rated)
    waitForPhotos(browser)
    expect(browser.list.count == 1 && browser.accessibilityLabel()?.contains("2026 年 03 月 01 日 · 已评分 1 / 2") == true,
           "日期标题按整天照片组计数，筛选 1 星照片后分母不变")

    let earlier = source.appendingPathComponent("2026-02-28 外拍", isDirectory: true)
    for session in ["早场", "夜场"] {
        let files = earlier.appendingPathComponent(session, isDirectory: true)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        for i in 0..<(session == "早场" ? 35 : 2) {
            try (jpeg + Data("\(session)-\(i)".utf8)).write(to: files.appendingPathComponent("P\(i).jpg"))
        }
    }
    let indexed = source.appendingPathComponent("260127", isDirectory: true)
    try fm.createDirectory(at: indexed, withIntermediateDirectories: true)
    try (jpeg + Data([3])).write(to: indexed.appendingPathComponent("现在.jpg"))
    let previous = browser.db.directory.deletingLastPathComponent().appendingPathComponent("Luma", isDirectory: true)
        .appendingPathComponent(indexURL(browser.root).lastPathComponent)
    try fm.createDirectory(at: previous.deletingLastPathComponent(), withIntermediateDirectories: true)
    let rows: Snapshot = [["260127", "A.jpg", "A.arw", "B.jpg", "B.xmp"],
                          ["260127/子目录", "此前.jpg"], ["260127/../260301", "越界.jpg"]]
    let data = try JSONEncoder().encode(rows)
    try data.write(to: previous)
    let old = try SourceFolder(root: source.path, relative: "2026-02-28 外拍/早场", flag: StopFlag())
    try browser.db.set(old.photos.last!, 5)
    browser.refresh()
    waitForPhotos(browser)
    func awaitProgress(_ test: () -> Bool) -> Bool {
        let limit = Date().addingTimeInterval(3)
        while !test() && Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return test()
    }
    func drawDates(_ view: Browser = browser) {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 214, pixelsHigh: 840, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        view.drawSidebar()
        NSGraphicsContext.restoreGraphicsState()
    }
    func progress(_ path: String, in view: Browser = browser) -> String? {
        guard let row = view.sourceSidebar.sections["2026"]?.first(where: { $0.path == path }) else { return nil }
        return view.dateProgress(for: row)?.label
    }
    let opening = Browser(try Ratings(browser.db.url))
    opening.root = browser.root
    opening.sourceFolder = try SourceFolder(root: browser.root, relative: "", flag: StopFlag())
    let level = try SourceFolder(root: browser.root, relative: day, flag: StopFlag())
    opening.showSource(SourceSelection(folder: level, page: nil, firstScreen: true),
                       visible: [level.photos[0]], receipts: [:], preserving: false)
    drawDates(opening)
    expect(awaitProgress { progress("260127", in: opening) == "0 / 3" } && progress(day, in: opening) == nil,
           "首屏待补齐时即可显示其他日期的本机快照，不能把当前首张当全量")
    drawDates()
    expect(awaitProgress { progress("2026-02-28 外拍") == "1 / 37" } &&
           browser.currentSource?.folder.relative == day && browser.library.count == 2 && browser.scannedSource == nil,
           "未点开日期也显示进度，不改变加载范围")

    expect(awaitProgress { progress("260127") == "0 / 3" } && (try? Data(contentsOf: previous)) == data,
           "未访问日期复用同来源的完整名称快照，只显示数字、只读且忽略越界行")
    browser.selectSourceFolder("260127")
    waitForPhotos(browser)
    expect(progress("260127") == "0 / 1" && browser.current?.main == "现在.jpg",
           "当前完整目录覆盖旧名录，名录不授予浏览权限")
    browser.selectSourceFolder("2026-02-28 外拍")
    waitForPhotos(browser)
    browser.selectSourceFolder("2026-02-28 外拍/早场")
    waitForPhotos(browser)
    try browser.openSourcePage(0)
    waitForPhotos(browser)
    expect(browser.list.count == 32 && awaitProgress {
        browser.accessibilityLabel()?.contains("2026 年 02 月 28 日 · 外拍 · 已评分 1 / 37") == true
    }, "日期标题包含未加载的同日场次和页外评分")

    drawDates()
    expect(awaitProgress { progress("2026-02-28 外拍/早场") == "1 / 35" &&
                           progress("2026-02-28 外拍/夜场") == "0 / 2" },
           "子场次分别展示本场完整进度")
    browser.rate(5)
    expect(progress("2026-02-28 外拍") == "2 / 37" && progress("2026-02-28 外拍/早场") == "2 / 35",
           "打星立即更新日期和场次")
    browser.rate(0)
    expect(progress("2026-02-28 外拍") == "1 / 37", "清零立即移出有评分数量")
    browser.undo()
    expect(progress("2026-02-28 外拍") == "2 / 37", "撤销清零立即恢复有评分数量")

    let copies = root.appendingPathComponent("副本", isDirectory: true)
    let dated = copies.appendingPathComponent("2026-03-01", isDirectory: true)
    let standalone = copies.appendingPathComponent("260115", isDirectory: true)
    try fm.createDirectory(at: dated, withIntermediateDirectories: true)
    try fm.createDirectory(at: standalone, withIntermediateDirectories: true)
    try (jpeg + Data([9])).write(to: copies.appendingPathComponent("本机其他.jpg"))
    try jpeg.write(to: dated.appendingPathComponent("副本.jpg"))
    try (jpeg + Data([1])).write(to: dated.appendingPathComponent("本机.jpg"))
    try (jpeg + Data([2])).write(to: standalone.appendingPathComponent("独有日期.jpg"))
    try jpeg.write(to: standalone.appendingPathComponent("不同日期的副本.jpg"))
    let pair = assemble([[day, "B.jpg"], ["260127", "现在.jpg"]], root: browser.root) +
        assemble([["2026-03-01", "副本.jpg", "本机.jpg"], ["260115", "独有日期.jpg", "不同日期的副本.jpg"]],
                 root: copies.standardizedFileURL.resolvingSymlinksInPath().path)
    let verified = pair.map { $0.identified(nil) }
    try browser.db.index(verified, receipts: [:])
    try browser.db.set(verified[0], 4)
    try browser.db.set(verified.first { $0.main == "独有日期.jpg" }!, 2)
    browser.loadMac(catalog: nil, roots: [copies])
    waitForPhotos(browser)
    guard let rootRow = browser.sourceSidebar.sections["其他"]?.first(where: { $0.path.isEmpty })
    else { throw TestError("缺少来源根目录") }
    browser.requestDateProgress([""])
    expect(awaitProgress { browser.dateProgress(for: rootRow)?.label == "0 / 1" },
           "来源根目录进度不包含本机其他照片")
    browser.selectSourceFolder("")
    waitForPhotos(browser)
    expect(browser.list.map(\.main) == ["根目录.jpg"] && browser.currentDateProgress?.label == "0 / 1",
           "打开根目录后仍仅统计根目录照片")
    browser.selectSourceFolder("260127")
    waitForPhotos(browser)
    browser.selectSourceFolder(day)
    waitForPhotos(browser)
    expect(progress(day) == "2 / 3" && progress("260115") == "2 / 2",
           "同一天包含本机独有照片，同一身份的两个路径只计一次；本机独有日期也有进度")
    let journal = browser.db.identities!
    try journal.prepareSharing(Set(verified.map(browser.db.identity)), legacy: [:])
    func sync(_ edit: RatingChange) throws {
        var row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(edit)) as! [String: Any]
        row["field"] = "rating"
        row["initial"] = false
        let event: [String: Any] = ["actor": "Web", "edit": row, "accepted": true]
        let data: [String: Any] = ["events": [event], "receipts": [], "reset": false, "complete": true,
                                  "cursor": edit.id.uuidString]
        let page = try JSONDecoder().decode(RatingPage.self, from: JSONSerialization.data(withJSONObject: data))
        _ = try browser.receiveSharedRatings(page, after: journal.ratingCursor())
    }
    try sync(browser.db.change(verified[0], to: 0, source: "Web"))
    let concurrent = try browser.db.change(verified[1], to: 5, source: "另一台")
    try sync(browser.db.change(verified[1], to: 2, source: "Web"))
    expect(progress(day) == "1 / 3" && progress("260115") == "1 / 2" && progress("260127") == "1 / 1",
           "共享清分同时更新两个拍摄日期，其他日期的共享评分也即时可见")
    try sync(concurrent)
    expect(progress("260127") == "0 / 1", "其他日期的并发评分冲突不计为已确认星级")

    let extra = indexed.appendingPathComponent("补拍", isDirectory: true)
    try fm.createDirectory(at: extra, withIntermediateDirectories: true)
    try jpeg.write(to: extra.appendingPathComponent("C.jpg"))
    browser.refresh()
    waitForPhotos(browser)
    drawDates()
    expect(awaitProgress { progress("260127") == "0 / 3" }, "未选中日期只显示快照中的评分进度")
    browser.selectSourceFolder("260127")
    waitForPhotos(browser)
    expect(awaitProgress { progress("260127") == "0 / 2" && progress("260127/补拍") == "0 / 1" },
           "上次快照不能掩盖当前日期新增场次和成员变化")
    print("PASS · 日期与子场次按整日和本场身份计星，跨页、未访问日期、旧索引、本机副本和撤销均可用")
}
