import AppKit

func checkCorrections(_ base: URL, jpg: Data) throws {
    let folder = base.appendingPathComponent("photos")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let a = folder.appendingPathComponent("A.JPG")
    let b = folder.appendingPathComponent("B.JPG")
    try jpg.write(to: a)
    try jpg.write(to: b)

    func browse() throws -> Browser {
        let browser = try Browser(Ratings(base.appendingPathComponent("ratings.sqlite")))
        browser.root = folder.path
        browser.auto = false
        browser.load(true)
        waitFor { browser.scanning == nil }
        browser.showUnifiedLibrary()
        return browser
    }

    let first = try browse()
    first.rate(4)
    let original = first.current!
    let copy = first.copies(of: original).first { $0.id != original.id }!
    try first.splitCopy(copy)
    precondition(first.list.count == 2)
    precondition(first.db.value(original) == 4 && first.db.value(copy) == 0)
    first.rebuild(copy.id)
    first.rate(1)
    let split = try browse()
    split.setFilter(.four)
    precondition(split.list.map(\.id) == [original.id])
    split.setFilter(.all)
    precondition(split.db.value(copy) == 1 && split.db.value(original) == 4)
    try split.undoSplit(copy)
    let merged = try browse()
    precondition(merged.list.count == 1 && merged.db.value(copy) == 4)
    try merged.splitCopy(copy)
    precondition(merged.db.value(copy) == 1, "撤销拆分不丢失分开的评分历史")
    let separate = try merged.db.history(copy)
    precondition(separate.count == 1 && separate.first?.after.stars == 1)
    precondition(merged.sharedReport.conflicts.map(\.id) == [copy.id], "人工拆分的照片不可再按主摘要共享评分")
    let web = try merged.db.change(original, to: 5, source: "Web")
    try merged.db.apply(web)
    precondition(merged.db.value(copy) == 1 && merged.db.value(original) == 5)

    func write(_ name: String, camera: String, second: Int) {
        let url = folder.appendingPathComponent(name)
        let out = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(out, NSBitmapImageRep(data: jpg)!.cgImage!, [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: camera],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:01:01 12:01:0\(second)"]
        ] as CFDictionary)
        precondition(CGImageDestinationFinalize(out))
    }
    write("P.ARW", camera: "One", second: 1)
    write("P.JPG", camera: "Two", second: 2)
    let pairs = try browse()
    let pair = pairs.list.first { $0.paired }!
    precondition(pairs.reviewReason(pair) != nil, "RAW、JPG 拍摄信息矛盾需复核")
    try pairs.confirmPair(pair)
    try pairs.db.set(pair, 3)
    let confirmed = try browse()
    precondition(confirmed.reviewReason(pair) == nil)
    write("P.JPG", camera: "One", second: 1)
    let repaired = try browse()
    let changed = repaired.list.first { $0.paired }!
    precondition(repaired.reviewReason(changed) != nil && repaired.db.value(changed) == 3)
    precondition(changed.frameVersion != pair.frameVersion, "人物坐标不能跨画面版本复用")
    do {
        try repaired.confirmPair(pair)
        preconditionFailure("不能确认上次看到的 JPG")
    } catch {}
    let reopened = try browse()
    precondition(reopened.reviewReason(changed) != nil)
    try reopened.confirmPair(changed)
    precondition(reopened.reviewReason(changed) == nil)

    try fm.copyItem(at: folder.appendingPathComponent("P.ARW"), to: folder.appendingPathComponent("Q.ARW"))
    write("Q.JPG", camera: "One", second: 1)
    let q = folder.appendingPathComponent("Q.JPG")
    try (Data(contentsOf: q) + Data([42])).write(to: q)
    let alias = try browse()
    let different = alias.copies(of: changed).first { $0.main == "Q.ARW" }!
    precondition(alias.reviewReason(different) != nil, "同一 RAW 在不同位置配了不同 JPG 需复核")

    let editURL = folder.appendingPathComponent("Crop.JPG")
    let crop = jpg + Data([8])
    try crop.write(to: editURL)
    let link = try browse()
    let exported = link.list.first { $0.main == "Crop.JPG" }!
    try link.linkEdit(exported, to: original)
    try link.db.set(exported, 2)
    let linked = try browse()
    precondition(linked.editSource(exported)?.id == original.id)
    try linked.db.set(original, 3)
    precondition(linked.db.value(exported) == 2 && linked.db.value(copy) == 1)
    do {
        try linked.linkEdit(original, to: exported)
        preconditionFailure("成片不能形成循环回链")
    } catch {}
    try linked.unlinkEdit(exported)
    let unlinked = try browse()
    precondition(unlinked.editSource(exported) == nil && unlinked.db.value(exported) == 2)
    let saved = try [a, b, editURL].map { try Data(contentsOf: $0) }
    precondition(saved == [jpg, jpg, crop])
    try (jpg + Data([9])).write(to: b)
    let replacement = try browse()
    let other = replacement.list.first { $0.main == "B.JPG" }!
    precondition(replacement.db.value(other) == 0 && replacement.editSource(other) == nil)
    print("PASS · split, undo, independent edits and history, pair review, frame versions and replacement")
}
