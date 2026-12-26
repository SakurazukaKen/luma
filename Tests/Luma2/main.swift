import AppKit

#if !LUMA_TESTING
#error("Use the test script to build with isolated preferences and credentials")
#endif

// Run only with a private home directory and temporary fixtures.
let environment = ProcessInfo.processInfo.environment
guard let path = environment["CFFIXED_USER_HOME"], environment["HOME"] == path,
      path.hasPrefix("/private/tmp/"), environment["TMPDIR"]?.hasPrefix("/private/tmp/") == true,
      [support, cacheBase, defaultTarget].allSatisfy({ url in
          url.path.hasPrefix(path + "/") || url.path.hasPrefix(String(path.dropFirst(8)) + "/")
      }) else { throw TestError("需要独立临时目录") }

if let stage = CommandLine.arguments.dropFirst().first,
   ["--path-prefix-interruption", "--path-copy-interruption", "--path-undo-interruption"].contains(stage) {
    let database = file(CommandLine.arguments[2])
    NSApplication.shared.setActivationPolicy(.prohibited)
    guard safeParentPath(database.path).hasPrefix(safeParentPath(environment["TMPDIR"]!)) else { throw fault("需要隔离的路径整理图库") }
    let client = try Browser(Ratings(database))
    let page = PathPreview(client)
    guard let batch = page.history.first else { throw fault("缺少中断测试的整理批次") }
    if stage != "--path-undo-interruption" { page.resume(batch) }
    else { page.undo(batch) }
    while page.running { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    throw fault("未到达强退位置 · " + page.notice)
}

if CommandLine.arguments.dropFirst().first == "--semantic-worker" { SemanticService.runWorker() }

struct TestError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

func expect(_ result: Bool, _ message: String) {
    guard result else { print("FAIL · " + message); exit(1) }
}

expect(applicationID == "local.sakura.Luma2" && applicationName == "Luma 2", "应用身份须与现有 Luma 分开")
expect(support.lastPathComponent == "Luma2" && cacheBase.lastPathComponent == "local.sakura.Luma2",
       "数据库、任务和预览缓存须与现有版本隔离")
expect(defaultTarget.path == home.path + "/ImportPhotos" && importRoot(nil) == defaultTarget, "默认接收目录")
expect(MacDevice.pairings.parent.path == support.deletingLastPathComponent().path, "本机配对目录独立于图库备份")
try requireLiveLibrary()
print("PASS · 独立应用、数据、缓存和设备凭据，启用正式版功能")

let temporary = dir(environment["TMPDIR"]!).appendingPathComponent(UUID().uuidString, isDirectory: true)
try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
try checkCardReview(temporary.appendingPathComponent("CardReview"))
try checkArchiveSamples(temporary.appendingPathComponent("ArchiveSamples"))
let catalog = temporary.appendingPathComponent("指定.lrcat")
let other = temporary.appendingPathComponent("其他.lrcat")
try Data().write(to: catalog)
try Data().write(to: other)
expect(Lightroom.folder.path.hasSuffix("/Application Support/Luma2/Bridge") &&
       Lightroom.plugin.lastPathComponent == "Luma2Bridge.lrplugin", "插件和消息目录独立")
try fm.createDirectory(at: Lightroom.folder, withIntermediateDirectories: true)
try Data(other.path.utf8).write(to: Lightroom.folder.appendingPathComponent("active"))
expect(Lightroom.selectedCatalog() == nil && Lightroom.active == nil, "启动及打开照片不从插件推断目录")
Lightroom.selectCatalog(catalog)
expect(Lightroom.selectedCatalog() == catalog && Lightroom.active == catalog, "仅接受明确选择的目录")
LibrarySettings.reset()
expect(Lightroom.selectedCatalog() == nil && Lightroom.active == nil, "撤销目录后不自动连接插件报告的其他目录")
print("PASS · Lightroom 目录须由用户自行指定")

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let db = try Ratings(support.appendingPathComponent("ratings.sqlite"))
let browser = Browser(db)
func waitForPhotos(_ browser: Browser = browser) {
    let deadline = Date().addingTimeInterval(5)
    while (browser.scanning != nil || browser.macLoading || browser.searching) && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    expect(browser.scanning == nil && !browser.macLoading && !browser.searching, "打开照片超时")
}
let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let jpeg = image.representation(using: .jpeg, properties: [:])!
try checkPhotoSetLinks(temporary, jpeg: jpeg)
try checkPhotoSetOrganizer(temporary, jpeg: jpeg)
try checkPhotoSetCovers(temporary, jpeg: jpeg)
try checkPreparedPhotoSets(temporary, jpeg: jpeg)
try checkPhotoSetWall(temporary, jpeg: jpeg)
try checkPhotoSetPages(temporary, jpeg: jpeg)
try testUnverifiedNAS(temporary)
try testLocalBackfill(temporary, jpeg: jpeg)
try testRatedUpload(temporary, image: image.cgImage!)
try testRatedUpload(temporary, image: image.cgImage!, early: true)
try testRatedUpload(temporary, image: image.cgImage!, early: true, matrix: true)
try testRatedUpload(temporary, image: image.cgImage!, early: true, paused: true)
try checkVideos(in: temporary.appendingPathComponent("video-archive"))
try checkPathPreview(in: temporary.appendingPathComponent("path-preview"), image: image.cgImage!)
try checkPathCatalog(in: temporary.appendingPathComponent("path-catalog"), jpeg: jpeg)
try checkImportPhotos(in: temporary.appendingPathComponent("archive"), image: image.cgImage!)
try checkGroupTransfers(in: temporary.appendingPathComponent("transfers"))
try testVisibleThumbnails(in: temporary, jpeg: jpeg)
try testFolderPreviewRefresh(in: temporary, jpeg: jpeg)
try fm.createDirectory(at: defaultTarget, withIntermediateDirectories: true)
try jpeg.write(to: defaultTarget.appendingPathComponent("未选中的照片.jpg"))
browser.loadMac()
waitForPhotos()
expect(browser.scopePhotos.isEmpty && browser.mac.photos.isEmpty && browser.mac.warnings.isEmpty,
       "没有明确选择接收目录时，不扫描其中的照片，也不催促连接 Lightroom")
expect(app.modalWindow == nil, "空图库不会弹出设置")
print("PASS · 默认接收目录不会隐式加入图库")

browser.startLibrary()
waitForPhotos()
expect(browser.welcomesSelection && browser.current == nil && browser.taskCount == 0 &&
       app.modalWindow == nil && browser.mac.requestedCatalog == nil, "在主窗口等待用户选择")
print("PASS · 首次启动停留在主窗口，无弹窗或后台选片任务")
try checkFolderTree(temporary, jpeg: jpeg)
try testGemmaSearch(temporary, jpeg: jpeg)
try checkSmartAlbums(in: temporary, image: image.cgImage!)
try testBrowseRatings(in: temporary)
try checkSetPicker(in: temporary)
testPreviewCacheID(in: temporary)

let photos = temporary.appendingPathComponent("样片", isDirectory: true)
try fm.createDirectory(at: photos, withIntermediateDirectories: true)
let chosen = photos.appendingPathComponent("A.JPG")
try jpeg.write(to: chosen)
try jpeg.write(to: photos.appendingPathComponent("B.JPG"))
try Data("RAW".utf8).write(to: photos.appendingPathComponent("A.ARW"))
try Data("sidecar".utf8).write(to: photos.appendingPathComponent("A.xmp"))
Lightroom.selectCatalog(catalog)
try browser.openSource(chosen)
waitForPhotos()
expect(browser.current?.files == ["A.JPG"] && browser.scopePhotos.count == 1 &&
       browser.current?.evidence == nil && browser.current?.browseID != nil && !browser.grid,
       "单张打开不读取整份摘要、相邻照片或同名配对文件")
expect(browser.mac.requestedCatalog == nil && browser.transfers.jobs.isEmpty &&
       browser.sharedCheckpoint == nil && browser.taskCount == 0, "打开单张不触发 Lightroom、传输和同步")
expect(browser.copyStatus(browser.current!) == "单张 · 原片只读", "打开单张仍提示原片只读")
browser.rate(4)
let saved = try Data(contentsOf: chosen)
expect(saved == jpeg && browser.current.map(db.value) == 4, "打分只改变 Luma 2 中的记录")
browser.refresh()
waitForPhotos()
expect(browser.current?.files == ["A.JPG"] && browser.list.count == 1 &&
       browser.current.map(db.value) == 4 && browser.current?.evidence == nil,
       "刷新仍只访问用户选择的文件，保留即时评分")
print("PASS · 打开和刷新单张时保留独立评分，不扩展到相邻照片或同名配对文件")

let savedPhoto = photos.appendingPathComponent("原件")
try fm.moveItem(at: chosen, to: savedPhoto)
try fm.createDirectory(at: chosen, withIntermediateDirectories: false)
try jpeg.write(to: chosen.appendingPathComponent("不应打开.jpg"))
let reopened = Browser(try Ratings(db.url))
reopened.startLibrary()
waitForPhotos(reopened)
expect(reopened.current == nil && reopened.mac.requestedCatalog == nil && reopened.status == "所选照片不可读",
       "同路径换入文件夹时不能扩大单张访问范围")
try fm.moveItem(at: chosen, to: temporary.appendingPathComponent("已移出"))
try fm.moveItem(at: savedPhoto, to: chosen)
try browser.openSource(photos)
waitForPhotos()
expect(browser.library.count == 2 && browser.current?.files == ["A.ARW","A.JPG","A.xmp"] &&
       browser.mac.requestedCatalog == nil && browser.transfers.jobs.isEmpty, "明确选择文件夹后才按照片组装配文件")
expect(browser.current?.browseID != nil && browser.currentSource?.page == nil &&
       browser.scannedSource == nil && browser.workspace == nil,
       "首次选择本机文件夹同样直接显示原片列表，不读取整份 RAW 或扫描子目录")
expect(browser.copyStatus(browser.current!) == nil && Filter.unchecked.accepts(browser.current!, db),
       "普通来源没有备份记录时不加核验提示，仍按未核验筛选")
expect(browser.toolbarSummary == "2 组 · 可迁移 2", "未筛选时简洁显示总数和可迁移数")
expect((try? browser.openSource(photos.appendingPathComponent("A.xmp"))) == nil &&
       browser.library.count == 2, "拒绝附属文件且保留之前的图库")
print("PASS · 关闭并重开时不把同路径文件夹当作已授权的单张，明确选择文件夹后才组装配对")

do {
    let view = Browser(try Ratings(db.url))
    view.setFrameSize(NSSize(width: 1010, height: 640))
    view.infoOpen = true
    view.keepBothSidebars = true
    view.list = browser.list
    view.resultCounts = SearchCounts(offline: 1, migratable: 1)
    expect(view.toolbarSummary == "2 组 · 离线 1 · 可迁移 1", "标题保留离线数量")
    view.filter = .unchecked
    expect(view.toolbarSummary == view.searchSummary && view.copyStatus(view.current!) == "尚未核验",
           "明确按未核验筛选时保留筛选详情和状态")
    view.filter = .all
    func controls(_ count: Int, _ shot: Shot = browser.current!) -> Data {
        view.list = Array(repeating: shot, count: count)
        view.index = 412
        expect(view.width == 476, "最小窗口同时显示来源和照片信息栏")
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1010, pixelsHigh: 56,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        box(R(x: 0, y: 0, width: 1010, height: 56), bg)
        view.hits.removeAll()
        view.drawControls(shot, 0)
        NSGraphicsContext.restoreGraphicsState()
        let buttons = view.hits.map { $0.0 }
        for (i, button) in buttons.enumerated() {
            expect(!buttons.dropFirst(i + 1).contains(where: button.intersects), "文件名和各选片控件点击区域互不重叠")
        }
        return Data(bytes: image.bitmapData!, count: image.bytesPerPlane)
    }
    expect(controls(413) != controls(414), "选到第 413 张时，总数的最后一位仍可见")
    let pair = assemble([["260101", "外景拍摄晚场_IMG_0412.jpg", "外景拍摄晚场_IMG_0413.jpg"]], root: photos.path)
    expect(controls(413, pair[0]) != controls(413, pair[1]), "长文件名保留尾部编号，连续选片可分辨相邻照片")
    view.layoutSubtreeIfNeeded()
    let field = view.searchField
    let placeholder = field.placeholderString ?? ""
    let required = (placeholder as NSString).size(withAttributes: [.font: field.font!]).width
    let available = (field.cell as! NSSearchFieldCell).searchTextRect(forBounds: field.bounds).width
    expect(placeholder.contains("⌘F") && required <= available, "最小窗口搜索框完整显示快捷键")
    print("PASS · 两侧栏同时打开时显示照片总数，点击文件名不切图")
}

browser.loadMac(catalog: nil, roots: [photos])
waitForPhotos()
expect(browser.mac.photos.count == 2 && browser.mac.photos.allSatisfy { $0.browseID != nil && $0.evidence == nil },
       "本机图库也只用文件版本打开，不在冷启动计算每组 RAW 摘要")
print("PASS · 已拷到 Mac 不预先读取每组原片内容")

let missing = temporary.appendingPathComponent("未挂载")
var remote = LibrarySettings()
remote.source = missing.path
remote.name = "外景归档"
remote.address = "smb://studio.invalid/RemoteAlbums"
LibrarySettings.reset()
remote.save()
let offline = Browser(try Ratings(db.url))
offline.startLibrary()
waitForPhotos(offline)
expect(offline.sourceTitle == "外景归档" && offline.status.contains("离线") && offline.root == missing.path &&
       offline.taskCount == 0 && !offline.online && offline.mac.requestedCatalog == nil &&
       app.modalWindow == nil && !fm.fileExists(atPath: missing.path),
       "来源未挂载时保留别名和路径，不联网、不创建替代目录或显示设置弹窗")
print("PASS · 未挂载时保留旧来源，启动停留在离线状态")
expect(offline.accessibilityLabel()?.contains("外景归档") == true &&
       offline.accessibilityLabel()?.contains("⌘K") == true, "离线时说明哪一个来源未连接以及连接方式")

LibrarySettings.reset()
prefs.removeObject(forKey: "checkedOriginalSource")
let archive = temporary.appendingPathComponent("归档", isDirectory: true)
let shoot = archive.appendingPathComponent("260103", isDirectory: true)
let second = archive.appendingPathComponent("260102-外景", isDirectory: true)
let evening = second.appendingPathComponent("拍摄/夜场", isDirectory: true)
try fm.createDirectory(at: evening, withIntermediateDirectories: true)
try jpeg.write(to: evening.appendingPathComponent("夜场.jpg"))
for name in ["#recycle", ".luma-临时", ".隐藏"] {
    let hidden = second.appendingPathComponent(name, isDirectory: true)
    try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
    try jpeg.write(to: hidden.appendingPathComponent("跳过.jpg"))
}
try fm.createDirectory(at: shoot, withIntermediateDirectories: true)
try jpeg.write(to: archive.appendingPathComponent("封面.jpg"))
try jpeg.write(to: shoot.appendingPathComponent("A.jpg"))
try jpeg.write(to: shoot.appendingPathComponent("B.jpg"))
let archiveShare = "smb://studio.invalid/Archive"
LibrarySettings.inheritSourceIfNeeded { ["root": archive.path, "sourceName": "按需打开", "smbAddress": archiveShare] }
let oldNames = support.deletingLastPathComponent().appendingPathComponent("Luma", isDirectory: true)
    .appendingPathComponent(indexURL(archive.path).lastPathComponent)
try fm.createDirectory(at: oldNames.deletingLastPathComponent(), withIntermediateDirectories: true)
let hintRows: Snapshot = [["260103/../260102", "不应访问.jpg"], ["260103", "B.jpg", "A.jpg"]]
let legacyBytes = try JSONEncoder().encode(hintRows)
try legacyBytes.write(to: oldNames)
let hint = SourceFolder.firstScreen(root: archive.path, requested: "260103", directory: db.directory,
                                    limit: 1, cached: [:], flag: StopFlag())
expect(hint?.photos.count == 1 && hint?.photos.first?.main == "A.jpg" &&
       hint?.photos.first?.browseID != nil && hint?.photos.first?.evidence == nil &&
       (try? Data(contentsOf: oldNames)) == legacyBytes,
       "旧版同根名称索引可定位首张，仅按当前原片版本选片，不写旧版索引或推断内容身份")
print("PASS · 只读同一来源的旧版名称索引，首屏按需检查当前文件")
let browsing = Browser(try Ratings(db.url))
let window = NSWindow(contentRect: R(x: 0, y: 0, width: 1010, height: 640),
                      styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
window.contentView = browsing
window.makeFirstResponder(browsing)
func sourceKey(_ key: UInt16, flags: NSEvent.ModifierFlags = .option) {
    browsing.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
        timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "",
        charactersIgnoringModifiers: "", isARepeat: false, keyCode: key)!)
}
func drawBrowser() {
    browsing.layoutSubtreeIfNeeded()
    let image = browsing.bitmapImageRepForCachingDisplay(in: browsing.bounds)!
    browsing.cacheDisplay(in: browsing.bounds, to: image)
}
func clickFolder(_ folder: URL, wait: Bool = true) {
    drawBrowser()
    for y in stride(from: 150, to: Int(browsing.bounds.height), by: 8) {
        let point = browsing.convert(NSPoint(x: 72, y: y), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        guard browsing.menu(for: event(.rightMouseDown))?.items.contains(where: {
            $0.title.hasSuffix(" · " + folder.path)
        }) == true else { continue }
        browsing.mouseDown(with: event(.leftMouseDown))
        if wait { waitForPhotos(browsing) }
        return
    }
    expect(false, "侧栏没有可点击的目录 · " + folder.lastPathComponent)
}
func clickFooter(_ fromRight: CGFloat) {
    drawBrowser()
    let point = NSPoint(x: browsing.bounds.maxX - fromRight, y: browsing.bounds.maxY - 16)
    browsing.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: browsing.convert(point, to: nil),
        modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
        eventNumber: 0, clickCount: 1, pressure: 1)!)
    waitForPhotos(browsing)
}
browsing.startLibrary()
waitForPhotos(browsing)
expect(!browsing.unified && !browsing.onMac && browsing.workspace == nil && browsing.sidebar > 0,
       "沿用来源直接显示有侧栏的照片来源，不用目录选择页盖住选片")
