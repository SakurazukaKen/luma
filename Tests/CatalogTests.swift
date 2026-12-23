import AppKit
import SQLite3

func checkCatalogReview(_ base: URL, jpg: Data) throws {
    let photos = base.appendingPathComponent("photos")
    try fm.createDirectory(at: photos, withIntermediateDirectories: true)
    for (index, name) in ["A.ARW", "A.JPG", "B.JPG", "C.JPG", "D.JPG", "E.JPG", "F.JPG", "G.JPG"].enumerated() {
        try (jpg + Data([UInt8(index)])).write(to: photos.appendingPathComponent(name))
    }
    let catalog = base.appendingPathComponent("first.lrcat")
    var fixture: OpaquePointer?
    precondition(sqlite3_open(catalog.path, &fixture) == SQLITE_OK)
    let sql = """
        CREATE TABLE AgLibraryRootFolder(id_local,absolutePath);
        CREATE TABLE AgLibraryFolder(id_local,rootFolder,pathFromRoot);
        CREATE TABLE AgLibraryFile(id_local,folder,idx_filename);
        CREATE TABLE Adobe_images(rootFile,captureTime,rating,id_local,masterImage);
        INSERT INTO AgLibraryRootFolder VALUES (1,'\(photos.path)/');
        INSERT INTO AgLibraryRootFolder VALUES (2,'/Volumes/Luma-Offline-Test/');
        INSERT INTO AgLibraryFolder VALUES (1,1,''),(2,2,'');
        INSERT INTO AgLibraryFile VALUES (1,1,'A.ARW'),(2,1,'A.JPG'),(3,1,'B.JPG'),(4,1,'C.JPG'),
            (5,1,'D.JPG'),(6,1,'E.JPG'),(7,1,'F.JPG'),(8,1,'missing.JPG'),(9,2,'A.ARW');
        INSERT INTO Adobe_images VALUES (1,NULL,2,11,NULL),(1,NULL,5,12,11),(2,NULL,4,13,NULL),
            (3,NULL,NULL,14,NULL),(4,NULL,1,15,NULL),(5,NULL,4,16,NULL),(6,NULL,3,17,NULL),
            (7,NULL,5,18,NULL),(8,NULL,1,19,NULL),(9,NULL,5,20,NULL);
        """
    precondition(sqlite3_exec(fixture, sql, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(fixture)
    let original = try Data(contentsOf: catalog)
    let library = base.appendingPathComponent("ratings.sqlite")
    let db = try Ratings(library)
    let browser = Browser(db)
    browser.onMac = true
    func open(_ url: URL) {
        browser.loadMac(catalog: url, roots: [photos])
        waitFor { !browser.macLoading }
    }
    open(catalog)
    func shot(_ stem: String) -> Shot { browser.mac.photos.first { $0.stem == stem }! }
    let a = shot("A"), b = shot("B"), c = shot("C"), d = shot("D"), e = shot("E"), f = shot("F")
    let archiveCatalog = base.appendingPathComponent("archive.lrcat")
    try fm.copyItem(at: catalog, to: archiveCatalog)
    let watch = try ArchiveCatalog(archiveCatalog)
    let expected = browser.mac.catalogData[b.id]
    try watch.check(b, expected: expected)
    precondition(sqlite3_open(archiveCatalog.path, &fixture) == SQLITE_OK)
    for update in ["rating=5", "rating=0,id_local=140"] {
        precondition(sqlite3_exec(fixture, "UPDATE Adobe_images SET \(update) WHERE rootFile=3", nil, nil, nil) == SQLITE_OK)
        do {
            try watch.check(b, expected: expected)
            fatalError("归档未发现 LrC 评分或主照片变化")
        } catch {}
    }
    sqlite3_close(fixture)
    try db.set(b, 3)
    try db.set(c, 4)
    try db.set(d, 2)
    try db.set(e, 0)
    try db.set(f, 5)
    let review = try browser.catalogReview()
    func row(_ photo: Shot) -> CatalogRow { review.rows.first { $0.path == photo.path(photo.main) }! }
    precondition(row(a).lightroom == 2 && row(a).status == .keepLightroom && db.unrated(a))
    precondition(row(b).status == .keepLuma && row(c).status == .conflict && row(d).status == .conflict)
    precondition(row(e).status == .clear && row(f).status == .equal)
    precondition(row(shot("G")).status == .unmatched)
    precondition(review.rows.count == 9 && review.rows.contains { $0.path.hasSuffix("/missing.JPG") && $0.status == .unmatched })
    precondition(review.rows.contains { $0.path == "/Volumes/Luma-Offline-Test/A.ARW" && $0.status == .unmatched })
    let panel = CatalogPanel(review)
    precondition(panel.dialog.accessoryView!.fittingSize.height >= 300)
    var choices = review
    choices.chooseConflicts(.lightroom)
    precondition(choices.selection(row(c)) == 1 && choices.selection(row(d)) == 4)
    choices.chooseConflicts(.luma)
    precondition(choices.selection(row(c)) == 4 && choices.selection(row(d)) == 2)
    choices.chooseConflicts(.highest)
    precondition(choices.selection(row(e)) == nil)
    try browser.acceptCatalog(choices)
    let backups = try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("Before-LrC-") }
    precondition(backups.count == 1)
    let restored = try LegacyArchive(backups[0]).restore(to: base.appendingPathComponent("restored.sqlite"))
    precondition(restored.unrated(a) && restored.value(d) == 2 && restored.unrated(e))
    let reopened = try Ratings(library)
    precondition(reopened.value(a) == 2 && reopened.value(b) == 3 && reopened.value(c) == 4 && reopened.value(d) == 4)
    precondition(reopened.unrated(e) && reopened.value(f) == 5)
    let imported = try reopened.history(a)
    precondition(imported.count == 1 && imported[0].source.contains("LrC"))
    let existing = try reopened.history(c)
    precondition(existing.count == 1)
    let next = try browser.catalogReview()
    precondition(next.rows.first { $0.path == row(c).path }?.status == .reviewed)
    var clear = next
    clear.choose(.lightroom, for: next.rows.first { $0.status == .clear }!)
    try browser.acceptCatalog(clear)
    precondition(db.value(e) == 3)
    browser.undo()
    precondition(db.unrated(e) && db.rating(e).choices == ["Mac": 0])
    let copy = base.appendingPathComponent("sync.lrcat")
    try original.write(to: copy)
    try checkCatalogSync(base, copy, photos)
    let other = base.appendingPathComponent("second.lrcat")
    try original.write(to: other)
    let store = TestPreferences()
    Lightroom.selectCatalog(other, store: store)
    precondition(Lightroom.selectedCatalog(store) == other)
    open(other)
    do {
        try browser.acceptCatalog(choices)
        preconditionFailure("切换目录后旧预览不能提交")
    } catch {}
    let switched = try browser.catalogReview()
    precondition(switched.rows.first { $0.path == row(c).path }?.status == .conflict)
    try db.set(a, 5)
    do {
        try browser.acceptCatalog(switched)
        preconditionFailure("核对后改分使预览失效")
    } catch {}
    precondition(db.value(a) == 5)
    try fm.removeItem(at: other)
    precondition(Lightroom.selectedCatalog(store) == other)
    open(other)
    precondition(browser.mac.catalog == nil && browser.mac.ratings.isEmpty)
    try (jpg + Data([99])).write(to: photos.appendingPathComponent("A.ARW"), options: .atomic)
    open(catalog)
    let replacement = try browser.catalogReview()
    precondition(replacement.rows.first { $0.path == row(a).path }?.status == .ambiguous && db.unrated(shot("A")))
    let after = try Data(contentsOf: catalog)
    precondition(after == original)
    print("PASS · Lightroom main photo, initial merge, individual clear review, undo, stale preview and catalog switch")
}

private func checkCatalogSync(_ base: URL, _ catalog: URL, _ photos: URL) throws {
    let library = base.appendingPathComponent("sync.sqlite")
    let db = try Ratings(library)
    let browser = Browser(db)
    browser.loadMac(catalog: catalog, roots: [photos])
    waitFor { !browser.macLoading }
    func shot(_ stem: String) -> Shot { browser.mac.photos.first { $0.stem == stem }! }
    let a = shot("A"), b = shot("B"), c = shot("C"), d = shot("D"), e = shot("E")
    try db.set(b, 3)
    try db.set(c, 4)
    do {
        let store = TestPreferences()
        Lightroom.selectCatalog(catalog, store: store)
        let panel = CatalogQueuePanel(CatalogSync(store: store, folder: base.appendingPathComponent("inspect-only")), browser)
        panel.refresh()
        waitFor { !panel.loading }
        guard let untouched = panel.rows.first(where: { $0.path == a.path(a.main) }),
              untouched.lightroom == 2, untouched.reason == .preserve, untouched.common == nil,
              untouched.values.contains("无清分指令"), untouched.action.contains("保留"),
              !panel.rows.contains(where: { $0.path == a.path("A.JPG") }),
              try db.history(a).isEmpty else {
            throw fault("无清分指令时保留目录值。虚拟副本和配对 JPG 不得替代 RAW 主照片")
        }
    }
    var first = try browser.catalogReview()
    first.chooseConflicts(.luma)
    try browser.acceptCatalog(first)
    try db.set(e, 0)
    let existing = try db.history(c)
    var fixture: OpaquePointer?
    let box = base.appendingPathComponent("isolated-bridge")
    let syncStore = TestPreferences()
    Lightroom.selectCatalog(catalog, store: syncStore)
    let sync = CatalogSync(store: syncStore, folder: box)
    func queue(_ sync: CatalogSync, _ browser: Browser) -> CatalogQueuePanel {
        let panel = CatalogQueuePanel(sync, browser)
        panel.refresh()
        waitFor { !panel.loading }
        return panel
    }
    do {
        let pending = queue(sync, browser)
        guard Set(pending.rows.map(\.path)) == [b.path(b.main), c.path(c.main), e.path(e.main)],
              let clear = pending.rows.first(where: { $0.path == e.path(e.main) }),
              clear.local?.choices == ["Mac": 0], clear.lightroom == 3, clear.common == 3,
              clear.reason == .clear, pending.rows.first(where: { $0.path == c.path(c.main) })?.common == nil,
              try db.history(c) == existing, !fm.fileExists(atPath: box.path) else {
            throw fault("关闭模式也应只读列出未同步照片，首次选择后的两端差异不能当成共同值")
        }
    }
    sync.run(browser, manual: true)
    precondition(!sync.running && !fm.fileExists(atPath: box.path))
    try sync.configure(.manual, browser)
    sync.run(browser)
    precondition(!sync.running)
    func request() -> URL? {
        try? fm.contentsOfDirectory(at: box, includingPropertiesForKeys: nil).first { $0.pathExtension == "ratings" }
    }
    func respond(_ sync: CatalogSync, requests: Set<String>, readback: String, beforeReply: () throws -> Void = {}) throws {
        waitFor { request() != nil || !sync.running }
        guard let url = request() else { preconditionFailure(sync.status) }
        let rows = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        precondition(rows.first == catalog.path && Set(rows.dropFirst(2)) == requests)
        try beforeReply()
        try Data(readback.utf8).write(to: url.appendingPathExtension("reply"), options: .atomic)
        waitFor { !sync.running }
    }
    sync.run(browser, manual: true)
    waitFor { request() != nil }
    let cancelled = request()!
    try sync.configure(.off, browser)
    guard sync.mode == .off, !sync.running, request() == nil else { throw fault("关闭后仍有可执行的评分请求") }
    try Data("14\t1\n15\t1\n17\t3\n".utf8).write(to: cancelled.appendingPathExtension("reply"))
    browser.catalogSync = sync
    try sync.configure(.automatic, browser)
    sync.run(browser)
    waitFor { request() != nil }
    let other = base.appendingPathComponent("preview.lrcat")
    try fm.copyItem(at: catalog, to: other)
    browser.loadMac(catalog: other, roots: [photos])
    waitFor { !browser.macLoading }
    sync.run(browser)
    guard !sync.running, request() == nil, db.value(c) == 4 else {
        throw fault("切换目录后不应继续向旧目录提交评分")
    }
    browser.loadMac(catalog: catalog, roots: [photos])
    waitFor { !browser.macLoading }
    try sync.configure(.manual, browser)
    sync.run(browser, manual: true)
    try respond(sync, requests: ["14\t0\t3\t" + b.path(b.main), "15\t1\t4\t" + c.path(c.main),
                                 "17\t3\t0\t" + e.path(e.main)], readback: "14\t3\n15\t4\n17\t0\n")
    precondition(db.catalogStars[b.id] == 3 && db.catalogStars[e.id] == 0)
    let log = try db.history(c)
    precondition(log == existing, "插件回读不可新增评分")
    func simulateCatalog(_ sql: String) {
        precondition(sqlite3_open(catalog.path, &fixture) == SQLITE_OK)
        precondition(sqlite3_exec(fixture, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(fixture)
    }
    simulateCatalog("""
        UPDATE Adobe_images SET rating = CASE id_local
            WHEN 11 THEN NULL WHEN 14 THEN 1 WHEN 15 THEN 4 WHEN 16 THEN 3 WHEN 17 THEN NULL ELSE rating END;
        """)
    try db.set(b, 4)
    try sync.configure(.automatic, browser)
    let resumed = CatalogSync(store: syncStore, folder: box)
    let restart = try Browser(Ratings(library))
    let unavailable = base.appendingPathComponent("unavailable.lrcat")
    try fm.moveItem(at: catalog, to: unavailable)
    restart.loadMac(catalog: catalog, roots: [photos])
    waitFor { !restart.macLoading }
    resumed.run(restart)
    waitFor { !resumed.running }
    guard request() == nil, restart.mac.catalog == nil, restart.db.value(b) == 4 else {
        throw fault("目标目录离线时应保留本机评分并等待")
    }
    do {
        let pending = queue(resumed, restart)
        guard pending.message.contains("不可读"), pending.checked != nil, pending.rows.count == 1,
              let row = pending.rows.first, row.path == b.path(b.main), row.reason == .unavailable,
              row.common == 3, row.local?.stars == 4, row.lightroom == nil, request() == nil else {
            throw fault("重开时目录不可读，保留未确认改分和上次共同值，目录值未知且不能当作待导入")
        }
    }
    try resumed.configure(.manual, restart)
    resumed.run(restart)
    guard !resumed.running else { throw fault("目录离线时也应能暂停自动同步") }
    try resumed.configure(.automatic, restart)
    try fm.moveItem(at: unavailable, to: catalog)
    resumed.run(restart)
    try respond(resumed, requests: ["11\t2\t-\t" + a.path(a.main), "14\t3\t4\t" + b.path(b.main),
                                    "16\t4\t-\t" + d.path(d.main)], readback: "11\t0\n14\t1\n16\t3\n")
    let synced = try Ratings(library)
    guard restart.mac.catalog == catalog, restart.db.catalogStars[shot("F").id] == 5 else {
        throw fault("自动恢复后应重新核对指定目录中的主照片")
    }
    precondition(synced.unrated(a) && synced.value(d) == 3)
    precondition(synced.conflict(b) == ["Mac": 4, "LrC · " + catalog.path: 1])
    resumed.run(restart)
    waitFor { !resumed.running }
    let clears = try restart.db.history(a)
    precondition(clears.count == 2 && clears.last?.after.choices == ["LrC · " + catalog.path: 0])
    let g = shot("G")
    try restart.db.set(g, 5)
    resumed.run(restart)
    waitFor { !resumed.running }
    precondition(resumed.status.contains("待导入 1") && restart.db.catalogStars[g.id] == nil)
    do {
        let pending = queue(resumed, restart)
        pending.filter = .review
        pending.query = "b.jpg"
        waitFor { !pending.loading }
        guard pending.rows.count == 1, let row = pending.rows.first, row.reason == .conflict,
              row.path == b.path(b.main), row.local?.conflict == ["Mac": 4, "LrC · " + catalog.path: 1],
              row.common == 3, row.lightroom == 1 else {
            throw fault("按文件筛选冲突要保留真正的上次共同值，并列显示本机与 LrC 评分")
        }
        pending.filter = .missing
        waitFor { !pending.loading }
        guard pending.rows.isEmpty else { throw fault("搜索和状态筛选应共同生效") }
        pending.query = photos.path
        waitFor { !pending.loading }
        guard pending.rows.count == 1, let awaiting = pending.rows.first, awaiting.path == g.path(g.main),
              awaiting.local?.stars == 5, awaiting.lightroom == nil, awaiting.common == nil,
              request() == nil else { throw fault("待导入仅列出实际未找到的主照片，不应提交请求") }
    }
    simulateCatalog("""
        INSERT INTO AgLibraryFile VALUES(10,1,'G.JPG');
        INSERT INTO Adobe_images VALUES(10,NULL,NULL,21,NULL);
        """)
    do {
        let panel = CatalogQueuePanel(resumed, restart)
        panel.refresh(readCatalog: true)
        waitFor { !panel.loading }
        guard let row = panel.rows.first(where: { $0.path == g.path(g.main) }),
              row.reason == .send, row.lightroom == 0, row.bridge == nil,
              restart.db.catalogStars[g.id] == nil, try restart.db.history(g).count == 1, request() == nil else {
            throw fault("只读刷新应识别新导入的主照片，不提交、确认或改写本机评分")
        }
    }
    do {
        simulateCatalog("INSERT INTO Adobe_images VALUES(10,NULL,4,22,NULL);")
        let panel = CatalogQueuePanel(resumed, restart)
        panel.refresh(readCatalog: true)
        waitFor { !panel.loading }
        guard let row = panel.rows.first(where: { $0.path == g.path(g.main) }),
              row.reason == .identity, row.lightroom == nil, row.common == nil,
              panel.counts[.missing] == nil, request() == nil else {
            throw fault("同一路径有多个主照片时必须提示核对，不能误报待导入或猜测目录评分")
        }
        simulateCatalog("DELETE FROM Adobe_images WHERE id_local=22;")
    }
    let offline = CatalogSync(store: syncStore, folder: box, timeout: 1)
    offline.run(restart)
    waitFor { !offline.running }
    guard offline.status.contains("待同步 1"), offline.status.contains("待核对 1"),
          offline.status.contains("LumaBridge"), restart.db.catalogStars[g.id] == 0,
          restart.db.value(g) == 5 else { throw fault("插件离线时应分别显示待同步、待核对和已读取的目录值") }
    func pendingG(_ bridge: CatalogSync) throws -> PendingRating {
        let pending = queue(bridge, restart)
        guard let row = pending.rows.first(where: { $0.path == g.path(g.main) }),
              row.local?.stars == 5, row.lightroom == 0, row.common == nil else {
            throw fault("待回读的 G 应显示本机 5 星和目录未评分，不能把首次目录值当作共同值")
        }
        return row
    }
    guard try pendingG(offline).bridge == .timeout else { throw fault("未收到插件回读，必须提示核对插件") }
    try Data(other.path.utf8).write(to: box.appendingPathComponent("active"))
    offline.run(restart)
    waitFor { request() != nil }
    guard try pendingG(offline).bridge == .waiting else { throw fault("已提交的主照片应显示等待回读") }
    waitFor { !offline.running }
    guard try pendingG(offline).bridge == .differentCatalog(other.path),
          try restart.db.history(g).count == 1, request() == nil else {
        throw fault("插件最后报告其他目录时应提示切回，保留待同步项和历史")
    }
    let retry = CatalogSync(store: syncStore, folder: box)
    retry.run(restart)
    try respond(retry, requests: ["21\t0\t5\t" + g.path(g.main)], readback: "21\t5\n")
    precondition(restart.db.catalogStars[g.id] == 5)
    guard restart.mac.catalogIDs.contains(g.id),
          !restart.transferReview().imports.contains(where: { $0.id == g.id }),
          try restart.catalogReview().rows.first(where: { $0.shot?.id == g.id })?.lightroom == 5 else {
        throw fault("评分已回读的主照片仍被列作待导入或显示旧星级")
    }
    let history = try restart.db.history(g)
    precondition(history.count == 1)
    simulateCatalog("UPDATE Adobe_images SET rating=5 WHERE id_local=21;")
    do {
        let refreshing = CatalogQueuePanel(retry, restart)
        refreshing.refresh()
        try restart.db.set(c, 2)
        waitFor { !refreshing.loading }
        guard let row = refreshing.rows.first(where: { $0.path == c.path(c.main) }),
              row.local?.stars == 2, row.common == 4, row.bridge == nil else {
            throw fault("生成清单途中改分不能让旧列表盖掉新版本")
        }
    }
    retry.run(restart)
    try respond(retry, requests: ["15\t4\t2\t" + c.path(c.main)], readback: "15\t2\n") {
        try restart.db.set(c, 1)
        simulateCatalog("UPDATE Adobe_images SET rating=2 WHERE id_local=15;")
    }
    let newer = queue(retry, restart).rows.first { $0.path == c.path(c.main) }
    guard restart.db.value(c) == 1, retry.status.contains("待同步 1"),
          newer?.common == 2, newer?.lightroom == 2, newer?.local?.stars == 1, newer?.bridge == nil else {
        throw fault("上一版的回读不能将后续改分标为已同步")
    }
    retry.run(restart, manual: true)
    try respond(retry, requests: ["15\t2\t1\t" + c.path(c.main)], readback: "15\t1\n15\t3\n")
    guard restart.db.knownStars(c) == 1, retry.status.contains("待同步 1"),
          queue(retry, restart).rows.first(where: { $0.path == c.path(c.main) })?.bridge == .incomplete else {
        throw fault("同一主照片出现相互矛盾的回读时应等待重试")
    }
    guard restart.notice.contains("LumaBridge"), !restart.notice.contains("\n") else {
        throw fault("手动同步失败原因应直接出现在单行提示内")
    }
    retry.run(restart)
    try respond(retry, requests: ["15\t2\t1\t" + c.path(c.main)], readback: "15\t1\n")
    precondition(restart.db.conflict(c) == nil)
    simulateCatalog("UPDATE Adobe_images SET rating=1 WHERE id_local=15;")
    let web = try restart.db.change(c, to: 5, source: "Web")
    try restart.db.set(c, 4)
    retry.run(restart)
    try respond(retry, requests: ["15\t1\t4\t" + c.path(c.main)], readback: "15\t4\n") {
        simulateCatalog("UPDATE Adobe_images SET rating=4 WHERE id_local=15;")
        try restart.db.apply(web)
    }
    guard restart.db.conflict(c) == ["Mac": 4, "Web": 5], retry.status.contains("待核对 2") else {
        throw fault("回读期间出现的共享评分冲突必须保留并列入待核对")
    }
    retry.run(restart)
    waitFor { request() != nil || !retry.running }
    guard request() == nil else { throw fault("存在共享评分冲突时不应写回 Lightroom") }
    try restart.db.set(c, 0)
    retry.run(restart)
    try respond(retry, requests: ["15\t4\t0\t" + c.path(c.main)], readback: "15\t0\n")
    guard restart.db.unrated(c), restart.db.catalogStars[c.id] == 0 else { throw fault("核对后清分未生效") }
    try fm.moveItem(at: catalog, to: unavailable)
    retry.run(restart)
    waitFor { !retry.running }
    guard restart.mac.catalog == nil, restart.db.catalogStars.isEmpty, restart.db.unrated(c) else {
        throw fault("目录离线后应将导入状态标为未知，保留本机改分")
    }
    try fm.moveItem(at: unavailable, to: catalog)
    try retry.configure(.off, restart)
    retry.run(restart, manual: true)
    precondition(!retry.running)
    let emptyCatalog = base.appendingPathComponent("new.lrcat")
    try fm.copyItem(at: catalog, to: emptyCatalog)
    precondition(sqlite3_open(emptyCatalog.path, &fixture) == SQLITE_OK)
    precondition(sqlite3_exec(fixture, "DELETE FROM Adobe_images", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(fixture)
    Lightroom.selectCatalog(emptyCatalog, store: syncStore)
    restart.loadMac(catalog: emptyCatalog, roots: [photos])
    waitFor { !restart.macLoading }
    try restart.acceptCatalog(restart.catalogReview())
    try retry.configure(.automatic, restart)
    retry.run(restart)
    waitFor { !retry.running }
    precondition(retry.status.contains("待导入 7"))
    do {
        let panel = queue(retry, restart)
        let dialog = panel.dialog
        guard let view = dialog.accessoryView, view.fittingSize.height > 300,
              panel.rows.count == 7, panel.mode == .automatic,
              panel.rows.first(where: { $0.path == a.path(a.main) })?.values.contains("明确清除") == true,
              dialog.buttons.map(\.title).contains("保存并立即同步"), request() == nil else {
            throw fault("双向评分窗口应展示可核对的主照片清单和模式选择，打开窗口不能触发同步")
        }
    }
    let series = base.appendingPathComponent("series")
    try fm.createDirectory(at: series, withIntermediateDirectories: true)
    let seed = try Data(contentsOf: file(g.path(g.main)))
    for index in 1...101 {
        try (seed + Data([UInt8(index)])).write(to: series.appendingPathComponent("Series-\(index).JPG"))
    }
    restart.loadMac(catalog: emptyCatalog, roots: [series])
    waitFor { !restart.macLoading }
    for shot in restart.mac.photos { try restart.db.set(shot, 2) }
    let pages = queue(retry, restart)
    let preview = pages.dialog
    preview.layout()
    guard !preview.window.isVisible else { throw fault("测试须在隐藏窗口中执行") }
    var visible = Set(pages.rows.map(\.path))
    guard pages.counts[.missing] == 101, visible.count < 101 else { throw fault("大清单应分页并显示完整数量") }
    while pages.page < pages.pageCount {
        pages.page += 1
        visible.formUnion(pages.rows.map(\.path))
    }
    guard visible.count == 101 else { throw fault("待导入项目不可遗漏") }
    let last = pages.rows.map(\.path)
    pages.refresh()
    waitFor { !pages.loading }
    guard pages.rows.map(\.path) == last else { throw fault("刷新清单时不应强制回到第一页") }
    pages.query = "Series-1"
    pages.query = "sErIeS-99.jpg"
    waitFor { !pages.loading }
    guard pages.page == 1, pages.rows.map(\.path) == [series.appendingPathComponent("Series-99.JPG").path],
          request() == nil else { throw fault("快速搜索应只显示最后输入的结果，并回到第一页") }
    preview.window.close()
    Lightroom.selectCatalog(catalog, store: syncStore)
    guard retry.mode == .off, retry.checked == nil, queue(retry, restart).rows.isEmpty else {
        throw fault("切换目录后不应沿用原目录模式、检查时间和清单")
    }
    print("PASS · isolated LumaBridge, opt-in, clear, readback, restart, conflict and echo")
    print("PASS · LrC pending masters, catalog availability, plug-in feedback, search, paging and stale versions")
}
