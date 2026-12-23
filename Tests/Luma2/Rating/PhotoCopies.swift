import AppKit

func checkPhotoCopies(_ parent: URL, jpeg: Data) throws {
    let root = parent.appendingPathComponent("核验副本")
    let local = root.appendingPathComponent("Mac/260210")
    let nas = root.appendingPathComponent("NAS/260210")
    for folder in [local, nas] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let bitmap = NSBitmapImageRep(data: jpeg)!.cgImage!
    func writePair(_ image: CGImage, to url: URL, orientation: Int = 1) throws {
        let out = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(out, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { throw TestError("无法生成临时配对图") }
    }
    try writePair(bitmap, to: local.appendingPathComponent("0000.JPG"))
    for i in 1..<500 {
        let base = String(format: "%04d", i)
        try (jpeg + Data(base.utf8)).write(to: local.appendingPathComponent(base + ".JPG"))
    }
    try Data("RAW".utf8).write(to: local.appendingPathComponent("0000.ARW"))
    try Data("编辑".utf8).write(to: local.appendingPathComponent("0000.xmp"))
    let db = try Ratings(root.appendingPathComponent("photos.sqlite"))
    let browser = Browser(db)
    browser.onMac = true
    browser.loadMac(catalog: nil, roots: [local])
    waitForPhotos(browser)
    expect(browser.list.count == 500 && browser.current?.files == ["0000.ARW","0000.JPG","0000.xmp"],
           "本机导入 500 组并关联 RAW、配对 JPG、附属文件")
    browser.rate(4)
    for name in try fm.contentsOfDirectory(atPath: local.path) {
        try fm.copyItem(at: local.appendingPathComponent(name),
                        to: nas.appendingPathComponent("副本-" + name))
    }
    browser.root = nas.deletingLastPathComponent().path
    browser.onMac = false
    browser.load(checkShared: false)
    waitForPhotos(browser)
    let deadline = Date().addingTimeInterval(10)
    while (browser.list.count != 500 || browser.scopeRated != 1 || browser.searching) && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    expect(browser.list.count == 500 && browser.scopeRated == 1, "接入异名 NAS 副本后仍为 500 组，保留未上传评分")
    browser.setFilter(.rated)
    waitForPhotos(browser)
    guard let original = browser.current else { throw TestError("本机评分未保留") }
    let copies = browser.copies(of: original)
    expect(copies.count == 2 && copies.allSatisfy { db.value($0) == 4 }, "核验后通过任一副本看到相同评分")
    for field in ["favorite", "tag:待修", "album:交付"] { try db.mark(original, field, true) }
    browser.applyExclusions([original.folder])
    waitForPhotos(browser)
    expect(browser.current?.folder == nas.path && browser.current.map(db.collections) == ["favorite", "tag:待修", "album:交付"],
           "本机副本排除后从 NAS 原片看到收藏、标签和相册")
    browser.applyExclusions([])
    waitForPhotos(browser)
    expect(browser.current?.id == original.id, "优先从本机原片选片")
    let detached = root.appendingPathComponent("本机未挂载")
    try fm.moveItem(at: local, to: detached)
    browser.switchMode(false)
    browser.toggleZoom()
    browser.pipe.update(browser.list, browser.index, 1, [], browser.zoom, browser.grid)
    let retry = Date().addingTimeInterval(4)
    while browser.current?.folder != nas.path && Date() < retry {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    expect(browser.current?.folder == nas.path && browser.current.map(db.value) == 4 &&
           browser.current.flatMap { render(Request(shot: $0, quality: .detail)) } != nil,
           "本机原片离线时自动从同画面的已核验 NAS 副本打开原片")
    try fm.moveItem(at: detached, to: local)
    print("PASS · 500 组异名副本跨位置核验，离线切换，保留评分、收藏、标签与相册")

    func reopen(count: Int) throws -> Browser {
        let view = Browser(try Ratings(db.url))
        view.root = browser.root
        view.load(checkShared: false)
        view.loadMac(catalog: nil, roots: [local])
        waitForPhotos(view)
        let deadline = Date().addingTimeInterval(10)
        while (view.list.count != count || view.searching) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        expect(view.list.count == count && view.scopeRated == 1, "重开、重扫不重复，不丢失本机修改")
        return view
    }
    let again = try reopen(count: 500)
    again.applySearch(PhotoSearch(collection: "album:交付"))
    waitForPhotos(again)
    expect(again.list.count == 1 && again.current.map(again.db.value) == 4, "重开后按相册只命中一次")
    let person = Occurrence(frame: db.annotationFrame(original)!, box: [0.1,0.2,0.3,0.4], role: .primary)
    _ = try db.savePerson(person, on: original)
    let export = local.appendingPathComponent("副本-0001.JPG")
    try (jpeg + Data("另图".utf8)).write(to: export)
    let pair = nas.appendingPathComponent("副本-0000.JPG")
    func replacePair(_ image: CGImage, orientation: Int = 1) throws {
        try writePair(image, to: pair, orientation: orientation)
        let view = try reopen(count: 501)
        view.setFilter(.rated)
        waitForPhotos(view)
        guard let selected = view.current, let other = view.copies(of: selected).first(where: { $0.folder == nas.path })
            else { throw TestError("不同画面的同一 RAW 应共享评分") }
        expect(try view.db.people(on: selected).count == 1 && view.db.people(on: other).isEmpty,
               "画面变化后原坐标只留在对应版本")
        view.setFilter(.all)
        view.setLocationFilter(.localOnly)
        waitForPhotos(view)
        expect(view.list.map(\.main) == [export.lastPathComponent] && view.current.map(view.db.value) == 0,
               "同名精修成片独立留在本机")
    }
    try replacePair(bitmap, orientation: 6)
    try replacePair(bitmap.cropping(to: CGRect(x: 0, y: 0, width: 4, height: 8))!)
    let colored = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    colored.setFillColor(NSColor.red.cgColor)
    colored.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    try replacePair(colored.makeImage()!)
    print("PASS · 重扫保留本机独有成片，旋转、裁剪、调色不挪用旧画面标注")
    try checkOfflineCopies(root, jpeg: jpeg)
}
