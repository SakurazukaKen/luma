import AppKit

func testVisibleThumbnails(in temporary: URL, jpeg: Data) throws {
    try fm.createDirectory(at: OfflineThumbnails.directory, withIntermediateDirectories: true)
    let preview = OfflineThumbnails.file("temporary")
    try jpeg.write(to: preview)
    let access = AnalysisAccess(folders: [])
    expect((try? access.reference(preview)) == nil && (try? access.temporaryInput(preview)) == nil,
           "离线缩略图不可用作角色参考或临时截图")
    let root = temporary.appendingPathComponent("可见缩图")
    let day = root.appendingPathComponent("260201")
    try fm.createDirectory(at: day, withIntermediateDirectories: true)
    for number in 100...147 {
        try jpeg.write(to: day.appendingPathComponent("\(number).jpg"))
    }
    let db = try Ratings(temporary.appendingPathComponent("visible.sqlite"))
    let folder = try SourceFolder(root: root.path, relative: day.lastPathComponent, flag: StopFlag())
    folder.saveHint(directory: db.directory, requested: folder.relative)
    guard let hint = SourceFolder.firstScreen(root: root.path, requested: folder.relative,
            directory: db.directory, limit: 1, cached: [:], flag: StopFlag()) else {
        throw TestError("缺少可见缩图的首屏名称")
    }

    let view = Browser(db)
    let window = NSWindow(contentRect: R(x: 0, y: 0, width: 1010, height: 640),
                          styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    window.contentView = view
    view.root = root.path
    view.sourceFolder = hint
    view.scanning = StopFlag() // Hold back the full directory until after the paint.
    view.showSource(SourceSelection(folder: hint, page: nil, firstScreen: true),
                    visible: hint.photos, receipts: [:], preserving: false)
    view.switchMode(true)
    view.layoutSubtreeIfNeeded()
    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
    view.gridY = view.gridStep * 5
    let first = view.columns * 5
    func waitForImages(_ range: Range<Int>) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        repeat {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            if range.allSatisfy({ view.visibleThumbnail(view.list[$0]) != nil &&
                view.pipe.get(folder.photos[$0], .tile) != nil }) { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        } while Date() < deadline
        return false
    }
    expect(waitForImages(first..<(first + view.columns)),
           "滚到预读范围以外，完整目录返回前可见的照片组已有缩略图")
    expect(view.index == 0 && view.gridY == view.gridStep * 5 &&
           view.list[first].unidentified == true && !view.list[first].canRate &&
           view.library.count == 1 && view.candidates(.all).photos.count == 1,
           "预览不改变选中位置、可评分或迁移范围")
    // Both members changed since the hint. Only one has a local path preview.
    let cached = folder.photos[9]
    prefs.set("visible", forKey: "epoch." + hashName(root.path))
    try jpeg.write(to: Request(shot: cached, quality: .tile).cacheURL("visible"))
    for shot in [cached, folder.photos[12]] {
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: shot.path(shot.main))
    }
    view.switchMode(false)
    view.stripX = 112 * 8 + 16
    expect(waitForImages(8..<11) && waitForImages(13..<14), "胶片带独立滚动后也能预览")
    expect(view.visibleThumbnail(view.list[9]) != nil && view.visibleThumbnail(view.list[12]) == nil &&
           !view.list[9].canRate && !view.list[12].canRate,
           "版本不再适用时仅显示本地路径缓存，不能据此评分或读取其他原片")
    expect(view.pipe.get(folder.photos[7], .tile) == nil && view.visibleThumbnail(view.list[7]) == nil,
           "胶片带左侧完全裁掉的照片组不发起读取")
    let image = view.visibleThumbnail(view.list[8])
    view.select(8)
    expect(view.current?.canRate == false && view.candidates(.current).photos.isEmpty &&
           view.visibleThumbnail(view.list[8]) === image,
           "缩图已显示仍须先核对选中原片")
    let deadline = Date().addingTimeInterval(2)
    while view.current?.canRate != true && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    let selected = view.visibleThumbnail(view.list[8])
    expect(view.index == 8 && view.current?.canRate == true && selected != nil &&
           view.current?.cacheID == folder.photos[8].cacheID,
           "只读缩图和选中检查使用同一文件版本")
    view.scanning = nil
    let full = try SourceFolder(root: root.path, relative: folder.relative, flag: StopFlag())
    view.showSource(SourceSelection(folder: full, page: nil), visible: full.photos, receipts: [:], preserving: true)
    expect(view.index == 8 && view.visibleThumbnail(view.list[8]) === selected,
           "完整目录补齐保留选中位置和已有画面")
    window.contentView = nil
    print("PASS · 更新目录时优先显示当前网格和胶片带，预览不扩大操作范围")
}

func testFolderPreviewRefresh(in temporary: URL, jpeg: Data) throws {
    let root = temporary.appendingPathComponent("刷新缩图")
    let day = root.appendingPathComponent("260205")
    try fm.createDirectory(at: day, withIntermediateDirectories: true)
    let file = day.appendingPathComponent("A.jpg")
    try jpeg.write(to: file)
    let db = try Ratings(temporary.appendingPathComponent("refresh.sqlite"))
    let previous = try SourceFolder(root: root.path, relative: "260205", flag: StopFlag()).photos[0]
    // The previous process cached a square. The same path now holds a landscape.
    prefs.set("old", forKey: "epoch." + hashName(root.path))
    try jpeg.write(to: Request(shot: previous, quality: .tile).cacheURL("old"))
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 40, bitsPerSample: 8,
        samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    try image.representation(using: .jpeg, properties: [:])!.write(to: file, options: .atomic)
    func open() -> Browser {
        let view = Browser(db)
        view.root = root.path
        view.load(checkShared: false)
        waitForPhotos(view)
        return view
    }
    func size(_ view: Browser) throws -> NSSize {
        guard let shot = view.current, shot.id == previous.id else { throw TestError("刷新丢失所选照片") }
        view.pipe.update(view.list, view.index, 1, [view.index], false, true)
        let deadline = Date().addingTimeInterval(2)
        while view.visibleThumbnail(shot) == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard let image = view.visibleThumbnail(shot) else { throw TestError("没有显示所选照片的缩图") }
        return image.size
    }
    let browser = open()
    let initial = try size(browser)
    expect(initial.width == initial.height, "日常打开日期保留已有路径预览")
    browser.load(true, checkShared: false)
    waitForPhotos(browser)
    let maintained = try size(browser)
    expect(maintained == initial, "后台重读目录保留已有路径预览")
    browser.refresh()
    waitForPhotos(browser)
    let actual = try size(browser)
    expect(actual.width > actual.height, "手动刷新日期后丢弃上次运行保留的同名旧预览")
    let reopened = try size(open())
    expect(reopened.width > reopened.height, "手动刷新后再次打开仍显示替换后的原片")
    print("PASS · 日期浏览主动刷新可清除上次运行留下的同名旧缩图")
}
