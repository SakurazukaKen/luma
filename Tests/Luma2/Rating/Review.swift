import AppKit
import SQLite3

func checkPortraitCulling(_ root: URL, jpeg: Data) throws {
    let folder = root.appendingPathComponent("人物连评")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let names = ["A.jpg", "B.jpg", "C.jpg"]
    for (i, name) in names.enumerated() {
        try (jpeg + Data([UInt8(i)])).write(to: folder.appendingPathComponent(name))
    }
    let shots = assemble([[""] + names], root: folder.path).map { $0.identified(nil) }
    let db = try Ratings(root.appendingPathComponent("portrait.sqlite"))
    try db.index(shots, receipts: [:])
    let model = try db.saveProfile(ModelProfile(cn: "青"))
    for shot in shots {
        let subject = Occurrence(frame: db.annotationFrame(shot)!, box: [0, 0, 1, 1],
                                 role: .primary, model: model.id.uuidString)
        _ = try db.savePerson(subject, on: shot)
    }
    let browser = Browser(db)
    browser.library = shots
    browser.recount()
    browser.applySearch(PhotoSearch(include: [.model("青")]))
    waitForPhotos(browser)
    expect(browser.list.count == 3, "只用人物筛选出三张照片")
    browser.toggleZoom()
    browser.offset = NSPoint(x: 18, y: 32)
    browser.rate(4)
    browser.rate(5)
    expect(browser.current?.id == shots[0].id && db.value(shots[0]) == 5 &&
           browser.zoom && browser.offset == NSPoint(x: 18, y: 32), "人物筛选下连按 4、5 保留当前图、放大位置和最后评分")
    browser.rate(4, advance: true)
    browser.rate(5, advance: true)
    expect(browser.current?.id == shots[2].id && db.value(shots[0]) == 4 && db.value(shots[1]) == 5,
           "人物筛选下评分并前进连续命中两张")
    print("PASS · 纯人物筛选保留结果，连按评分和前进不丢输入")

    browser.select(0)
    browser.rebuild(browser.current?.id, at: browser.index, preserveView: true)
    expect(browser.current?.id == shots[0].id && browser.list.count == 3,
           "同范围异步刷新时保留已核对的照片")
    browser.select(2)
    browser.rate(5)
    browser.offset = NSPoint(x: 7, y: 15)
    browser.gridY = 8
    waitForPhotos(browser)
    expect(browser.current?.id == shots[2].id && db.value(shots[2]) == 5 && browser.zoom &&
           browser.offset == NSPoint(x: 7, y: 15) && browser.gridY == 8,
           "同范围后台筛选以刷新期间刚选择的照片和视口为准")
    print("PASS · 后台刷新保留选片期间的新输入、放大、平移和滚动位置")

    // A local snapshot and a readable temporary folder exercise both callbacks
    // of the shared loader without a paired device or a network connection.
    try SharedLibrary(db.url).prepare()
    func seed<T: Encodable>(_ sql: String, _ value: T) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db.db, sql, -1, &statement, nil) == SQLITE_OK else { throw TestError("共享样片表") }
        defer { sqlite3_finalize(statement) }
        try JSONEncoder().encode(value).withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), nil)
            expect(sqlite3_step(statement) == SQLITE_DONE, "写入临时共享样片")
        }
    }
    try seed("INSERT INTO shared_checkpoint VALUES (1, ?)", LibraryCheckpoint(root: folder.path, cursor: "1",
        total: shots.count, complete: true, lastSync: nil, excluded: [], aiExcluded: []))
    for (i, var shot) in shots.enumerated() {
        shot.sharedRevision = i + 1
        shot.evidence?.capture = Capture(day: "2026-01-04", captured: "2026:01:04 10:00:0\(i)")
        shot.sharedDigests = [shot.main: shot.evidence!.digest]
        try seed("INSERT INTO shared_photo VALUES ('\(i)', ?)", shot)
    }
    let shared = Browser(try Ratings(db.url))
    shared.root = folder.path
    shared.photoSearch = PhotoSearch(include: [.model("青")])
    prefs.set(shots[1].id, forKey: shared.lastKey)
    shared.load(checkShared: false)
    waitForPhotos(shared)
    expect(shared.current?.id == shots[1].id && shared.online && shared.offlineCount == 0,
           "共享快照与挂载先后完成时，人物筛选保留上次位置并更新在线数量")
    shared.toggleZoom()
    shared.offset = NSPoint(x: 7, y: 15)
    shared.gridY = 8
    shared.load(true, checkShared: false)
    waitForPhotos(shared)
    expect(shared.current?.id == shots[1].id && shared.zoom && shared.offset == NSPoint(x: 7, y: 15) &&
           shared.gridY == 8, "已挂载共享快照回填不重置放大和平移")
    print("PASS · 共享快照和挂载状态不会抢走上次选片或当前视口")

    let mac = root.appendingPathComponent("共享图库外的本地照片")
    let day = mac.appendingPathComponent("260104")
    try fm.createDirectory(at: day, withIntermediateDirectories: true)
    try jpeg.write(to: day.appendingPathComponent("D.jpg"))
    shared.applySearch(PhotoSearch())
    shared.loadMac(catalog: nil, roots: [mac])
    waitForPhotos(shared)
    expect(shared.list.count == 4 && shared.scopeDates.contains("260104"),
           "共享快照打开后到达的本机独有照片和日期默认可见")
    let positions = shared.filterOptions(locationsOnly: true)
    expect(positions.items.map(\.title) == ["全部位置", "已拷到 Mac", "仅在本地", "仅在 NAS"],
           "合并图库的位置菜单明确区分本地和 NAS")
    positions.performActionForItem(at: positions.indexOfItem(withTitle: "仅在 NAS"))
    expect(shared.list.count == 3 && shared.scopeDates.contains("260104") && shared.searchSummary.contains("仅在 NAS"),
           "仅在 NAS 筛选保留本机独有日期，列表和摘要仅含 NAS 独有照片")
    shared.setLocationFilter(.localOnly)
    shared.setDay("260104")
    expect(shared.list.map(\.main) == ["D.jpg"] && shared.current?.browseID != nil,
           "共享日期可以切到未读取内容摘要的本机独有日期")
    print("PASS · 共享索引和本机目录按已知副本汇总，无需读取本机照片内容")

    shared.setLocationFilter(.all)
    shared.setDay(nil)
    let order = shared.list.map(shared.db.identity)
    let middle = shots[1]
    shared.select(shared.list.firstIndex { $0.id == middle.id }!)
    shared.rate(3, advance: true)
    let next = shared.current?.id
    expect(shared.db.value(middle) == 3 && next == shots[2].id, "改星后按原顺序前进到下一张")
    let received = day.appendingPathComponent("别名.jpg")
    try fm.copyItem(at: file(middle.path(middle.main)), to: received)
    let copy = assemble([["", received.lastPathComponent]], root: day.path)[0].identified(nil)
    try shared.db.index([copy], receipts: [:])
    shared.loadMac(catalog: nil, roots: [mac])
    waitForPhotos(shared)
    expect(shared.list.map(shared.db.identity) == order && shared.current?.id == next,
           "打分前进后接收异名本机副本，保留 NAS 顺序和当前选片")
    shared.setFilter(.unrated)
    expect(!shared.list.contains { shared.db.identity($0) == shared.db.identity(middle) },
           "未评分仍移除已评分照片")
    shared.setFilter(.all)
    expect(shared.list.map(shared.db.identity) == order, "切回全部不把本机副本排到前面")
    for i in shared.library.indices {
        shared.library[i].evidence?.capture = Capture(day: "2026-01-04", captured: "2026:01:04 10:00:0\(2-i)")
    }
    shared.recount()
    shared.rebuild(shared.current?.id, at: shared.index, preserveView: true)
    expect(shared.list.map(shared.db.identity) == order, "后台清单顺序变化时保留本次选片顺序")
    shared.setDay("260104")
    shared.setDay(nil)
    expect(shared.list.prefix(3).map(shared.db.identity) == shots.reversed().map(shared.db.identity),
           "重新进入图库时使用最新的 NAS 拍摄时间")
    let updated = shared.list.map(shared.db.identity)
    shared.load(true, checkShared: false)
    waitForPhotos(shared)
    expect(shared.list.map(shared.db.identity) == updated, "刷新共享快照不改变已显示的顺序")
    let reopened = Browser(try Ratings(db.url))
    reopened.root = folder.path
    reopened.loadMac(catalog: nil, roots: [mac])
    waitForPhotos(reopened)
    reopened.load(checkShared: false)
    waitForPhotos(reopened)
    expect(reopened.list.map(reopened.db.identity) == order && reopened.list[1].main == copy.main,
           "重开后按 NAS 位置排列，同时优先显示本机副本")
    print("PASS · 评分接收、筛选、刷新和重新打开保留 NAS 顺序")

    try checkIndexedResume(root, shots: shots)
    let dates = Browser(try Ratings(root.appendingPathComponent("dates.sqlite")))
    dates.unified = true
    let examples: [(String, String?, String?)] = [
        ("P10", "2026-06-02", "09:00:00"), ("P2", "2026-06-02", "09:00:00"),
        ("DSC_0001", "2026-06-02", "11:00:00"), ("DSC_9999", "2026-06-02", "10:00:00"),
        ("旧", "2026-06-01", "08:00:00"), ("无时间", "2026-06-02", nil), ("未知", nil, nil)
    ]
    dates.library = examples.enumerated().map { i, row in
        var shot = assemble([["", row.0 + ".jpg"]], root: "/unmounted")[0]
        shot.sharedRevision = i + 1
        shot.evidence = PhotoEvidence(digest: "date-\(i)", stamp: nil, changeSeconds: 0, changeNanos: 0,
            capture: Capture(day: row.1, captured: row.2.map { row.1! + " " + $0 }))
        return shot
    }
    dates.recount()
    dates.rebuild()
    expect(dates.list.map(\.stem) == ["P2", "P10", "DSC_9999", "DSC_0001", "无时间", "旧", "未知"],
           "离线索引跨日倒序、日内正序，同秒按自然文件名，只有日期排在当日末尾")
    print("PASS · 离线拍摄时间排序覆盖同秒连拍、编号回绕及缺失时间")
}