expect(browsing.sourceFolder?.relative == "260103" && browsing.current?.main == "A.jpg" &&
       browsing.library.count == 2 && browsing.current?.browseID != nil && browsing.current?.evidence == nil &&
       browsing.scannedSource == nil && app.modalWindow == nil && !browsing.job.contains("核验"),
       "优先打开最新日期的首张照片，不等待整组摘要，也不误选根目录封面")
drawBrowser()
let previewDeadline = Date().addingTimeInterval(3)
while browsing.current.flatMap({ browsing.pipe.get($0, .view) }) == nil && Date() < previewDeadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
}
expect(browsing.current.flatMap { browsing.pipe.get($0, .view) } != nil, "冷启动可直接看到预览")
print("PASS · 沿用来源启动即打开最新日期首张，不扫描全库或等待内容摘要")
let beforeTasks = browsing.current?.id
let tasksButton = browsing.sidebarTaskButton
expect(browsing.bounds.contains(tasksButton) && tasksButton.minY > browsing.searchEntry.maxY &&
       browsing.folderRows.allSatisfy { $0.0.maxY < tasksButton.minY },
       "后台任务固定在文件夹树下方，不挤占顶部搜索和目录")
if let path = ProcessInfo.processInfo.environment["LUMA_TEST_SIDEBAR_PNG"] {
    let saved = browsing.remoteBadge
    defer { browsing.remoteBadge = saved }
    browsing.remoteBadge = (running: 2, issues: false)
    let rect = R(x: 0, y: 0, width: browsing.sidebar, height: browsing.bounds.height)
    let sidebar = browsing.bitmapImageRepForCachingDisplay(in: rect)!
    browsing.cacheDisplay(in: rect, to: sidebar)
    try sidebar.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}
