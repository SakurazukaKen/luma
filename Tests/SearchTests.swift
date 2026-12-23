import AppKit
import ImageIO

func checkSearch(_ base: URL, image: CGImage) throws {
    let source = base.appendingPathComponent("外拍")
    let folder = source.appendingPathComponent("260101/展馆")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    func write(_ name: String, camera: String = "", _ exif: [CFString: Any]) {
        let path = folder.appendingPathComponent(name)
        let output = CGImageDestinationCreateWithURL(path as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(output, image, [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: camera],
            kCGImagePropertyExifDictionary: exif,
        ] as CFDictionary)
        precondition(CGImageDestinationFinalize(output))
    }
    write("A.ARW", camera: "ILCE-7", [kCGImagePropertyExifFocalLength: 50.5,
                                      kCGImagePropertyExifDateTimeOriginal: "2025:12:31 23:52:00"])
    write("A.JPG", camera: "Other", [kCGImagePropertyExifFocalLength: 35, kCGImagePropertyExifFocalLenIn35mmFilm: 76])
    write("B.JPG", [:])

    func open() throws -> Browser {
        let browser = try Browser(Ratings(base.appendingPathComponent("ratings.sqlite")))
        browser.root = source.path
        browser.auto = false
        browser.load()
        waitFor { browser.scanning == nil }
        return browser
    }
    let first = try open()
    first.rate(4)
    first.applySearch(PhotoSearch(include: [.text("展馆")]))
    precondition(first.list.count == 2 && first.offlineCount == 0 && first.migratableCount == 2)
    first.applyExclusions([source.appendingPathComponent("260101").path])
    precondition(first.list.count == 2 && first.migratableCount == 0)
    first.applySearch(PhotoSearch(include: [.stars(4, 5)]))
    precondition(first.list.isEmpty, "评分条件须跳过排除目录")
    first.applySearch(PhotoSearch(exclude: [.stars(0, 3)]))
    precondition(first.list.isEmpty)
    first.applyExclusions([])
    precondition(first.list.map(\.main) == ["A.ARW"])
    first.rate(2)
    precondition(first.list.isEmpty && first.migratableCount == 0)
    first.undo()
    precondition(first.current?.main == "A.ARW" && first.migratableCount == 1)
    try fm.moveItem(at: source, to: base.appendingPathComponent("未挂载"))
    first.load(true)
    waitFor { first.scanning == nil }
    precondition(first.offlineCount == 1 && first.migratableCount == 0, "来源断开后刷新应同步可用性")
    let browser = try open()
    let search = PhotoSearch(include: [.filename("a.jpg"), .path("外拍/260101"), .camera("ilce"),
                                      .day("2025-12-31", "2025-12-31"), .stars(4, nil),
                                      .focalLength(50.5, 50.5), .equivalent(76, 76)])
    browser.applySearch(search)
    precondition(browser.list.map(\.main) == ["A.ARW"], "冷启动后仍按 RAW 查询，JPG 仅补缺")
    precondition(browser.offlineCount == 1 && browser.migratableCount == 0)
    browser.applySearch(PhotoSearch(exclude: [.equivalent(35, 50)]))
    precondition(browser.list.map(\.main) == ["A.ARW"], "等效焦距未知不能穿透排除条件")
    browser.applySearch(PhotoSearch(include: [.day("2026-01-01", nil)]))
    precondition(browser.list.isEmpty, "不能用目录日期猜测拍摄日期")
    browser.applySearch(PhotoSearch(include: [.camera("Other"), .focalLength(35, 35)], any: true))
    precondition(browser.list.isEmpty, "JPG 不能覆盖 RAW")
    browser.applySearch(PhotoSearch(include: [.text("展馆/a"), .filename("B")], exclude: [.filename(".arw")], any: true))
    precondition(browser.list.map(\.main) == ["B.JPG"])
    var draft = SearchDraft(search)
    browser.applySearch(try draft.search())
    precondition(browser.current?.main == "A.ARW")
    draft.rows[5].upper = "25"
    do {
        browser.applySearch(try draft.search())
        preconditionFailure("不能静默放宽倒置的范围")
    } catch { precondition(browser.current?.main == "A.ARW") }
    draft.rows[5].upper = "85"
    draft.rows[5].excluded = true
    browser.applySearch(try draft.search())
    precondition(browser.list.isEmpty)
    let restored = base.appendingPathComponent("未挂载")
    try fm.moveItem(at: restored, to: source)
    try fm.copyItem(at: folder.appendingPathComponent("A.ARW"), to: folder.appendingPathComponent("C.ARW"))
    let copies = try open()
    copies.load(true)
    waitFor { copies.scanning == nil }
    copies.applySearch(PhotoSearch(include: [.stars(4, nil), .filename("C.ARW")], any: true))
    precondition(copies.list.map(\.main) == ["A.ARW", "C.ARW"])
    copies.rate(1)
    precondition(copies.list.map(\.main) == ["C.ARW"], "同身份的副本仍可命中其他条件")
    let one = browser.library
    browser.library = Array(repeating: one, count: 3000).flatMap { $0 }
    browser.applySearch(PhotoSearch(include: [.filename("B")]))
    precondition(browser.searching, "大范围检索应先返回，避免阻塞图库")
    browser.applySearch(search)
    waitFor { !browser.searching }
    precondition(browser.list.count == 3000 && browser.offlineCount == 3000)
    precondition(browser.list.allSatisfy { $0.main == "A.ARW" }, "仅发布最后一次修改的条件")
    print("PASS · editable scope, EXIF pair precedence, strict exclusions, offline restart, superseded search and undo")
}
