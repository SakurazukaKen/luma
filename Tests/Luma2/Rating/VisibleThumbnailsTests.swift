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
    try checkThumbnailScrollbars(view, window: window, bitmap: bitmap)
    window.contentView = nil
    print("PASS · 更新目录时优先显示当前网格和胶片带，预览不扩大操作范围")
}

private func checkThumbnailScrollbars(_ view: Browser, window: NSWindow, bitmap: NSBitmapImageRep) throws {
    func mouse(_ type: NSEvent.EventType, _ point: NSPoint, clicks: Int = 1) {
        let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
            clickCount: clicks, pressure: 1)!
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        default: preconditionFailure()
        }
    }
    let index = view.index, checked = Set([view.list[index].cacheID])
    view.checkedPhotos = checked
    for horizontal in [false, true] {
        view.switchMode(!horizontal)
        view.gridY = 0
        view.stripX = 0
        view.layoutSubtreeIfNeeded()
        view.cacheDisplay(in: view.bounds, to: bitmap)
        if horizontal { view.zoom = true; view.offset = NSPoint(x: 17, y: 23) }
        let pan = view.offset
        guard let bar = view.thumbnailScrollbar, bar.horizontal == horizontal, bar.maxOffset > 0 else {
            throw TestError(horizontal ? "胶片带缺少横向滚动条" : "网格缺少纵向滚动条")
        }
        var offset: CGFloat { horizontal ? view.stripX : view.gridY }
        let thumb = bar.thumb, hit = bar.hitRect
        // Grab a quarter of the way along the thumb to catch jumps to its centre.
        let point = horizontal ? NSPoint(x: thumb.minX + thumb.width / 4, y: thumb.midY)
                               : NSPoint(x: thumb.midX, y: thumb.minY + thumb.height / 4)
        let middle = horizontal ? NSPoint(x: hit.midX - thumb.width / 4, y: point.y)
                                : NSPoint(x: point.x, y: hit.midY - thumb.height / 4)
        let end = NSPoint(x: hit.maxX + 100, y: hit.maxY + 100)
        let start = NSPoint(x: hit.minX - 100, y: hit.minY - 100)
        mouse(.leftMouseDown, point, clicks: 2)
        expect(view.grid == !horizontal && offset == 0, "双击滚动柄不切换模式或跳转")
        mouse(.leftMouseUp, point)
        mouse(.leftMouseDown, point)
        mouse(.leftMouseDragged, middle)
        expect(abs(offset - bar.maxOffset / 2) < 0.01, "拖到中点保留抓取位置")
        mouse(.leftMouseDragged, end)
        expect(offset == bar.maxOffset, "拖出末端停在最后一屏")
        mouse(.leftMouseDragged, start)
        expect(offset == 0, "反向拖出起点回到第一屏")
        mouse(.leftMouseUp, start)
        expect(view.index == index && view.checkedPhotos == checked && view.offset == pan &&
               view.zoom == horizontal, "滚动缩略图保留选片、勾选和放大位置")
        mouse(.leftMouseDragged, end)
        expect(offset == 0, "松开后拖动不再驱动滚动条")
    }
    view.list = [view.list[index]]
    view.index = 0
    for grid in [false, true] {
        view.switchMode(grid)
        view.cacheDisplay(in: view.bounds, to: bitmap)
        expect((view.thumbnailScrollbar?.maxOffset ?? 0) == 0, "内容不足一屏时没有可拖动的滚动条")
    }
    print("PASS · 网格与胶片带滚动条支持拖动，保留选片和放大位置")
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