browsing.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown,
    location: browsing.convert(NSPoint(x: tasksButton.midX, y: tasksButton.midY), to: nil), modifierFlags: [], timestamp: 0,
    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
drawBrowser()
expect(browsing.workspace?.title == "后台任务", "最小窗口左栏常驻后台任务，打开独立主页面")
sourceKey(53, flags: [])
expect(browsing.workspace == nil && browsing.current?.id == beforeTasks && browsing.sourceFolder?.relative == "260103",
       "退出任务总览保留当前目录和照片")
try fm.moveItem(at: oldNames, to: temporary.appendingPathComponent("旧索引.json"))
let ownHint = SourceFolder.firstScreen(root: archive.path, requested: "260103", directory: db.directory,
                                      limit: 2, cached: [:], flag: StopFlag())
expect(ownHint?.photos.map(\.main) == ["A.jpg", "B.jpg"] && ownHint?.photos.allSatisfy { $0.evidence == nil } == true,
       "重开只需本版的目录提示，不能把文件名当成已核验原片")
print("PASS · 重开时使用自己的日期缓存，独立于旧版名称索引")
let quick = Browser(try Ratings(db.url))
var namesBeforeVersions = false, ratedDuringOpen = false
func rateFirstScreen() {
    guard quick.scanning != nil else { return }
    if quick.list.map(\.main) == ["A.jpg", "B.jpg"], quick.library.isEmpty {
        namesBeforeVersions = quick.list.allSatisfy { !$0.canRate } && quick.candidates(.all).photos.isEmpty
    }
    if quick.current?.main == "A.jpg", quick.current?.canRate == true, quick.list.count > 1 {
        ratedDuringOpen = true
        quick.rate(5, advance: true)
        quick.toggleZoom()
        return
    }
    DispatchQueue.main.async { rateFirstScreen() }
}
quick.startLibrary()
rateFirstScreen()
waitForPhotos(quick)
expect(namesBeforeVersions, "首张核对前即可按本机路径显示完整顺序，不能据此评分或迁移")
expect(ratedDuringOpen && quick.current?.main == "B.jpg" &&
       quick.list.first.map(quick.db.value) == 5 && quick.current?.evidence == nil,
       "目录仍在更新时首屏可用，打星后前进不会被稍后返回的全目录覆盖")