func checkSourceResume(_ root: URL, jpeg: Data) throws {
    let source = root.appendingPathComponent("按来源续选", isDirectory: true)
    let session = "260101/专题/夜场"
    for folder in ["260102", "260101/早场", session] {
        let level = source.appendingPathComponent(folder, isDirectory: true)
        try fm.createDirectory(at: level, withIntermediateDirectories: true)
        for name in ["A.jpg", "B.jpg"] { try jpeg.write(to: level.appendingPathComponent(name)) }
    }
    func reopen() throws -> Browser {
        let browser = Browser(try Ratings(root.appendingPathComponent("resume.sqlite")))
        browser.startLibrary()
        waitForPhotos(browser)
        return browser
    }
    let browser = Browser(try Ratings(root.appendingPathComponent("resume.sqlite")))
    try browser.openSource(source)
    waitForPhotos(browser)
    expect(browser.currentSource?.folder.relative == "260102", "新来源从最新日期开始")
    browser.selectSourceFolder("260101")
    waitForPhotos(browser)
    browser.selectSourceFolder("260101/专题")
    waitForPhotos(browser)
    browser.select(1)
    expect(browser.currentSource?.folder.relative == session && browser.current?.main == "B.jpg",
           "按日期选到夜场第二张")
    let resumed = try reopen()
    expect(resumed.currentSource?.folder.relative == session && resumed.current?.main == "B.jpg" &&
           resumed.sourceSidebar.contains(session) && resumed.library.count == 2 && resumed.scannedSource == nil,
           "重开同一来源定位原日期、嵌套场次和所选照片，只加载当前层")
    print("PASS · 未绑定共享服务时按来源恢复日期、场次与当前照片")

    let disabled = dir(resumed.root + "/260105")
    try fm.createDirectory(at: disabled, withIntermediateDirectories: true)
    try jpeg.write(to: disabled.appendingPathComponent("跳过.jpg"))
    try fm.createDirectory(at: source.appendingPathComponent("260104"), withIntermediateDirectories: true)
    resumed.setExcluded(disabled.path, true)
    try fm.moveItem(at: source.appendingPathComponent(session), to: root.appendingPathComponent("改名"))
    let fallback = try reopen()
    expect(fallback.currentSource?.folder.relative == "260102" && fallback.current?.main == "A.jpg",
           "原场次移出后，自动跳过排除日期和没有照片的日期，打开最新可用日期")
    fallback.selectSourceFolder("260105")
    waitForPhotos(fallback)
    expect(fallback.current?.main == "跳过.jpg", "手动切换仍可浏览已排除文件夹")
    expect(try reopen().currentSource?.folder.relative == "260102", "已排除的上次位置不自动恢复")
    print("PASS · 续选跳过失效目录、空日期和已排除日期，手动浏览仍可用")
}

