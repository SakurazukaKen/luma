import AppKit
import SQLite3

func testBrowseRatings(in temporary: URL) throws {
    func waitUntil(_ ready: () -> Bool) {
        let deadline = Date().addingTimeInterval(3)
        while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.015)) }
    }

    let folder = temporary.appendingPathComponent("选片")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let names = ["A.ARW", "A.JPG", "B.JPG"]
    for name in names { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
    let shots = assemble([[""] + names], root: folder.path).map { $0.browsed(nil) }
    let a = shots[0], b = shots[1]
    let db = try Ratings(temporary.appendingPathComponent("ratings.sqlite"))
    try db.index(shots, receipts: [:])
    let browser = Browser(db)
    browser.library = shots
    browser.recount()
    browser.rebuild()
    browser.rate(5, advance: true)
    expect(browser.current?.id == b.id && db.value(a) == 5 && db.knownStars(b) == 0, "配对组可立即打星并换片")
    browser.rate(3)
    browser.undo()
    expect(db.knownStars(b) == 0 && browser.current?.id == b.id && db.value(a) == 5, "撤销只影响上一张")
    let again = try Ratings(db.url)
    expect(again.value(a.browsed(nil)) == 5 && Filter.five.accepts(a, again) && !again.unrated(b), "重开保留本机星级，未核验不用于释放空间")
    try Data("替换".utf8).write(to: folder.appendingPathComponent("A.JPG"))
    expect(again.value(a.browsed(nil)) == 0, "同名换图不继承星级")
    print("PASS · 本机打星、换片、撤销、重开与同名替换")

    let fresh = a.browsed(nil)
    try db.set(fresh, 2)
    let latest = try db.set(fresh, 4)
    let verified = fresh.identified(nil, checkGroup: true)
    let digest = db.identity(verified)
    let keys = Set([db.identity(a), db.identity(fresh), db.identity(b), digest])
    try db.identities.prepareSharing(keys, legacy: [:])
    expect(try db.identities.pendingRatings(keys).isEmpty, "本机键不进入共享队列")
    try db.index([verified], receipts: [:])
    expect(db.value(verified) == 4 && db.identities.cached[verified.id] == verified.evidence, "真实身份接续最新星级")
    let pending = try db.identities.pendingRatings(keys).map { $0.0 }
    expect(pending.map(\.photo) == [digest, digest] && pending.last?.id == latest.id, "共享队列只包含同一版本的真实身份")
    _ = try db.undo(latest, expecting: latest.id)
    expect(db.value(verified) == 2, "确认身份后已打的星仍可撤销")
    print("PASS · 真实身份接续历史和撤销，临时星级不对外发送")

    let existing = b.identified(nil, checkGroup: true)
    try db.index([existing], receipts: [:])
    try db.set(existing, 5)
    let duplicate = folder.appendingPathComponent("C.JPG")
    try fm.copyItem(at: folder.appendingPathComponent("B.JPG"), to: duplicate)
    let c = assemble([["", "C.JPG"]], root: folder.path)[0].browsed(nil)
    try db.set(c, 3)
    let checked = c.identified(nil, checkGroup: true)
    try db.index([checked], receipts: [:])
    expect(Set(db.conflict(checked)?.values.map { $0 } ?? []) == [3,5], "不同副本冲突不能静默覆盖已有评分")
    print("PASS · 同一真实身份的不同评分保留为冲突")

    let other = try Ratings(temporary.appendingPathComponent("legacy.sqlite"))
    try other.set("已核对的旧路径", 5)
    try other.index([c], receipts: [:])
    try other.identities.confirm("已核对的旧路径", digest: other.identity(checked))
    other.refreshLegacyReport()
    try other.set(c, 1)
    try other.index([checked], receipts: [:])
    expect(other.conflict(checked) != nil, "不能静默覆盖已经确认的旧评分")
    print("PASS · 核对身份时保留旧库已匹配星级")

    let d = folder.appendingPathComponent("D.JPG")
    try fm.copyItem(at: folder.appendingPathComponent("B.JPG"), to: d)
    let selected = assemble([["", "D.JPG"]], root: folder.path)[0].browsed(nil)
    let prior = selected.identified(nil, checkGroup: true)
    let local = try Ratings(temporary.appendingPathComponent("undo.sqlite"))
    try local.index([existing], receipts: [:])
    try local.set(existing, 5)
    let withdrawn = try local.set(selected, 1)
    _ = try local.undo(withdrawn, expecting: withdrawn.id)
    try local.index([prior], receipts: [:])
    expect(local.value(prior) == 5 && local.conflict(prior) == nil, "已撤销的本机选择不与已有副本制造冲突")

    let view = Browser(local)
    view.library = [selected, fresh]
    view.recount()
    view.rebuild()
    view.rate(3)
    view.showCollections()
    expect(view.current?.evidence == nil, "打开整理面板不在主线程读取原片")
    view.select(1)
    expect(view.current?.id == fresh.id && view.current?.evidence == nil, "等待确认时切图不会跳回或读取新选中的原片")
    view.showCollections()
    waitUntil { view.current?.evidence != nil }
    expect(view.current?.id == fresh.id && view.organizer?.shot?.frameVersion == verified.frameVersion, "按需确认整理的照片，含配对文件")
    try view.organizer?.change("favorite", present: true)
    expect(local.collections(verified).contains("favorite"), "收藏绑定真实身份")
    print("PASS · 按需确认、换片、收藏")

    let group = try Ratings(temporary.appendingPathComponent("batch.sqlite"))
    try group.index(shots, receipts: [:])
    let entries = try group.applyBatch(group.batch([fresh, b], stars: 4))
    expect(group.value(fresh) == 4 && group.value(b) == 4 && group.identities.cached.isEmpty, "批量打星不等待原片")
    _ = try group.undoBatch(entries)
    expect(group.value(fresh) == 0 && group.value(b) == 0, "整批撤销保留原来的星级")
    print("PASS · 批量打星与撤销")

    let transfer = Browser(group)
    transfer.library = [fresh, b]
    transfer.recount()
    transfer.rebuild()
    expect(transfer.candidates(.unrated).photos.count == 2 && !group.unrated(b),
           "同步范围可列出尚未评分的本机照片，释放空间仍要真实身份")
    // A busy manager cannot start a transfer, even if verification regresses.
    transfer.transfers.busy = true
    transfer.startTransfer([(fresh, 0)], catalog: nil)
    waitUntil { transfer.current?.evidence != nil }
    expect(transfer.current?.frameVersion == verified.frameVersion && group.identities.cached[b.id] == nil &&
           transfer.transfers.jobs.isEmpty, "只核对选择传输的完整照片组")
    print("PASS · 传输按范围确认照片身份")

    transfer.select(1)
    transfer.togglePeople()
    waitUntil { transfer.current?.annotationVersion != nil }
    expect(transfer.current?.annotationVersion == existing.annotationVersion &&
           transfer.peopleEditor?.frame == existing.annotationVersion, "标注时按需读取真实画面")
    print("PASS · 标注只绑定已确认的画面")

    let catalog = temporary.appendingPathComponent("选片.lrcat")
    var fixture: OpaquePointer?
    expect(sqlite3_open(catalog.path, &fixture) == SQLITE_OK, "打开临时目录")
    let sql = """
        CREATE TABLE AgLibraryRootFolder(id_local,absolutePath);
        CREATE TABLE AgLibraryFolder(id_local,rootFolder,pathFromRoot);
        CREATE TABLE AgLibraryFile(id_local,folder,idx_filename);
        CREATE TABLE Adobe_images(rootFile,captureTime,rating,id_local,masterImage);
        INSERT INTO AgLibraryRootFolder VALUES (1,'\(folder.path)/');
        INSERT INTO AgLibraryFolder VALUES (1,1,'');
        INSERT INTO AgLibraryFile VALUES (1,1,'A.ARW');
        INSERT INTO Adobe_images VALUES (1,NULL,0,11,NULL);
        """
    expect(sqlite3_exec(fixture, sql, nil, nil, nil) == SQLITE_OK, "写入测试主照片")
    sqlite3_close(fixture)
    let review = Browser(try Ratings(temporary.appendingPathComponent("review.sqlite")))
    try review.db.index([fresh], receipts: [:])
    try review.db.set(fresh, 4)
    review.loadMac(catalog: catalog, roots: [folder], reviewCatalog: true)
    waitUntil { !review.macLoading }
    let rows = try review.catalogReview().rows
    expect(rows.contains { $0.status == .keepLuma && $0.shot?.frameVersion == verified.frameVersion } &&
           review.db.identities.cached[b.id] == nil, "手动评分核对只读取目录中匹配的主照片")
    print("PASS · Lightroom 按目录主照片核对本机评分")
    review.showUnifiedLibrary()
    review.setFilter(.catalogued)
    expect(review.list.map(\.main) == ["A.ARW"], "统一选片中仍可筛选 LrC 主照片")
    let reviewedID = review.current!.id
    review.setFilter(.lrZero)
    expect(review.list.isEmpty, "Luma 正星不进入 LrC 0 星范围")
    review.mac.previousOnly = [reviewedID]
    let limited = try review.catalogReview()
    expect(!limited.rows.contains { $0.shot?.id == reviewedID },
           "只读旧版投影不能进入 LrC 绑定和评分写入计划")
    print("PASS · LrC 状态筛选保留，旧版只读副本不参与目录评分写入")

    let day = folder.appendingPathComponent("261221")
    try fm.createDirectory(at: day, withIntermediateDirectories: true)
    try fm.copyItem(at: folder.appendingPathComponent("B.JPG"), to: day.appendingPathComponent("E.JPG"))
    let dated = assemble([["", "E.JPG"]], root: day.path)[0].browsed(nil)
    let sync = Browser(try Ratings(temporary.appendingPathComponent("shared.sqlite")))
    try sync.db.index([fresh, dated, c], receipts: [:])
    try sync.db.set(fresh, 3)
    try sync.db.set(dated, 0)
    try sync.db.set(a, 2) // This version has already been replaced.
    let shared = Set([digest, sync.db.identity(existing)])
    try sync.db.identities.prepareSharing(shared, legacy: [:])
    let reopened = Browser(try Ratings(sync.db.url))
    reopened.root = day.path
    let cancelled = StopFlag()
    cancelled.stop()
    try? reopened.prepareSharedEdits(shared, flag: cancelled)
    expect(try reopened.db.identities.pendingRatings(shared).isEmpty, "取消同步不提交尚未确认的组")
    try reopened.prepareSharedEdits(shared, flag: StopFlag())
    let first = try reopened.db.identities.pendingRatings(shared).map { $0.0 }
    expect(first.count == 1 && first[0].photo == sync.db.identity(existing) && first[0].after.stars == 0,
           "共享同步只处理允许根路径下的本机修改，包括明确清分")
    reopened.root = folder.path
    try reopened.prepareSharedEdits(shared, flag: StopFlag())
    let edits = try reopened.db.identities.pendingRatings(shared).map { $0.0 }
    expect(edits.allSatisfy { $0.localFiles == nil } && Set(edits.map(\.photo)) == shared &&
           edits.count == 2 && reopened.db.value(verified) == 3 &&
           reopened.db.identities.cached[c.id] == nil && reopened.sharedRatingStatus.contains("未同步 1 组"),
           "跨日期重开仍可接续评分，同路径换图保留本机记录并显示未同步数量")
    print("PASS · 只同步已编辑的本机组，跨目录、取消、未同步数量")
}