expect(quick.zoom, "更新到完整目录时保留当前照片的放大位置")
quick.undo()
expect(quick.current?.main == "A.jpg" && quick.current.map(quick.db.value) == 0,
       "更新完成后仍能撤销首屏评分")
print("PASS · 缓存首屏可立即评分、前进，后台刷新保留位置和撤销记录")
browsing.toggleInfo()
expect(browsing.showInfo && browsing.sidebar > 0, "最小窗口打开照片信息时不能挤掉日期栏")
sourceKey(48, flags: [])
expect(browsing.sidebar == 0, "Tab 仍可手动收起侧栏")
sourceKey(48, flags: [])
expect(browsing.sidebar > 0, "再次按 Tab 可还原日期栏")
browsing.toggleInfo()
print("PASS · 最小窗口打开信息栏时仍可切日期，Tab 保持原有操作")

for i in 1...40 { try jpeg.write(to: shoot.appendingPathComponent(String(format: "P%03d.jpg", i))) }
try Data("RAW".utf8).write(to: shoot.appendingPathComponent("P040.ARW"))
try Data("XMP".utf8).write(to: shoot.appendingPathComponent("P040.xmp"))
let nested = shoot.appendingPathComponent("其他", isDirectory: true)
try fm.createDirectory(at: nested, withIntermediateDirectories: false)
try jpeg.write(to: nested.appendingPathComponent("子目录.jpg"))
// Exercise the explicit single-level picker independently from subtree navigation.
browsing.selectSourceFolder("260103")
waitForPhotos(browsing)
expect(browsing.sourceFolder?.photos.count == 42 && browsing.workspace == nil && !window.isVisible,
       "按层浏览打开对应首屏，仍在主窗口选片")
let switchAway = StopFlag()
var openedFirst = false
let stoppedHint = SourceFolder.firstScreen(root: archive.path, requested: "260103", directory: db.directory,
                                          limit: 9, cached: [:], flag: switchAway) { first in
    openedFirst = first.photos.map(\.main) == ["A.jpg"] && first.photos.first?.browseID != nil
    switchAway.stop()
}
expect(openedFirst && stoppedHint == nil, "核对首张后即可显示，立即换目录应停止后续预读")
let laterHint = SourceFolder.firstScreen(root: archive.path, requested: "260103", directory: db.directory,
                                        limit: 2, cached: [:], flag: StopFlag(), resume: browsing.library[38].id)