func checkSharedReads(_ root: URL, jpeg: Data) throws {
    let url = root.appendingPathComponent("共享.jpg")
    try jpeg.write(to: url)
    var shot = assemble([["", "共享.jpg"]], root: root.path)[0].identified(nil)
    shot.sharedRevision = 7
    shot.sharedDigests = [shot.main: shot.evidence!.digest]
    var reads = 0
    func read(_ file: URL) throws -> Data {
        reads += 1
        return try streamHash(file)
    }
    expect(render(Request(shot: shot, quality: .view)) != nil &&
           InfoRequest(shot: shot, stamp: "shared").read() != nil, "共享样片可打开预览和照片信息")
    try shot.validateShared(shot.main, read: read)
    expect(reads == 0, "预览、照片信息和原大共用已核对的文件版本，不重复完整读取")
    shot.sharedRevision = 8
    try shot.validateShared(shot.main, read: read)
    expect(reads == 1, "共享修订变更后重核摘要")
    expect((try? shot.validateShared(shot.main, digest: Data(repeating: 0, count: 32))) == nil,
           "传输和分析提供的实际摘要不能用预览记录替代")
    var changed = jpeg
    changed[changed.count - 1] ^= 1
    try changed.write(to: url, options: .atomic)
    expect((try? shot.validateShared(shot.main, read: read)) == nil && reads == 2 &&
           render(Request(shot: shot, quality: .detail)) == nil, "同路径同大小换入文件必须拒绝旧摘要和评分下的画面")
    print("PASS · 共用共享成员的校验结果，保留版本、替换和真实传输摘要检查")
}

