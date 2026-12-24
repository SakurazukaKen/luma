import AppKit

func checkSmartAlbums(in parent: URL, image: CGImage) throws {
    let root = parent.appendingPathComponent("相册图库")
    let dbURL = parent.appendingPathComponent("相册.sqlite")
    func photo(_ name: String, _ time: String, in folder: String = "1999-04-01") throws {
        let folder = root.appendingPathComponent(folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name + ".jpg")
        let writer = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        let tags = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: time]]
        CGImageDestinationAddImage(writer, image, tags as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw fault("无法创建相册样片") }
    }
    try photo("P10", "2025:12:31 23:50:00")
    try photo("P2", "2026:01:02 00:05:00")
    try photo("P3", "2026:01:02 00:25:00")
    try photo("P5", "2026:01:01 00:05:00")
    try photo("P6", "2026:01:02 00:06:00", in: "舞台")
    func open() throws -> Browser {
        let browser = try Browser(Ratings(dbURL))
        browser.root = ""
        browser.onMac = true
        browser.loadMac(catalog: nil, roots: [root])
        waitForPhotos(browser)
        return browser
    }
    var client = try open()
    func submit(_ rules: [PhotoRule]) {
        client.search()
        let session = client.searchSession!
        session.clear()
        session.draft.rows = rules.map { SearchDraft.Row($0) } + [SearchDraft.Row(.filename("P3"), excluded: true)]
        session.parse(applyNow: true)
        waitForPhotos(client)
    }
    submit([.path("1999-04-01"), .day("2025-12-31", "2025-12-31"), .day("2026-01-02", "2026-01-02")])
    expect(client.list.map(\.stem) == ["P2", "P10"], "多个相机当地拍摄日取并集，路径和排除仍限制命中，默认按拍摄时间倒序")
    print("PASS · 多个拍摄日与错误日期目录独立筛选")

    submit([.day("2025-12-31 23:51", "2026-01-02 00:05:00")])
    expect(client.list.map(\.stem) == ["P2", "P5"], "跨年范围包含结束秒，不能用目录日期或系统时区换算")
    print("PASS · 按相机当地时间限定跨年范围")

    client.applySearch(PhotoSearch())
    var ready = false
    client.withIdentified(client.list) { _ in ready = true }
    let deadline = Date().addingTimeInterval(5)
    while !ready && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    guard ready else { throw fault("相册样片识别超时") }
    for shot in client.list {
        if ["P10", "P2", "P5"].contains(shot.stem) { try client.db.mark(shot, "album:人像", true) }
        if ["P10", "P3", "P6"].contains(shot.stem) { try client.db.mark(shot, "album:夜场", true) }
        if shot.stem == "P5" { try client.db.mark(shot, "album:不交付", true) }
    }
    submit([.path("1999-04-01")])
    client.search()
    let editor = client.searchSession!
    editor.draft.toggleAlbum("album:人像")
    editor.draft.toggleAlbum("album:夜场")
    editor.draft.toggleAlbum("album:不交付", excluding: true)
    expect(client.list.count == 3, "添加相册条件不提交草稿")
    editor.parse(applyNow: true)
    waitForPhotos(client)
    expect(client.list.map(\.stem) == ["P2", "P10"], "默认任一相册，路径及排除照片和相册都限制结果")
    client.search()
    editor.draft.albums.requireAll = true
    editor.parse(applyNow: true)
    waitForPhotos(client)
    expect(client.list.map(\.stem) == ["P10"], "切换全部相册取交集")
    print("PASS · 普通相册任一、全部与排除条件")

    client.search()
    editor.draft.albums.requireAll = false
    editor.order = .filenameAscending
    editor.parse(applyNow: true)
    waitForPhotos(client)
    expect(client.list.map(\.stem) == ["P2", "P10"], "文件名按自然顺序")
    client.showSavedViews()
    guard let album = client.albums, var draft = album.current else { throw fault("无法打开智能相册") }
    draft.name = "待交付"
    draft.photo = nil
    try album.store(draft, sharePoseTerms: false)
    client = try open()
    func reopen() throws {
        client.showSavedViews()
        guard let albums = client.albums, let saved = albums.saved.first(where: { $0.name == "待交付" })
        else { throw fault("未找到已保存的智能相册") }
        albums.choose(saved)
        waitForPhotos(client)
    }
    try reopen()
    expect(client.list.map(\.stem) == ["P2", "P10"], "重启后保留智能相册条件和排序")
    client.search()
    let temporary = client.searchSession!
    temporary.order = .filenameDescending
    temporary.parse(applyNow: true)
    waitForPhotos(client)
    expect(client.list.map(\.stem) == ["P10", "P2"], "临时切换排序")
    try reopen()
    expect(client.list.map(\.stem) == ["P2", "P10"], "临时顺序未写回")
    print("PASS · 重开智能相册恢复多相册条件和文件名自然排序，临时编辑只影响此次查询")

    client.search()
    client.searchSession!.draft.albums = AlbumRules()
    client.searchSession!.order = .timeAscending
    client.searchSession!.parse(applyNow: true)
    waitForPhotos(client)
    client.showSavedViews()
    guard let update = client.albums else { throw fault("无法更新智能相册") }
    try update.updateAlbum()
    try photo("P11", "2026:01:02 00:02:00")
    client = try open()
    try reopen()
    expect(client.list.map(\.stem) == ["P10", "P5", "P11", "P2"], "更新的相册动态纳入新照片并保留拍摄时间升序")
    client.showSavedViews()
    guard let copy = client.albums, var another = copy.current else { throw fault("无法另存") }
    another.name = "交付副本"
    another.photo = nil
    another.order = .filenameAscending
    try copy.store(another, sharePoseTerms: false)
    waitForPhotos(client)
    try reopen()
    expect(client.list.map(\.stem) == ["P10", "P5", "P11", "P2"], "另存不改变原智能相册")
    client.showSavedViews()
    expect(client.albums?.saved.compactMap(\.name).sorted() == ["交付副本", "待交付"], "更新不重复创建，另存独立")
    client.closeInspector()
    print("PASS · 明确更新和另存智能相册，新加入的照片自动命中")

    client.batchEdit()
    expect(client.workspace == nil && client.candidates(.all, backup: true).photos.isEmpty,
           "未勾选时不能默认修改或迁移全部命中")
    expect(client.tryToPerform(NSSelectorFromString("selectAll:"), with: nil), "选片区支持显式全选")
    try photo("P12", "2026:01:02 00:04:00")
    client.loadMac(catalog: nil, roots: [root])
    waitForPhotos(client)
    expect(client.list.count == 5 && client.accessibilityLabel()?.contains("已勾选 4") == true,
           "新命中纳入动态相册但不扩大已勾选范围")
    client.batchEdit()
    guard let edit = client.workspace?.tool as? BatchSession else { throw fault("请打开批量修改") }
    edit.stars = 4
    edit.preview()
    expect(edit.selected.map(\.shot.stem) == ["P10", "P5", "P11", "P2"], "预览只显示全选时的四张照片")
    try edit.apply()
    waitForPhotos(client)
    expect(client.list.filter { client.db.value($0) == 0 }.map(\.stem) == ["P12"], "新命中不随批量评分写入")
    print("PASS · 显式全选固定当前命中，补齐后仅修改原先勾选的照片")

    client.applyExclusions([root.resolvingSymlinksInPath().appendingPathComponent("1999-04-01").path])
    waitForPhotos(client)
    let excluded = client.candidates(.all, backup: true, checkedOnly: true)
    expect(client.list.count == 5 && client.migratableCount == 0 && excluded.photos.isEmpty && excluded.skipped == 4 &&
           client.candidates(.current, backup: true).photos.count == 1,
           "排除目录仍可浏览和单张同步，搜索勾选批量传输跳过全部排除项")
    client.search()
    client.searchSession!.minimumStars = 4
    client.searchSession!.parse(applyNow: true)
    waitForPhotos(client)
    expect(client.list.isEmpty, "普通排除目录不参与星级筛选")
    client.applyExclusions([])
    waitForPhotos(client)
    expect(client.list.count == 4, "取消排除后恢复严格评分命中")
    print("PASS · 评分筛选与搜索勾选批量传输遵守普通排除，单张同步仍可用")

    client.search()
    let mixed = client.searchSession!
    mixed.clear()
    mixed.draft.rows = [SearchDraft.Row(.filename("P10")), SearchDraft.Row(.filename("P12"))]
    mixed.draft.any = true
    mixed.minimumStars = 4
    mixed.parse(applyNow: true)
    waitForPhotos(client)
    expect(client.list.map(\.stem) == ["P10"], "已有任一文件名时追加星级仍取交集")
    print("PASS · 同类备选项不能绕过追加的严格筛选")
}