expect(laterHint?.photos.map(\.main) == ["P037.jpg", "P038.jpg"],
       "上次选到第 39 组也能直接核对所选照片和下一张，不必等整层目录")
do {
    let picker = Browser(try Ratings(db.url))
    picker.root = archive.path
    picker.sourceFolder = browsing.sourceFolder
    picker.scanning = StopFlag()
    guard let hint = laterHint else { throw TestError("缺少中段名称索引") }
    picker.showSource(SourceSelection(folder: hint, page: nil, firstScreen: true),
                      visible: hint.photos, receipts: [:], preserving: false, resume: hint.photos[0].id)
    expect(picker.index == 38 && picker.current?.main == "P037.jpg", "恢复中间照片不截断前面的照片")
    picker.select(37)
    expect(picker.current?.canRate == false && picker.candidates(.current).photos.isEmpty &&
           picker.candidates(.all).photos.allSatisfy { $0.canRate },
           "尚未核对的名称只供导航，不能打星或迁移")
    let deadline = Date().addingTimeInterval(2)
    while picker.current?.browseID == nil && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(picker.current?.main == "P036.jpg" && picker.current?.browseID != nil && picker.scanning != nil,
           "从中段往前翻按需核对选中照片，无需等待整个文件夹")
    picker.rate(3)
    expect(picker.current.map(picker.db.value) == 3 && picker.db.value(browsing.library[38]) == 0,
           "前翻时评分只属于核对过的新位置")
    picker.undo()
    picker.refresh()
    expect(picker.scanning == nil && picker.list.allSatisfy { $0.canRate } &&
           picker.current?.main == "P036.jpg" && picker.current.map(picker.db.value) == 0,
           "停止更新后保留已核对的照片、选择和撤销结果，不留下无法打开的名称")
    print("PASS · 还没读完整个文件夹就能从中段前翻、打星和撤销，停止后仅保留已核对的照片")
}
let requestedViews = Array(browsing.library.prefix(9))
let fastSwitch = Browser(try Ratings(db.url))
fastSwitch.library = requestedViews
fastSwitch.recount()
fastSwitch.rebuild()
for number in requestedViews.indices {
    fastSwitch.select(number)
    fastSwitch.pipe.update(fastSwitch.list, fastSwitch.index, 1, [], false, false)
    expect(fastSwitch.index == number && fastSwitch.current?.id == requestedViews[number].id &&
           fastSwitch.pipe.get(requestedViews[number], .view) == nil, "未解码时也应立即换片并更新编号")
}
fastSwitch.pipe.update([], 0, 1, [], false, false)
let indexed = Browser(try Ratings(db.url))
var jumpedDuringOpen = false
func jumpDuringOpen() {
    guard indexed.scanning != nil else { return }
    if indexed.currentSource?.firstScreen == true, indexed.list.count == 42, indexed.library.count >= 9 {
        for _ in 0..<11 {
            indexed.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: 124)!)
        }
        jumpedDuringOpen = indexed.current?.main == "P010.jpg"
        expect(indexed.list.prefix(12).allSatisfy { $0.canRate } && indexed.library.count < 42,
               "冷目录枚举前已备好默认预读窗口之外的相邻照片版本")
        return
    }
    DispatchQueue.main.async { jumpDuringOpen() }
}
prefs.set(browsing.library[0].id, forKey: indexed.lastKey)
indexed.startLibrary()
jumpDuringOpen()
waitForPhotos(indexed)
expect(jumpedDuringOpen && indexed.current?.main == "P010.jpg" && indexed.current?.browseID != nil,
       "已知文件名的日期不等九张高清预览或目录刷新就能连续选到第十二张，刷新后仍选中它")
print("PASS · 目录核对期间可越过预读窗口，刷新后仍选中原片")
for _ in 0..<32 { sourceKey(124, flags: []) }
expect(browsing.current?.main == "P031.jpg" && browsing.list.count == 42 && browsing.currentSource?.page == nil &&
       browsing.scanning == nil && browsing.workspace == nil, "方向键连续跨过 32 组边界，不弹出分页选择")
browsing.swipeDelta(-78, 0, phase: .began, momentum: [], time: 1)
browsing.swipeDelta(0, 0, phase: .ended, momentum: [], time: 1.1)
expect(browsing.current?.main == "P032.jpg", "触控板也能在同一范围连续选片")
print("PASS · 直接打开日期可连续看完整层，不用手动翻页")
let added = shoot.appendingPathComponent("Z.jpg")
try jpeg.write(to: added)
browsing.toggleZoom()
browsing.offset = NSPoint(x: 7, y: 15)
let scrollBeforeRefresh = browsing.gridY
browsing.refresh()
waitForPhotos(browsing)
expect(browsing.library.count == 43 && browsing.current?.main == "P032.jpg" &&
       browsing.currentSource?.folder.relative == "260103" && browsing.workspace == nil,
       "刷新来源会更新当前日期的照片，保持所选照片且不打开范围选择器")
expect(browsing.zoom && browsing.offset == NSPoint(x: 7, y: 15) && browsing.gridY == scrollBeforeRefresh,
       "同日期刷新后当前图仍在时保留放大、平移和网格位置")
browsing.toggleZoom()
try fm.moveItem(at: added, to: temporary.appendingPathComponent("移出.jpg"))
browsing.refresh()
waitForPhotos(browsing)
expect(browsing.library.count == 42 && browsing.current?.main == "P032.jpg", "移出文件后刷新同样定位原片")
print("PASS · 刷新时更新日期与照片，仍定位当前选片")
browsing.select(30)
for _ in 0..<4 { sourceKey(21, flags: .shift) }
expect(browsing.current?.main == "P033.jpg" && browsing.library[30...33].allSatisfy {
    browsing.db.value($0) == 4 && $0.evidence == nil
} && browsing.scanning == nil, "连按评分后前进立即跨过原分页边界，不阻塞或串到下一张")
browsing.undo()
expect(browsing.current?.main == "P032.jpg" && browsing.current.map(browsing.db.value) == 0,
       "撤销仍回到最后评分的照片")
