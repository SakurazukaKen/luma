import AppKit

func checkPhotoSetWall(_ temporary: URL, jpeg: Data) throws {
    let root = temporary.path.hasPrefix("/private/tmp/") ? dir(String(temporary.path.dropFirst(8))) : temporary
    let base = root.appendingPathComponent("跨日封面")
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let model = try db.saveProfile(ModelProfile(cn: "秋日"))
    func photo(_ name: String, _ moment: String?, look: String = "红裙", stars: Int = 0) throws -> Shot {
        let file = name + ".jpg"
        try (jpeg + Data(name.utf8)).write(to: base.appendingPathComponent(file))
        var shot = assemble([["", file]], root: base.path)[0].identified(nil)
        shot.evidence?.capture = Capture(captured: moment)
        try db.index([shot], receipts: [:])
        if !look.isEmpty {
            _ = try db.savePerson(.init(frame: db.annotationFrame(shot)!, box: [0,0,1,1], role: .primary,
                                        model: model.id.uuidString, look: look), on: shot)
        }
        if stars > 0 { try db.set(shot, stars) }
        return shot
    }

    let red = try photo("红一", "2025:10:06 09:00:00")
    let later = try photo("红二", "2025:10:06 11:00:00", stars: 3)
    let blue = try photo("蓝", "2025:10:06 10:00:00", look: "蓝裙", stars: 5)
    var browser = Browser(db)
    browser.root = base.path
    browser.library = [blue, later, red]
    browser.recount()
    try checkConcurrentPhotoSearch(db, photos: browser.library, library: browser.photoSetLibraryID)
    func open(_ entry: PhotoSetSession.Entry = .library) throws -> PhotoSetSession {
        waitForPhotos(browser)
        return try openPhotoSets(in: browser, entry: entry)
    }
    let search = PhotoSearch(include: [.filename("红一.jpg"), .stars(4, nil)], exclude: [.stars(0, 0)])
    browser.applySearch(search)
    browser.setFilter(.five)
    expect(browser.list.isEmpty, "入口的星级条件应无命中")
    browser.transfers.active = UUID()
    browser.copying = StopFlag()
    let filtered = try open(.search)
    let unchanged = browser.list
    browser.list = unchanged
    browser.sharedSync = StopFlag()
    browser.stopBackgroundAnalysis()
    filtered.checkAccess()
    expect(filtered.issue.isEmpty && filtered.wall != nil && (try? browser.currentAnalysisAccess()) == nil &&
           browser.visibleSetMembers([red, later]).count == 2,
           "后台同步期间保留同一批可浏览结果，新增分析仍须先核对")
    browser.sharedSync = nil
    browser.transfers.active = nil
    browser.copying = nil
    expect(filtered.groups?.map { $0.photos.map(\.stem) } == [["红一", "红二"]],
           "解除星级条件后保留名称条件，展示命中的整套")
    expect(filtered.groups?.first?.cover.id == later.id, "主图取整套最高星，允许在命中范围外")
    filtered.activate(0)
    expect(browser.grid && browser.list.map(\.stem) == ["红一", "红二"], "仅命中一张也能按拍摄时间选整套")
    browser.returnToPhotoSets()
    filtered.leave()
    expect(browser.list.isEmpty && browser.filter == .five && browser.photoSearch == search, "退出保留原先的星级筛选和搜索")

    let night = try photo("夜", "2025:10:07 00:00:00")
    var uncertain = try photo("待整理", "2025:10:08 15:00:28", look: "")
    uncertain.date = "251008"
    let undated = try photo("未知", nil)
    browser.library = [blue, uncertain, red, undated, night, later]
    browser.recount()
    browser.setFilter(.all)
    browser.applySearch(PhotoSearch())
    let wall = try open()
    expect(wall.groups?.map { $0.photos.map(\.stem) } == [["夜"], ["红一","红二"], ["蓝"]],
           "跨日从新到旧，日内按首拍时间排列，待整理不占套图卡片")
    expect(wall.visible == 6, "统计包含仅有待整理的日期和日期未知照片")
    expect(wall.days.map(\.date) == ["2025-10-08", "2025-10-07", "2025-10-06", nil] &&
           wall.days.map(\.pending) == [1,0,0,1] && wall.days.map(\.total) == [1,1,3,1],
           "待整理日期保留日期线和张数，未知日期最后单列")
    wall.activate(1)
    expect(browser.setPicker?.title.contains("套图 01") == true, "套图编号按拍摄日重新开始")
    browser.select(1)
    browser.rate(0)
    browser.select(0)
    browser.rate(5)
    browser.setFilter(.unrated)
    expect(browser.list.map(\.stem) == ["红二"], "清分与重评后套内照常筛星")
    browser.returnToPhotoSets()
    expect(wall.coverIndex == 1 && wall.groups?.map(\.cover.stem) == ["夜","红二","蓝"],
           "返回定位原卡片，改分不改封面或顺序")
    wall.activate(2)
    browser.undo()
    expect(db.value(red) == 5 && db.value(later) == 0 && browser.current?.id == blue.id,
           "刚切换套图时撤销不能修改上一套的评分")
    let locationKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: 0, context: nil, characters: "2", charactersIgnoringModifiers: "2", isARepeat: false, keyCode: 19)!
    _ = browser.performKeyEquivalent(with: locationKey)
    expect(browser.locationFilter == .all && browser.current?.id == blue.id, "套内快捷键不得暗中切换图库位置")
    browser.returnToPhotoSets()
    wall.leave()

    // Enter through the toolbar while browsing a date with no cover.
    // The folder selection must survive the round trip, not scope the wall.
    browser.unified = true
    browser.day = uncertain.cullingDay
    browser.rebuild()
    waitForPhotos(browser)
    expect(browser.list.map(\.id) == [uncertain.id], "入口只显示未成套的当天照片")
    let entire = try openPhotoSets(in: browser)
    expect(entire.days.count == 4 && entire.groups?.count == 3, "顶部套图跨日期显示全库封面")
    entire.activate(1)
    expect(browser.grid && browser.list.map(\.id) == [red.id, later.id], "从另一日的封面进入完整标准选片")
    browser.returnToPhotoSets()
    waitForPhotos(browser)
    expect(entire.groups?.count == 3 && entire.coverIndex == 1, "返回封面不沿用临时日期限制")
    entire.leave()
    expect(browser.day == uncertain.cullingDay && browser.current?.id == uncertain.id, "返回选片保留原来的日期和照片")

    let inventory = browser.library
    browser = try Browser(Ratings(db.url))
    browser.root = base.path
    browser.library = inventory
    browser.recount()
    browser.rebuild()
    let reopened = try open()
    expect(reopened.groups?.map(\.cover.stem) == ["夜","红二","蓝"], "重开图库后仍保留改分前的封面")
    reopened.leave()

    let series = try (0..<10).map { i in
        try photo("连拍\(i)", "2025:10:09 16:20:0\(i)", stars: [4,6].contains(i) ? 4 : 0)
    }
    let delayed = try db.change(series[0], to: 5, source: "Web")
    try db.set(series[0], 1)
    try db.apply(delayed)
    expect(db.knownStars(series[0]) == nil, "测试样片应含冲突五星")
    browser = try Browser(Ratings(db.url))
    browser.root = base.path
    browser.library = inventory + series.reversed()
    browser.recount()
    browser.rebuild()
    let expanded = try open()
    expect(expanded.groups?.first?.cover.id == series[4].id, "冲突五星不算高分，同星同质量按稳定拍摄顺序")
    expect(expanded.groups?.map { $0.previews.map(\.stem) } == [["连拍0","连拍3","连拍6","连拍9"], [], ["红一"], []],
           "排除主图后在其余成员中按时间分散取四张，单张和少图不重复")
    expanded.organize(expanded.days[1])
    expect(expanded.organizing?.date == "2025-10-08" && expanded.organizing?.pending == 1 &&
           browser.workspace?.tool === expanded && browser.setPicker == nil, "仅待整理的日期线独立进入当天整理")
    expanded.leave()

    browser.applySearch(PhotoSearch(include: [.model("秋日")]))
    let personSearch = try open(.search)
    personSearch.activate(0)
    browser.returnToPhotoSets()
    expect(browser.searching, "返回时重新应用异步搜索")
    personSearch.checkAccess()
    waitForPhotos(browser)
    personSearch.activate(1)
    expect(browser.grid && browser.current?.id == night.id, "等待原搜索恢复期间仍保留套图位置，完成后可打开下一套")
    browser.returnToPhotoSets()
    waitForPhotos(browser)
    personSearch.leave()
    browser.applySearch(PhotoSearch())

    let portraits = try (0..<3).map {
        try photo("同星\($0)", "2025:10:10 08:20:0\($0)", stars: 4)
    }
    let path = base.appendingPathComponent(SemanticIndex.namespace + ".sqlite").path
    try db.peopleSQL("ATTACH DATABASE ? AS features", [path])
    let vector = "0000803f" + String(repeating: "00", count: SemanticEncoder.bytes - 4)
    try db.peopleSQL("INSERT INTO features.image_eg2_560 VALUES('view',X'\(vector)')")
    try db.peopleSQL("INSERT INTO features.frame_eg2_560 VALUES(?,'view',X'00')", [blue.frameVersion])
    let edge: [Float] = [0.9, sqrt(0.19)]
    let atypical = edge.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        + String(repeating: "00", count: SemanticEncoder.bytes - 8)
    try db.peopleSQL("INSERT INTO features.image_eg2_560 VALUES('edge',X'\(atypical)')")
    for (offset, shot) in portraits.enumerated() {
        try db.peopleSQL("INSERT INTO features.frame_eg2_560 VALUES(?,?,X'00')", [shot.frameVersion, offset == 0 ? "edge" : "view"])
    }
    try db.peopleSQL("DETACH DATABASE features")
    browser.applySearch(PhotoSearch(include: [.stars(5,5)]), semantic: .pending)
    let pending = try open(.search)
    expect(pending.groups?.map(\.cover.stem) == ["连拍4", "夜", "红二"], "解除星级条件时保留未分析语义条件")
    pending.leave()
    browser.applySearch(PhotoSearch())

    browser = try Browser(Ratings(db.url))
    browser.root = base.path
    browser.library = portraits
    browser.recount()
    browser.rebuild()
    let typical = try open()
    expect(typical.groups?.first?.cover.id == portraits[1].id, "同星且清晰度相同时按画面代表性选主图")
    typical.leave()

    browser.sharedCheckpoint = LibraryCheckpoint(root: base.path, cursor: "1", total: portraits.count,
                                                  complete: true, lastSync: nil, excluded: [], aiExcluded: [],
                                                  ratingService: "套图撤权")
    let shared = try open()
    shared.activate(0)
    browser.selectAll(nil)
    browser.sharedCheckpoint?.revoked = true
    expect(browser.current == nil && browser.batchSelection.isEmpty && shared.catalog == nil && shared.groups == nil,
           "套内选片时撤权应立即清除选片、勾选和隐藏封面")
    shared.leave()
    browser = try Browser(Ratings(db.url))
    browser.root = base.path
    browser.library = [blue, later, red]
    browser.recount()
    browser.rebuild()
    let watching = try open()
    let writer = try Ratings(db.url)
    let revision = try writer.peopleEditRevision()
    try writer.link("test-remote", "test-local")
    let afterReceipt = try writer.peopleEditRevision()
    expect(revision == afterReceipt, "收到传输路径不重新分套")
    guard let prior = try writer.people(on: blue).first, var newLook = prior.person else {
        throw fault("缺少蓝裙标注")
    }
    newLook.look = "红裙"
    _ = try writer.savePerson(newLook, on: blue, replacing: prior)
    watching.refreshCovers()
    expect(watching.groups?.count == 2 && watching.issue.isEmpty, "标注变化时先保留现有封面")
    let deadline = Date().addingTimeInterval(3)
    while watching.groups?.count == 2 && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(watching.groups?.first?.photos.count == 3 && watching.issue.isEmpty,
           "后台更新标注后自动应用新的分套结果")
    watching.leave()
    print("PASS · 跨日封面、分散取样、评分冲突、定位、搜索与撤权")
}