func checkFolderStatistics(_ root: URL, jpeg: Data) throws {
    let folder = root.appendingPathComponent("目录统计")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    for name in ["A.jpg", "B.jpg"] {
        try jpeg.write(to: folder.appendingPathComponent(name))
    }
    let db = try Ratings(root.appendingPathComponent("counts.sqlite"))
    let photos = try SourceFolder(root: folder.path, relative: "", flag: StopFlag()).photos
    var reads = 0
    func receipts() -> [String: BinMember] { reads += 1; return [:] }
    try db.index([photos[0]], receipts: receipts())
    try db.index(photos, receipts: receipts())
    expect(reads == 0, "无新增摘要和旧路径评分时，目录首屏和补齐不遍历历史任务")
    let checked = photos[0].identified(nil)
    try db.index([checked], receipts: receipts())
    expect(reads == 1, "新增真实摘要时仍用历史凭据核对原照片身份")
    print("PASS · 仅在需要绑定历史原片身份时读取任务凭据")

    let browser = Browser(db)
    browser.root = folder.path
    browser.mac.photos = [checked]
    db.present = [checked.id]
    browser.recount()
    let listing = try SourceFolder(root: folder.path, relative: "", flag: StopFlag(), cached: db.identities.cached)
    browser.showSource(SourceSelection(folder: listing, page: nil, firstScreen: true),
                       visible: [listing.photos[0]], receipts: [:], preserving: false)
    browser.rate(4)
    expect(browser.macRated == 1 && browser.countRated == 1 && browser.combined.rated == 1,
           "同一文件在来源和本机各记一张，合并图库不重复计星")
    browser.showSource(SourceSelection(folder: listing, page: nil), visible: listing.photos,
                       receipts: [:], preserving: true)
    let counts = [browser.eligibleCount, browser.countRated, browser.macEligibleCount, browser.macRated,
                  browser.combined.count, browser.combined.eligible, browser.combined.rated]
    expect(counts == [2, 1, 1, 1, 2, 2, 1] && browser.combined.photos.map(\.main) == ["A.jpg", "B.jpg"],
           "同目录首屏补齐时融合本机和已加载的来源范围")
    browser.recount()
    expect(counts == [browser.eligibleCount, browser.countRated, browser.macEligibleCount, browser.macRated,
                      browser.combined.count, browser.combined.eligible, browser.combined.rated],
           "补齐范围数量与完整统计一致")
    print("PASS · 来源和本机重叠的即时评分与补齐后统计一致")

    _ = try db.set(checked, 0)
    browser.showSource(SourceSelection(folder: listing, page: nil), visible: listing.photos,
                       receipts: [:], preserving: true)
    expect(browser.macRated == 0 && browser.combined.rated == 0 && browser.countRated == 0,
           "其余来源的评分变化会使复用的本机统计失效")
    browser.sharedExcluded = [folder.path]
    browser.showSource(SourceSelection(folder: listing, page: nil), visible: listing.photos,
                       receipts: [:], preserving: true)
    expect(browser.macEligibleCount == 0 && browser.combined.eligible == 0 && browser.eligibleCount == 0,
           "更新的排除范围立即应用到复用的本机统计")
    print("PASS · 评分与排除范围变更后重新核对本机统计")

    browser.sharedExcluded = []
    let first = SourceSelection(folder: listing, page: nil, firstScreen: true)
    let full = SourceSelection(folder: listing, page: nil)
    var job = TransferJob(route: .backup, source: root.path, destination: folder.path, items: [])
    job.failures[checked.id] = "延后核验"
    browser.transfers.jobs = [job]
    browser.showSource(first, visible: [listing.photos[0]], receipts: [:], preserving: false)
    expect(db.backupState[checked.id] == nil && browser.current?.id == checked.id,
           "首屏能直接选片，历史任务稍后再核对")
    browser.showSource(full, visible: listing.photos, receipts: [:], preserving: true)
    expect(db.backupState[checked.id] == nil, "补齐选片范围时不阻塞主线程等待任务记录")
    browser.setFilter(.backupConflict)
    let limit = Date().addingTimeInterval(3)
    while browser.list.isEmpty && Date() < limit {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    expect(browser.list.map(\.id) == [checked.id] && db.backupState[checked.id] == .backupConflict,
           "后台核对完成后刷新正在使用的备份筛选")
    expect(browser.copyStatus(checked) == "备份冲突", "选片时保留真实备份冲突提示")
    browser.toggleZoom()
    browser.showSource(full, visible: listing.photos, receipts: [:], preserving: true)
    expect(browser.current?.id == checked.id && browser.zoom, "刷新已有备份筛选时保留当前照片和视口")
    browser.setFilter(.all)
    browser.showSource(full, visible: listing.photos, receipts: [:], preserving: true)
    browser.transfers.jobs = []
    browser.refreshBackupStates()
    RunLoop.main.run(until: Date().addingTimeInterval(0.04))
    expect(db.backupState.isEmpty && browser.list.count == 2, "旧的任务记录不能覆盖最新的备份范围")
    print("PASS · 首屏和补齐不会同步核对历史任务，结果仅更新对应范围")

    let local = root.appendingPathComponent("本机统计")
    try fm.createDirectory(at: local, withIntermediateDirectories: true)
    let dst = local.appendingPathComponent(checked.main)
    try jpeg.write(to: dst)
    let duplicate = assemble([["", checked.main]], root: local.path)[0].identified(nil)
    let src = folder.appendingPathComponent(checked.main)
    var download = TransferJob(route: .download, source: folder.path, destination: root.path,
                               items: [BatchInput(photo: checked, rating: 0)])
    download.proofs[checked.id] = [Proof(source: src, destination: dst, original: try FileStamp.read(src),
                                          copy: try FileStamp.read(dst), digest: try streamHash(src))]
    browser.transfers.jobs = [download]
    browser.mac.photos = [duplicate]
    browser.refreshBackupStates()
    expect(db.backupState[checked.id] == .backedUp, "备份状态仍核对本机和来源的有效凭据")
    expect(browser.copyStatus(checked) == "已备份", "有备份记录的照片仍显示已备份")
    browser.mac.photos = []
    browser.refreshBackupStates()
    expect(db.backupState.isEmpty, "本机范围移除后不沿用旧的备份索引")
    print("PASS · 移除本机副本后不会复用旧的备份状态")
}