print("PASS · 连续评分后前进与撤销跨过原分页边界")
try browsing.openSourcePage(0)
browsing.showUnifiedLibrary()
waitForPhotos(browsing)
expect(browsing.unified && browsing.library.count == 42 && browsing.scanning == nil,
       "切换到合并视图后，先前未完成的来源请求不能抢回当前视图")
browsing.switchLibrary(false)
try browsing.openSourcePage(0)
waitForPhotos(browsing)
expect(browsing.library.count == 32 && browsing.library.allSatisfy { $0.evidence == nil && $0.browseID != nil } &&
       browsing.current?.main == "A.jpg" && browsing.scannedSource == nil && !browsing.unified,
       "只读取前 32 组文件版本，不读原片摘要或标记为全库扫描")
sourceKey(124)
waitForPhotos(browsing)
expect(browsing.library.count == 10 && browsing.current?.main == "P031.jpg" &&
       browsing.library.last?.main == "P040.ARW" && browsing.scannedSource == nil &&
       browsing.sourceFolder?.relative == "260103" && browsing.workspace == nil &&
       browsing.accessibilityLabel()?.contains("33–42") == true &&
       browsing.accessibilityLabel()?.contains("第 2 / 2 页") == true,
       "⌥→ 在同一子目录只加载下页的 10 组，并说明页码和范围")
sourceKey(124)
expect(browsing.current?.main == "P031.jpg" && browsing.scanning == nil, "末页不绕回或改选下一组")
sourceKey(123)
waitForPhotos(browsing)
expect(browsing.current?.main == "A.jpg" && browsing.scopePhotos.count == 32 &&
       browsing.accessibilityLabel()?.contains("第 1 / 2 页") == true &&
       !window.isVisible && app.modalWindow == nil, "⌥← 返回第一页，不打开其他窗口")
print("PASS · 直接翻页保留所在子目录和本层的照片组范围")
clickFolder(second)
expect(browsing.current?.main == "夜场.jpg" && browsing.current?.folder == evening.path && browsing.list.count == 1 &&
       browsing.workspace == nil, "日期没有直接照片时一键定位到拍摄子目录，保留带后缀的日期")
browsing.applyExclusions([second.path])
browsing.rate(5)
expect(browsing.current.map(browsing.db.value) == 5 && browsing.candidates(.all).photos.isEmpty &&
       browsing.candidates(.current).photos.count == 1, "排除日期覆盖嵌套场次，保留浏览和手动单张")
browsing.setFilter(.rated)
expect(browsing.list.isEmpty, "来源已排除日期不参与评分筛选")
browsing.applyExclusions([])
print("PASS · 来源旧排除规则在深层场次继续生效")
browsing.setFilter(.all)
clickFolder(nested)
expect(browsing.current?.main == "子目录.jpg" && browsing.current?.folder == nested.path &&
       browsing.workspace == nil, "翻页后侧栏仍可切换到同一天的另一场次")
clickFolder(shoot, wait: false)
clickFolder(nested, wait: false)
clickFolder(shoot)
expect(browsing.list.count == 43 && browsing.list.contains { $0.main == "A.jpg" } &&
       browsing.list.contains { $0.main == "子目录.jpg" } && browsing.workspace == nil,
       "连续切换时只保留最后选中的目录及其全部子目录")
let subtreeOrder = browsing.list.map(\.id)
browsing.switchMode(true)
drawBrowser()
browsing.switchMode(false)
drawBrowser()
expect(browsing.list.map(\.id) == subtreeOrder, "网格与胶片栏切换时跨目录顺序不变")
print("PASS · 左栏单选父目录跨层级连续浏览，排除隐藏文件及回收站")
browsing.switchLibrary(false)
waitForPhotos(browsing)
browsing.selectSourceFolder("260103")
waitForPhotos(browsing)
try browsing.openSourcePage(0)
waitForPhotos(browsing)
sourceKey(124, flags: [])
expect(browsing.current?.main == "B.jpg", "普通方向键仍切换单张")
sourceKey(0)
expect(browsing.scanning != nil && browsing.current?.main == "B.jpg" &&
       browsing.accessibilityLabel()?.contains("停止") == true, "读取目录时保留选片，并提供停止入口")
sourceKey(53, flags: [])
expect(browsing.scanning == nil && browsing.job.isEmpty && browsing.current?.main == "B.jpg" &&
       browsing.scopePhotos.count == 32 && browsing.scannedSource == nil,
       "停止读取不会用部分结果替换原先的选片")
print("PASS · Esc 中止整层加载，保留已加载页和所选照片")
let sidecar = shoot.appendingPathComponent("P040.xmp")
try Data().write(to: sidecar)
sourceKey(0)
waitForPhotos(browsing)
expect(browsing.current?.main == "A.jpg" && browsing.scopePhotos.count == 42 &&
       browsing.scopePhotos.last?.evidence == nil && browsing.notice.isEmpty,
       "附属文件暂时不可用不阻塞整层看图，也不产生核验凭据")
try Data("XMP".utf8).write(to: sidecar)
try browsing.openSourcePage(0)
waitForPhotos(browsing)
sourceKey(124, flags: [])
let unavailable = temporary.appendingPathComponent("临时离线")
try fm.moveItem(at: shoot, to: unavailable)
sourceKey(124)
waitForPhotos(browsing)
expect(browsing.current?.main == "B.jpg" && browsing.scopePhotos.count == 32 &&
       browsing.sourceFolder?.relative == "260103" && !browsing.online && browsing.offlineCount == 32 &&
       browsing.migratableCount == 0 && browsing.scannedSource == nil, "翻页离线后保留原范围并标明不可迁移")
try fm.moveItem(at: unavailable, to: shoot)
sourceKey(124)
waitForPhotos(browsing)
expect(browsing.online && browsing.current?.main == "P031.jpg" && browsing.offlineCount == 0 &&
       browsing.notice.isEmpty, "重新可用后在原目录重试，移除过期的离线提醒")
sourceKey(123)
waitForPhotos(browsing)
print("PASS · 附属文件异常仍可浏览，来源离线保留上次选片，恢复后可继续翻页")
try browsing.openSourceFolder(nil)
waitForPhotos(browsing)
expect(browsing.sourceFolder?.relative == "" && browsing.workspace != nil, "可临时查看上一级目录")
sourceKey(53, flags: [])
expect(browsing.accessibilityLabel()?.contains("1–32") == true &&
       browsing.accessibilityLabel()?.contains("260103") == true, "退出文件夹选择后仍显示原来加载的子目录范围")
