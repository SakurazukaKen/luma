import AppKit

func checkCopyScope(_ parent: URL, jpeg: Data) throws {
    let root = parent.appendingPathComponent("位置筛选", isDirectory: true)
    let source = root.appendingPathComponent("来源", isDirectory: true)
    let mac = root.appendingPathComponent("Mac", isDirectory: true)
    let session = "2026-01-02 外景"
    let folder = source.appendingPathComponent(session)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try fm.createDirectory(at: mac.appendingPathComponent("260102"), withIntermediateDirectories: true)
    let localFolder = mac.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("260102")
    func photo(_ path: URL, _ name: String, _ value: UInt8) throws -> Shot {
        try (jpeg + Data([value])).write(to: path.appendingPathComponent(name))
        return assemble([["", name]], root: path.path)[0].identified(nil, checkGroup: true)
    }
    let original = try photo(folder, "A.jpg", 1)
    let copy = try photo(localFolder, "B.jpg", 1)
    let remote = try photo(folder, "C.jpg", 2)
    let local = try photo(localFolder, "C.jpg", 3)
    let evening = folder.appendingPathComponent("晚场")
    try fm.createDirectory(at: evening, withIntermediateDirectories: true)
    let night = try photo(evening, "E.jpg", 5)
    let db = try Ratings(root.appendingPathComponent("photos.sqlite"))
    try db.index([original, copy, remote, local], receipts: [:])
    for shot in [original, remote, local] { try db.set(shot, 4) }
    let browser = Browser(db)
    browser.root = source.path
    browser.loadMac(catalog: nil, roots: [mac])
    waitForPhotos(browser)
    browser.load(checkShared: false)
    waitForPhotos(browser)
    browser.setFilter(.rated)
    waitForPhotos(browser)
    expect(browser.currentSource?.folder.relative == session &&
           Set(browser.list.map(db.identity)) == Set([original, remote, local].map(db.identity)) &&
           browser.list.count == 3, "日期内汇总本机与来源，异名同图去重、同名不同图各自保留")
    print("PASS · 已加载的来源日期汇总同日所有已知副本，按照片身份选片")
    expect(browser.candidates(.all).photos.map(\.id) == [remote.id] &&
           Set(browser.candidates(.all, backup: true).photos.map(\.id)) == [copy.id, local.id],
           "汇总列表中下载只选来源原片，备份只选本机原片")
    print("PASS · 汇总选片不会让两个迁移方向的文件混用")
    browser.mac.previousOnly = [copy.id]
    browser.select(browser.list.firstIndex { $0.id == copy.id }!)
    expect(browser.candidates(.current, backup: true).photos.isEmpty &&
           browser.candidates(.all, backup: true).photos.map(\.id) == [local.id] &&
           browser.transferReview().imports.map(\.id) == [local.id],
           "旧回执只读副本可参与选片，但不进入当前张、整批备份或 LrC 导入")
    browser.deleteCurrent()
    expect(browser.notice.contains("只读") && browser.transfers.jobs.isEmpty &&
           fm.fileExists(atPath: copy.path(copy.main)), "旧回执不授予整组删除权限")
    let access = try browser.currentAnalysisAccess()
    expect(!access.allows(copy) && access.allows(original), "仅历史回执可见的本地副本不进入自动分析")
    browser.mac.previousOnly = []
    print("PASS · 旧副本参与位置筛选，不因只读回执而获得传输或回收权限")
    browser.setFilter(.done)
    waitForPhotos(browser)
    expect(browser.currentSource?.folder.relative == session && browser.filter == .rated &&
           Set(browser.list.map(\.id)) == [copy.id, local.id],
           "拷贝筛选保留当前来源日期和星级，包含仅在本地的照片")
    browser.applyExclusions([localFolder.path])
    browser.applySearch(PhotoSearch(include: [.filename("A.jpg")]))
    waitForPhotos(browser)
    expect(browser.list.map(\.id) == [original.id], "另一份副本排除时，仍能按符合条件的来源副本找到本机已有的照片")
    print("PASS · Mac 位置筛选叠加星级、路径和排除范围，筛选后去重")
    browser.applyExclusions([])
    browser.applySearch(PhotoSearch())
    browser.setLocationFilter(.localOnly)
    expect(browser.list.map(\.id) == [local.id], "仅在本地应排除同时存在于来源的照片")
    expect(browser.scopeRated == 1 && browser.scopeUnrated == 0, "侧栏按位置对照片身份计星")
    browser.setLocationFilter(.sourceOnly)
    expect(browser.list.map(\.id) == [remote.id], "仅在来源应排除同时存在于 Mac 的照片")
    browser.sourceUnavailable("测试来源已离线")
    browser.setLocationFilter(.localOnly)
    expect(browser.list.isEmpty, "来源离线且未加载完整索引，不推断仅在本地")
    expect(browser.scopeRated == 0 && browser.scopeUnrated == 0, "位置范围为空时侧栏已评分同样为空")
    browser.setLocationFilter(.onMac)
    expect(Set(browser.list.map(\.id)) == [copy.id, local.id] && browser.offlineCount == 0,
           "来源离线时仍可直接在本机选片")
    print("PASS · 位置条件区分两端的已知副本与离线未知范围")

    let older = localFolder.deletingLastPathComponent().appendingPathComponent("260101")
    try fm.createDirectory(at: older, withIntermediateDirectories: true)
    let other = try photo(older, "D.jpg", 4)
    try db.index([other], receipts: [:])
    let previous = LibrarySettings()
    defer { previous.save() }
    var settings = previous
    settings.source = source.path
    settings.folders = [mac.path]
    settings.save()
    prefs.set(true, forKey: "onMac")
    prefs.set(false, forKey: "unified")
    let resumed = Browser(try Ratings(db.url))
    resumed.startLibrary()
    waitForPhotos(resumed)
    expect(resumed.currentSource?.folder.relative == session && resumed.list.count == 3 && resumed.showsSourceSidebar,
           "旧本机入口偏好不会挡住来源侧栏，两端无论先后载入都汇总同一日期")
    let context = SearchSession(resumed)
    expect(context.scope.hasPrefix("照片图库 · ") && resumed.accessibilityLabel()?.contains("照片图库") == true &&
           resumed.accessibilityLabel()?.contains("照片来源") == false,
           "搜索和辅助功能说明当前为统一的照片图库")
    resumed.setLocationFilter(.localOnly)
    resumed.selectSourceFolder(session + "/晚场")
    resumed.setDay("260101")
    waitForPhotos(resumed)
    expect(resumed.list.map(\.id) == [other.id] && resumed.currentSource == nil,
           "来源场次仍在加载时切到本机日期，较早的场次不能把选片抢回去")
    expect(resumed.scopeRated == 0 && resumed.scopeUnrated == 1, "本机日期的侧栏只数当天")
    resumed.rate(3)
    expect(resumed.scopeRated == 1 && resumed.scopeUnrated == 0, "快速评分同步更新当前位置计数")
    resumed.undo()
    expect(resumed.scopeRated == 0 && resumed.scopeUnrated == 1, "撤销恢复当前位置计数")
    resumed.frame = R(x: 0, y: 0, width: 1010, height: 640)
    let image = NSImage(size: resumed.bounds.size)
    image.lockFocus()
    resumed.drawSidebar()
    image.unlockFocus()
    let controls = resumed.hits.map { $0.0 }
    for (i, frame) in controls.enumerated() {
        expect(!controls.dropFirst(i + 1).contains(where: frame.intersects), "最小窗口左栏的点击区域互不重叠")
    }
    expect(resumed.folderRows.first?.1.title == "全部" && resumed.folderRows.first?.0.maxY ?? .infinity <= 370 &&
           resumed.folderRows.contains { $0.1.path == folder.path } && resumed.folderRows.contains { $0.1.path == localFolder.path },
           "最小窗口搜索入口之后直接列出全部，同时可选来源和本机实际目录")
    guard let scope = resumed.sidebarMenu().item(withTitle: "位置与评分")?.submenu,
          let unrated = scope.item(withTitle: Filter.unrated.title) else { throw TestError("侧栏筛选菜单缺少未评分") }
    scope.performActionForItem(at: scope.index(of: unrated))
    expect(resumed.filter == .unrated && resumed.day == "260101" && resumed.list.map(\.id) == [other.id],
           "点侧栏未评分保留当前日期、位置和对应数量")
    print("PASS · 侧栏按当前日期与位置去重，评分和撤销同步更新")
    resumed.setLocationFilter(.sourceOnly)
    expect(resumed.list.isEmpty && resumed.currentDateProgress?.label == "0 / 1",
           "位置无匹配时仍显示当前本机日期的整天进度")
    image.lockFocus()
    resumed.draw(resumed.bounds)
    image.unlockFocus()
    let reset = NSPoint(x: resumed.media.midX, y: resumed.media.midY + 92)
    resumed.hits.last { $0.0.contains(reset) }?.1()
    expect(resumed.list.map(\.id) == [other.id] && resumed.day == "260101" &&
           resumed.filter == .all && resumed.locationFilter == .all,
           "空列表中清除筛选仍停留在当前日期")
    resumed.setLocationFilter(.localOnly)
    guard let row = resumed.folderRows.first(where: { $0.1.path == localFolder.path }) else {
        throw TestError("本地日期选片时应保留其他日期")
    }
    let selectDate = NSPoint(x: row.0.maxX - 12, y: row.0.midY)
    resumed.hits.last { $0.0.contains(selectDate) }?.1()
    waitForPhotos(resumed)
    expect(resumed.list.map(\.id) == [local.id] && resumed.accessibilityLabel()?.contains(localFolder.path) == true,
           "从本机独有日期切换到另一实际目录仍保留位置条件")
    resumed.browseAcrossDates()
    waitForPhotos(resumed)
    expect(Set(resumed.list.map(\.id)) == [local.id, other.id],
           "从某日切到全部已加载照片时保留位置条件")
    print("PASS · 忽略旧本机入口偏好，跨日期和全库切换保留位置筛选")
    let returnKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: 0, windowNumber: 0, context: nil, characters: "1", charactersIgnoringModifiers: "1",
        isARepeat: false, keyCode: 18)!
    resumed.toggleSidebar()
    expect(resumed.performKeyEquivalent(with: returnKey) && resumed.sidebar > 0 &&
           resumed.accessibilityLabel()?.contains(localFolder.path) == true && resumed.list.map(\.id) == [local.id] &&
           resumed.locationFilter == .localOnly && resumed.workspace == nil,
           "⌘1 从跨日期浏览返回拍摄日期，恢复侧栏、所选文件夹和位置条件")
    resumed.setLocationFilter(.all)
    resumed.selectFolder(evening.path)
    waitForPhotos(resumed)
    expect(resumed.list.map(\.id) == [night.id], "切换场次不混入当天其他本机原片")
    resumed.selectFolder(localFolder.path)
    expect(Set(resumed.list.map(\.id)) == [copy.id, local.id], "场次外的本机原片可从同日的本机日期进入")
    resumed.setLocationFilter(.localOnly)
    expect(resumed.list.map(\.id) == [local.id], "已知其他场次有副本时不误判仅在本机")
    print("PASS · 同一天的子场次保持独立，在其他场次已找到副本时保留位置判断")
    let menu = resumed.filterOptions()
    expect(menu.item(withTitle: "仅在本地")?.state == .on &&
           menu.items.filter { $0.title == "已拷到 Mac" }.count == 1 &&
           menu.item(withTitle: "仅在文件夹") != nil && menu.item(withTitle: "仅在 NAS") == nil &&
           menu.item(withTitle: "LrC 0 星") != nil, "筛选菜单显示当前位置且保留 LrC 筛选")
    menu.performActionForItem(at: menu.indexOfItem(withTitle: "全部位置"))
    expect(resumed.list.count == 2 && resumed.accessibilityLabel()?.contains(localFolder.path) == true, "清除位置筛选不跳出所选日期")
    let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: 0, windowNumber: 0, context: nil, characters: "2", charactersIgnoringModifiers: "2",
        isARepeat: false, keyCode: 19)!
    expect(resumed.performKeyEquivalent(with: key) && resumed.locationFilter == .onMac &&
           !resumed.onMac && resumed.accessibilityLabel()?.contains(localFolder.path) == true && resumed.searchSummary.contains("已拷到 Mac"),
           "⌘2 启用 Mac 位置筛选且保留日期和当前图库")
    print("PASS · 位置筛选从统一菜单和快捷键进入，摘要说明当前条件")

    let earlier = try photo(older, "跨日.jpg", 2)
    try db.index([earlier], receipts: [:])
    browser.online = true
    browser.setLocationFilter(.all)
    browser.select(browser.list.firstIndex { $0.id == remote.id }!)
    browser.toggleZoom()
    browser.loadMac(catalog: nil, roots: [mac])
    waitForPhotos(browser)
    expect(browser.current?.id == remote.id && browser.zoom, "本机索引补齐后保留已选来源原片和放大视口")
    browser.setLocationFilter(.onMac)
    expect(browser.current?.id == earlier.id && browser.list.count == 3, "拷到 Mac 的异日同图能在来源原日期找到")
    browser.showUnifiedLibrary()
    browser.setDay("260102")
    browser.applyExclusions([folder.path])
    browser.setFilter(.rated)
    expect(Set(browser.list.map(\.id)) == [copy.id, local.id, earlier.id],
           "全库选日期后，来源副本被排除时仍能匹配拍摄日不同的本机副本")
    browser.setLocationFilter(.localOnly)
    browser.setDay("260101")
    expect(browser.list.map(\.id) == [other.id], "同一照片在另一来源日期有原片，不得判为仅在本地")
    print("PASS · 异日同图按身份关联，切换位置能选中对应副本，索引回填保留原视口")
    browser.openView(SavedView(scope: .all, day: "260102", filter: .done, search: PhotoSearch()))
    expect(browser.locationFilter == .onMac && browser.filter == .all && browser.day == "260102" &&
           Set(browser.list.map(\.id)) == [copy.id, local.id, earlier.id], "能用旧拷贝条件恢复同一日期，转为本机位置筛选")
    browser.openView(SavedView(scope: .all, filter: .all, search: PhotoSearch()))
    expect(browser.locationFilter == .all && browser.list.count == 5 &&
           Set(browser.list.map(db.identity)) == Set([local, original, remote, other, night].map(db.identity)),
           "打开其他已存相册会清除上一次的位置限制，包含全库搜索时加载的晚场")
    print("PASS · 旧拷贝筛选兼容与已存相册切换")

    browser.selectFolder(evening.path)
    waitForPhotos(browser)
    browser.selectAll(nil)
    let manual = MigrationScope.selectedFolder(evening.path)
    expect(browser.candidates(.all).photos.isEmpty &&
           browser.candidates(manual, checkedOnly: true).photos.map(\.id) == [night.id] &&
           browser.candidates(.selectedFolder(folder.path)).photos.isEmpty,
           "允许只拷贝本文件夹内手动勾选的未评分排除项，不扩大到父目录")
    browser.applySearch(PhotoSearch(include: [.filename("E.jpg")]))
    waitForPhotos(browser)
    browser.selectFolder(evening.path)
    waitForPhotos(browser)
    browser.selectAll(nil)
    expect(browser.batchSelection.map(\.id) == [night.id] && browser.candidates(.all).skipped == 1 &&
           browser.candidates(manual).photos.isEmpty && browser.candidates(.current).photos.map(\.id) == [night.id],
           "搜索后切到文件夹仍跳过已排除目录，保留单张传输")
    print("PASS · 手动文件夹传输仅作用于已勾选的范围，搜索批量传输无法绕过排除")

    let unavailable = Browser(try Ratings(db.url))
    unavailable.root = root.appendingPathComponent("离线来源").path
    unavailable.load(checkShared: false)
    unavailable.loadMac(catalog: nil, roots: [mac])
    waitForPhotos(unavailable)
    unavailable.setLocationFilter(.onMac)
    expect(unavailable.list.count == 4 && unavailable.offlineCount == 0,
           "冷启动时来源无法访问，仍展示可用的 Mac 原片")
    unavailable.toggleSidebar()
    expect(unavailable.performKeyEquivalent(with: returnKey) && unavailable.sidebar > 0 &&
           unavailable.list.count == 4 && unavailable.locationFilter == .onMac && unavailable.workspace == nil,
           "NAS 离线按 ⌘1 仍可在原位浏览本机日期")
    unavailable.setLocationFilter(.localOnly)
    expect(unavailable.list.isEmpty, "离线未获完整索引，不能把全部 Mac 原片当成本机独有")
    print("PASS · 未挂载来源时保留本机选片，未知副本位置不冒充单端")
}