clickFooter(320) // 下一页
expect(browsing.current?.main == "P031.jpg" && browsing.sourceFolder?.relative == "260103",
       "状态栏翻页沿用实际加载的照片目录")
clickFooter(396) // 上一页
expect(browsing.current?.main == "A.jpg" && !window.isVisible && app.modalWindow == nil,
       "最小窗口的状态栏可直接返回上一页")
print("PASS · 离屏窄窗状态栏操作保持原目录")
expect(browsing.candidates(.all).photos.count == 32, "批量仅包含已加载页")
browsing.setFilter(.pairs)
expect(browsing.list.isEmpty, "第一页不能筛出第二页的配对")
clickFooter(228) // 浏览本层全部
expect(browsing.scopePhotos.count == 42 && browsing.scopePhotos.allSatisfy { $0.folder == shoot.path && $0.evidence == nil && $0.browseID != nil } &&
       browsing.scopePhotos.last?.files == ["P040.ARW", "P040.jpg", "P040.xmp"] &&
       browsing.scopePhotos.last?.pairedDigest == nil && browsing.scannedSource == nil &&
       browsing.accessibilityLabel()?.contains("本层全部") == true &&
       browsing.accessibilityLabel()?.contains("仅限已加载") == true,
       "显式浏览本层全部只装配照片组，不读子目录，也不标记为全库扫描")
browsing.setFilter(.pairs)
expect(browsing.list.count == 1 && browsing.candidates(.all).photos.first?.main == "P040.ARW",
       "浏览本层全部后，可对跨页照片组筛选并核对批量范围")
print("PASS · 浏览本层全部覆盖跨页配对，筛选与批量只使用本层")
expect((try? browsing.openSourceFolder("../")) == nil && (try? browsing.openSourcePage(2)) == nil,
       "拒绝越界路径或不存在的范围")
try browsing.openSource(chosen)
waitForPhotos(browsing)
expect(browsing.sourceTitle == "A.JPG" && browsing.scopePhotos.count == 1 &&
       LibrarySettings().address == archiveShare && prefs.string(forKey: "root") == archive.path,
       "临时打开其他照片不替换已配置的地址、来源和别名")
browsing.switchLibrary(false)
waitForPhotos(browsing)
expect(browsing.sourceFolder?.relative == "260103" && browsing.sourceTitle == "按需打开" &&
       browsing.current?.main == "A.jpg" && browsing.scannedSource == nil && browsing.workspace == nil,
       "同一窗口的 ⌘1 能直接返回刚才的子目录，原地显示照片")
print("PASS · 从单张切回原子目录，保留 SMB 地址和别名")
try browsing.openSourceFolder(nil)
waitForPhotos(browsing)
expect(browsing.sourceFolder?.relative == "" && browsing.sourceFolder?.folders == ["260103", "260102-外景"],
       "返回上一级时不再读取子目录中的照片")
print("PASS · 选定文件夹和范围后按页浏览，返回上级不扫描其他照片")
expect(browsing.workspace?.title.contains("按需打开") == true && app.modalWindow == nil,
       "文件夹入口在主窗口可见")
browsing.closeWorkspace()
browsing.showUnifiedLibrary()
browsing.switchLibrary(false)
expect(browsing.workspace == nil && !browsing.unified && browsing.current?.main == "A.jpg" &&
       browsing.currentSource?.folder.relative == "260103", "⌘1 优先回到来源侧栏和已选照片，不弹出范围选择器")
browsing.showSourceFolders()
expect(browsing.workspace != nil, "显式打开范围选择器时仍能按页选片")
print("PASS · 手动换范围可用，⌘1 直接回到来源选片")

try browsing.openSourceFolder("260103")
waitForPhotos(browsing)
let swapped = temporary.appendingPathComponent("换入")
try fm.moveItem(at: shoot, to: swapped)
try fm.createSymbolicLink(at: shoot, withDestinationURL: swapped)
try browsing.openSourcePage(0)
waitForPhotos(browsing)
expect(browsing.current?.main == "A.jpg" && !browsing.online && browsing.offlineCount == 42,
       "换成链接的目录不能继续使用，保留原有选片并标记离线")
print("PASS · 不跟随换入的文件夹链接")

let cover = archive.appendingPathComponent("封面.jpg")
try browsing.openSource(cover)
waitForPhotos(browsing)
let single = Browser(try Ratings(db.url))
single.startLibrary()
waitForPhotos(single)
expect(single.current?.main == "封面.jpg" && single.scopePhotos.count == 1 &&
       single.sourceFolder == nil && single.sourceTitle == "封面.jpg",
       "重新打开单张时仍只访问该文件")
single.switchLibrary(false)
waitForPhotos(single)
expect(single.root == archive.path && single.sourceTitle == "按需打开" &&
       single.sourceFolder?.relative == "260102-外景/拍摄/夜场" && LibrarySettings().address == archiveShare &&
       single.workspace == nil && single.current?.main == "夜场.jpg" && single.scannedSource == nil,
       "打开单张不丢失原有照片来源，按 ⌘1 后返回")
print("PASS · 单张浏览保留原有照片来源，明确切回后才读取目录")

let pairFolder = temporary.appendingPathComponent("带配对的照片", isDirectory: true)
try fm.createDirectory(at: pairFolder, withIntermediateDirectories: true)
let raw = pairFolder.appendingPathComponent("模特.arw")
let pair = pairFolder.appendingPathComponent("模特.jpg")
try Data("raw".utf8).write(to: raw)
try jpeg.write(to: pair)
let paired = try SourceFolder(root: pairFolder.path, relative: "", flag: StopFlag()).photos[0]
let fresh = paired.browsed(nil)
expect(paired.browseVersion == fresh.browseVersion && paired.browseID != nil,
       "目录返回照片组时已有和单张一致的版本，可直接显示名称与评分")
expect(fresh.evidence == nil && fresh.browseID != nil && fresh.browseID == paired.browsed(nil).browseID &&
       fresh.unidentified == false && fresh.browseVersion?.matches(fresh) == true,
       "无历史摘要的照片组只用稳定文件版本浏览，不把文件戳当成内容凭据")
let checked = fresh.identified(nil, checkGroup: true)
let reused = paired.browsed(checked.evidence)
expect(checked.evidence != nil && reused.evidence == checked.evidence && reused.browseID == nil &&
       reused.browseVersion == fresh.browseVersion, "文件版本未变时复用原先的核验结果")
try jpeg.write(to: pair, options: .atomic)
let replaced = paired.browsed(checked.evidence)
expect(replaced.browseID != nil && replaced.browseID != fresh.browseID && replaced.evidence == nil &&
       fresh.browseVersion?.matches(fresh) == false && replaced.cacheID != fresh.cacheID,
       "同路径配对图被替换后，不能复用旧身份、预览或核验结果")
print("PASS · 浏览身份按主文件与配对版本隔离，只有既有内容凭据能被复用")

let pairedPreview = temporary.appendingPathComponent("优先配对预览", isDirectory: true)
try fm.createDirectory(at: pairedPreview, withIntermediateDirectories: true)
var rafHeader = Data(repeating: 0, count: 160)
rafHeader.replaceSubrange(0..<8, with: "FUJIFILM".utf8)
rafHeader.replaceSubrange(84..<88, with: withUnsafeBytes(of: UInt32(160).bigEndian) { Data($0) })
rafHeader.replaceSubrange(88..<92, with: withUnsafeBytes(of: UInt32(jpeg.count).bigEndian) { Data($0) })
try (rafHeader + jpeg).write(to: pairedPreview.appendingPathComponent("人像.raf"))
let wide = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 8, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let wideURL = pairedPreview.appendingPathComponent("人像.jpg")
try wide.representation(using: .jpeg, properties: [:])!.write(to: wideURL)
let testPreview = try SourceFolder(root: pairedPreview.path, relative: "", flag: StopFlag()).photos[0]
let firstPicture = render(Request(shot: testPreview, quality: .view))
expect(firstPicture?.width == 16 && firstPicture?.height == 8,
       "同时有 RAW 内嵌预览和 JPG 时优先显示配对 JPG，不先读 RAW")
try jpeg.write(to: wideURL, options: .atomic)
expect(render(Request(shot: testPreview, quality: .view)) == nil,
       "浏览列表建立后换入的新图不能显示在原来版本的评分下")
print("PASS · 优先显示配对 JPG，同名换入不串图")

let mixed = temporary.appendingPathComponent("混排日期", isDirectory: true)
for name in ["260301", "20260401", "2026-05-01 人像", "20260230"] {
    let folder = mixed.appendingPathComponent(name, isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    try jpeg.write(to: folder.appendingPathComponent(name + ".jpg"))
}
try browsing.openSource(mixed)
waitForPhotos(browsing)
expect(browsing.current?.main == "2026-05-01 人像.jpg" &&
       browsing.accessibilityLabel()?.contains("2026 年 05 月 01 日") == true,
       "六位、八位和横线日期按实际日期排序并保留后缀，非法日期归到其他目录")
clickFolder(mixed.resolvingSymlinksInPath().appendingPathComponent("20260401", isDirectory: true))
expect(browsing.current?.main == "20260401.jpg" &&
       browsing.accessibilityLabel()?.contains("/20260401 · 已评分 0 / 1") == true, "八位日期仅按实际目录路径切换")
print("PASS · 不同日期写法和同名后缀按年月日选片")

let hintCheck = temporary.appendingPathComponent("缓存边界", isDirectory: true)
let hintDate = hintCheck.appendingPathComponent("260117", isDirectory: true)
try fm.createDirectory(at: hintDate, withIntermediateDirectories: true)
let original = hintDate.appendingPathComponent("V.jpg")
try jpeg.write(to: original)
let hintIndex = oldNames.deletingLastPathComponent().appendingPathComponent(indexURL(hintCheck.path).lastPathComponent)
func writeHint(_ row: [String]) throws {
    try JSONEncoder().encode([row]).write(to: hintIndex, options: .atomic)
}
func firstHint(_ day: String = "260117") -> SourceFolder? {
    SourceFolder.firstScreen(root: hintCheck.path, requested: day, directory: db.directory,
                             limit: 2, cached: [:], flag: StopFlag())
}
try writeHint(["260117", "V.jpg", "V.jpg"])
expect(firstHint() == nil, "重复的名称不能冒充两份已核对的文件")
try writeHint(["260117", "V.jpg", "V.xmp"])
expect(firstHint() == nil, "名称索引的附属文件已不存在时等待新目录，不发布过期分组")
try writeHint(["260117", "V.jpg"])
expect(firstHint()?.photos.count == 1, "原名和版本可用时可显示首屏")
let initialVersion = firstHint()?.photos.first?.browseID
try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: original.path)
let refreshedVersion = firstHint()?.photos.first
expect(refreshedVersion?.browseID != initialVersion && refreshedVersion?.browseID != nil &&
       refreshedVersion?.evidence == nil,
       "目录成员未变而 ctime 更新时，名称仍可用且取当前版本，不继承旧身份")
try jpeg.write(to: original, options: .atomic)
expect(firstHint() == nil, "旧索引写入后换图时只认新的目录结果")
let incomplete = hintDate.appendingPathComponent(TransferReceipt.name("V"))
try Data("incomplete".utf8).write(to: incomplete)
try writeHint(["260117", "V.jpg"])
expect(firstHint() == nil, "传输记录存在时不提前显示该照片组")
try writeHint(["260117/../260117", "V.jpg"])
expect(firstHint() == nil && firstHint("../260117") == nil, "缓存路径不得越过用户选择的目录")
print("PASS · 缓存遇到缺件、换图、传输或越界路径时等待当前目录")

try checkPortraitCulling(temporary, jpeg: jpeg)
try checkSourceResume(temporary, jpeg: jpeg)
try checkSharedReads(temporary, jpeg: jpeg)
try checkFolderStatistics(temporary, jpeg: jpeg)
try checkPhotoCopies(temporary, jpeg: jpeg)
try checkCopyScope(temporary, jpeg: jpeg)
try checkDateProgress(temporary, jpeg: jpeg)
try checkPreviousCopies(temporary, jpeg: jpeg)
try testAutomaticReception(temporary)
