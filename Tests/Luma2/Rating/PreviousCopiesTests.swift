import Foundation

private func checkPreviousDownload(_ parent: URL, jpeg: Data) throws {
    let area = parent.appendingPathComponent("旧下载", isDirectory: true)
    let old = area.appendingPathComponent("Luma", isDirectory: true)
    let records = old.appendingPathComponent("Transfers", isDirectory: true)
    let root = area.appendingPathComponent("NAS", isDirectory: true)
    let remote = root.appendingPathComponent("2026/260103/早场", isDirectory: true)
    let target = parent.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("旧下载/Mac", isDirectory: true)
    for folder in [remote, target] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data("RAW-Download".utf8).write(to: remote.appendingPathComponent("D.ARW"))
    try jpeg.write(to: remote.appendingPathComponent("D.JPG"))
    let source = assemble([["", "D.ARW", "D.JPG"]], root: remote.path)[0]
    let item = BatchInput(photo: source, rating: 3, catalogDate: "260106")
    let download = try StagedGroup(item, base: target, nas: false)
    try download.write(editRating: true) { _, _ in }
    var job = TransferJob(route: .download, source: root.path, destination: target.path, items: [item])
    job.proofs[source.id] = try download.verify { _, _ in }
    job.finished = true
    try job.save(in: records)
    let legacy = try Ratings(old.appendingPathComponent("ratings.sqlite"))
    let localID = download.folder.path + "/d"
    try legacy.link(source.id, localID)
    try legacy.set(source.id, 4)

    let db = try Ratings(area.appendingPathComponent("Luma2/ratings.sqlite"))
    func inventory() -> LocalIndex {
        var index = LocalIndex()
        let copies = index.includePreviousCopies(directory: db.directory, root: root.path, target: target.path)
        db.identities.installPreviousCopies(copies)
        return index
    }
    let copies = inventory()
    expect(copies.photos.map(\.id) == [localID] && copies.previousOnly == [localID] && copies.managedPhotos.isEmpty,
           "已拷到 Mac 的下载回执仅提供只读本机副本")
    let local = copies.photos[0], current = source.browsed(nil)
    expect(local.files == ["D.ARW", "D.JPG", "D.xmp"] && local.date == "260103" &&
           db.identity(local) == db.identity(current) && db.value(local) == 4 && db.value(current) == 4,
           "下载生成的 XMP 随本机组保留，按来源拍摄日期和旧库最后星级选片")
    let marker = download.folder.appendingPathComponent(TransferReceipt.name(source.stem))
    let complete = try Data(contentsOf: marker)
    try JSONEncoder().encode(TransferReceipt(files: local.files)).write(to: marker, options: .atomic)
    expect(inventory().photos.isEmpty, "下载回执不能绕过未完成的传输标记")
    try complete.write(to: marker, options: .atomic)
    try (jpeg + Data([1])).write(to: remote.appendingPathComponent("D.JPG"), options: .atomic)
    expect(db.value(source.browsed(nil)) == 0, "来源换 JPG 后不继承旧下载评分")
    let other = BatchInput(photo: source, rating: 3, catalogDate: "260107")
    let replacement = try StagedGroup(other, base: target, nas: false)
    try replacement.write(editRating: true) { _, _ in }
    var conflict = TransferJob(route: .download, source: root.path, destination: target.path, items: [other])
    conflict.proofs[source.id] = try replacement.verify { _, _ in }
    conflict.finished = true
    try conflict.save(in: records)
    expect(inventory().photos.isEmpty, "同一来源路径有不同配对 JPG 的历史回执，不能仅按相同 RAW 推断本机版本")
    conflict.finished = false
    try conflict.save(in: records)
    expect(inventory().photos.map(\.id) == [localID], "未完成的下载不能取代已完成的旧回执")
    try Data("不同附属文件".utf8).write(to: download.folder.appendingPathComponent("D.xmp"), options: .atomic)
    expect(inventory().photos.isEmpty, "下载生成的 XMP 改变后不载入不完整照片组")
    print("PASS · 旧下载回执核对两端配对版本和附加 XMP，按拍摄日与旧库最后星级只读选片")
}

private func checkPreviousDateFolders(_ parent: URL, jpeg: Data) throws {
    let area = parent.appendingPathComponent("旧接收目录跨日", isDirectory: true)
    let old = area.appendingPathComponent("Luma", isDirectory: true)
    let source = area.appendingPathComponent("260201/NAS", isDirectory: true)
    let target = area.appendingPathComponent("Mac", isDirectory: true)
    let legacy = try Ratings(old.appendingPathComponent("ratings.sqlite"))
    var job = TransferJob(route: .backup, source: target.path, destination: source.path, items: [])
    func add(_ name: String, _ path: String, _ stars: Int, received: String = "260105") throws {
        let local = target.appendingPathComponent(received, isDirectory: true)
        let remote = source.appendingPathComponent(path, isDirectory: true)
        for folder in [local, remote] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let original = assemble([["", name]], root: local.path)[0]
        let copy = assemble([["", name]], root: remote.path)[0]
        let from = local.appendingPathComponent(name), to = remote.appendingPathComponent(name)
        try (jpeg + Data(name.utf8)).write(to: from)
        let hash = try streamHash(from, to: to)
        job.items.append(BatchInput(photo: original, rating: stars))
        job.proofs[original.id] = [try Proof(source: from, destination: to, original: FileStamp.read(from),
                                             copy: FileStamp.read(to), digest: hash)]
        try legacy.link(copy.id, original.id)
        if stars > 0 { try legacy.set(copy.id, stars) }
    }
    try add("A.JPG", "260105", 4)
    try add("B.JPG", "260105", 0)
    try add("C.JPG", "2026-01-04 外景", 3)
    try add("D.JPG", "2026-01-04 棚拍", 0)
    try add("E.JPG", "2026/260103/早场", 5)
    try add("F.JPG", "2026/260103/晚场", 0)
    try add("G.JPG", "2026/260103", 0)
    try add("260301.JPG", "未归档", 0, received: "260102")
    // Match two mixed dates with and without a local copy at the first position.
    let mixed = "260101", next = "251231"
    func date(_ day: String, prefix: String, count: Int, copies: Set<Int>) throws -> [String] {
        let folder = source.appendingPathComponent(day, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return try (1...count).map { n in
            let name = String(format: "%@%03d.JPG", prefix, n)
            if copies.contains(n) { try add(name, day, 4, received: "260104") }
            else { try jpeg.write(to: folder.appendingPathComponent(name)) }
            return name
        }
    }
    let names = try date(mixed, prefix: "P", count: 480, copies: Set(stride(from: 16, to: 480, by: 16)))
    let otherNames = try date(next, prefix: "L", count: 413, copies: Set(stride(from: 1, to: 401, by: 4)))
    let night = source.appendingPathComponent(next, isDirectory: true)
    let proof = job.proofs[target.path + "/260104/l001"]!.first!
    let complete = TransferReceipt(files: ["L001.JPG"], complete: true, sha256: ["L001.JPG": proof.digest])
    try JSONEncoder().encode(complete).write(to: night.appendingPathComponent(TransferReceipt.name("L001")))
    try jpeg.write(to: night.appendingPathComponent("L001a.JPG"))
    let pending = TransferReceipt(files: ["L001a.JPG"])
    try JSONEncoder().encode(pending).write(to: night.appendingPathComponent(TransferReceipt.name("L001a")))
    job.finished = true
    try job.save(in: old.appendingPathComponent("Transfers", isDirectory: true))
    let index: Snapshot = [["2026-01-04 棚拍", "D.JPG"], [mixed] + names, [next, "L001a.JPG"] + otherNames]
    try JSONEncoder().encode(index).write(to: old.appendingPathComponent(indexURL(source.path).lastPathComponent))

    LibrarySettings.reset()
    prefs.removeObject(forKey: "checkedOriginalSource")
    let oldPrefs = LibrarySettings.originalPreferences
    oldPrefs.set(source.path, forKey: "root")
    oldPrefs.set(target.path, forKey: "target")
    defer {
        oldPrefs.removeObject(forKey: "root")
        oldPrefs.removeObject(forKey: "target")
        LibrarySettings.reset()
    }
    let excluded = target.appendingPathComponent("260105", isDirectory: true)
    LibrarySettings.inheritSourceIfNeeded { ["root": source.path, "excludedFolders": [excluded.path], "aiExcludedFolders": []] }
    let browser = Browser(try Ratings(area.appendingPathComponent("Luma2/ratings.sqlite")))
    browser.startLibrary()
    waitForPhotos(browser)
    expect(browser.mac.photos.count == 8 + 29 + 100, "只读旧评分库时应载入全部已核验的本机副本")
    try testRatingPages(browser)
    browser.setLocationFilter(.onMac)
    expect(browser.currentSource?.folder.relative == "260105" && Set(browser.list.map(\.main)) == ["A.JPG", "B.JPG"] &&
           browser.currentDateProgress?.label == "1 / 2", "同一接收目录分三日备份，本机列表与有分数只计所选 NAS 日期")
    expect(browser.macDays["260102"]?.map(\.main) == ["260301.JPG"] && browser.mac.managedPhotos.isEmpty,
           "回执相对目录没有拍摄日才沿用接收日，来源之外的路径和文件名不能冒充拍摄日")
    browser.setFilter(.rated)
    expect(browser.list.map(\.folder) == [source.path + "/260105"] && browser.currentDateProgress?.label == "1 / 2",
           "排除旧接收目录按实际副本生效，可按星级选中 NAS 副本且不改变日期进度")
    var explicit = LocalIndex.read(catalog: nil, roots: [excluded])
    _ = explicit.includePreviousCopies(directory: browser.db.directory, root: source.path, target: target.path)
    expect(explicit.managedPhotos.count == 7 && explicit.managedPhotos.allSatisfy { $0.date == "260105" },
           "显式管理的目录继续按本机日期分组")
    print("PASS · 跨日回执按 NAS 日期选片和计数，保留未注明日期、本机目录和按副本排除规则")

    browser.selectSourceFolder("2026")
    waitForPhotos(browser)
    let deadline = Date().addingTimeInterval(3)
    browser.requestDateProgress(["2026-01-04 棚拍"])
    guard let other = browser.sourceSidebar.sections["2026"]?.first(where: { $0.path == "2026-01-04 棚拍" })
    else { throw TestError("缺少同日棚拍目录") }
    while (browser.currentDateProgress == nil || browser.dateProgress(for: other) == nil) && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(browser.list.map(\.main) == ["G.JPG"] && browser.currentDateProgress?.label == "1 / 3",
           "日期进度包含所有子场次，本层列表不混入子场次的旧副本")
    expect(browser.dateProgress(for: other)?.label == "0 / 1", "未打开的同日场次使用各自目录的旧进度")
    browser.selectSourceFolder("2026/260103/晚场")
    expect(browser.list.map(\.main) == ["F.JPG"] && browser.current?.folder == excluded.path &&
           browser.currentSource?.firstScreen == true && browser.library.isEmpty && browser.scanning != nil,
           "场次命中已核对的 Mac 副本时立即显示本机照片，等待来源时不把它当作 NAS 原片")
    waitForPhotos(browser)
    expect(browser.list.map(\.main) == ["F.JPG"], "切到同日子场次时不混入其他场次的旧副本")
    let reopened = Browser(try Ratings(browser.db.url))
    reopened.startLibrary()
    waitForPhotos(reopened)
    expect(reopened.current?.main == "F.JPG" && reopened.currentSource?.folder.relative == "2026/260103/晚场",
           "首屏使用 Mac 副本时仍按来源目录恢复到上次的场次和照片")
    browser.selectSourceFolder("2026-01-04 外景")
    waitForPhotos(browser)
    expect(browser.list.map(\.main) == ["C.JPG"] && browser.currentDateProgress?.label == "1 / 1",
           "同日带不同后缀的 NAS 目录各自计数和选片")
    print("PASS · 同日旧副本按来源目录分场次，整日进度、未打开目录和当前选片范围各自准确")

    func duringOpen(_ check: @escaping () -> Void) {
        var observing = true
        func sample() {
            guard observing, browser.scanning != nil || browser.searching else { return }
            check()
            DispatchQueue.main.async { sample() }
        }
        sample()
        waitForPhotos(browser)
        observing = false
    }

    browser.setLocationFilter(.all)
    browser.selectSourceFolder(mixed)
    browser.select(1)
    let chosen = browser.current!
    expect(chosen.main == "P032.JPG" && browser.mac.previousOnly.contains(chosen.id),
           "等待名称时可先选择同一场次的本机副本")
    browser.rate(3)
    var early = false
    duringOpen {
        guard !early, browser.currentSource?.firstScreen == true, browser.list.count == 480 else { return }
        early = true
        expect(browser.list.map(\.main) == names && browser.list.filter { browser.mac.previousOnly.contains($0.id) }.count == 29,
               "名称按 NAS 顺序排列，保留预读窗口之外的全部 29 份本机副本")
        expect(browser.current?.id == chosen.id && browser.index == 31 && browser.current.map(browser.db.value) == 3,
               "名称到达前已选中和评分的本机照片不能跳到 NAS 首张")
    }
    expect(early, "混合日期更新中就应显示 480 个位置")
    browser.undo()
    expect(browser.current?.id == chosen.id && browser.current.map(browser.db.value) == 4 &&
           browser.currentDateProgress?.label == "29 / 480", "目录补齐后保留选片、旧评分撤销和整日进度")

    browser.selectSourceFolder(next)
    var sawRemote = false
    duringOpen {
        if !sawRemote, browser.currentSource?.firstScreen == true,
           browser.list.contains(where: { $0.main == "L002.JPG" && $0.canRate }) {
            sawRemote = true
            expect(browser.current?.main == "L001.JPG" && browser.current.map { browser.mac.previousOnly.contains($0.id) } == true &&
                   !browser.list.contains { $0.main == "L001a.JPG" },
                   "保留首张本机副本，已经确定传输未完成的来源名称不占用位置")
            browser.select(browser.list.count - 1)
            expect(browser.current?.main == "L413.JPG" && browser.current?.canRate == false,
                   "远端名称在按需核对前只供跳转")
        }
        if sawRemote {
            expect(browser.list.count == 413 && browser.current?.main == "L413.JPG",
                   "完整目录合并时列表和选中位置不能缩回已核对的子集")
        }
    }
    expect(sawRemote && browser.list.map(\.main) == otherNames && browser.current?.main == "L413.JPG" &&
           browser.currentDateProgress?.label == "100 / 413", "跳转后仍留在同一张 NAS 照片，未完成传输不计入总数")

    browser.selectSourceFolder(next)
    browser.selectSourceFolder(mixed, resume: source.path + "/" + mixed + "/p032")
    var resumed = false
    duringOpen {
        guard !resumed, browser.currentSource?.firstScreen == true, browser.list.count == 480 else { return }
        resumed = true
        expect(browser.current?.id == chosen.id && browser.index == 31, "按来源文件名恢复到目标本机副本")
        browser.setLocationFilter(.onMac)
        expect(browser.list.count == 29 && browser.current?.id == chosen.id, "位置筛选只保留已核对的本机副本")
        browser.setLocationFilter(.all)
    }
    expect(resumed && browser.current?.id == chosen.id && browser.index == 31, "还原位置条件和完整目录后仍选中同一副本")
    print("PASS · 混合日期保留本机副本，可提前跳转到 NAS 尾张，合并后选片、评分和进度稳定")

    browser.selectSourceFolder("2026/260103/早场")
    waitForPhotos(browser)
    browser.setLocationFilter(.all)
    browser.showUnifiedLibrary()
    waitForPhotos(browser)
    expect(browser.scopeDates.contains("260103") && !browser.scopeDates.contains("2026"),
           "从年、日、场次回到全部已加载时来源照片仍归拍摄日")
    browser.setDay("260103")
    let ready = Date().addingTimeInterval(3)
    while browser.currentDateProgress == nil && Date() < ready {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(Set(browser.list.map(\.main)) == ["E.JPG", "F.JPG", "G.JPG"] && browser.currentDateProgress?.label == "1 / 3",
           "按拍摄日汇总所有副本，日期列表与进度一致")
    browser.setFilter(.rated)
    expect(browser.list.map(\.folder) == [source.path + "/2026/260103/早场"],
           "排除本机副本后，跨层来源按拍摄日仍可筛选")
    print("PASS · 从年、日、场次切换到全部已加载，不产生以年份为名的拍摄日期")
}

func checkPreviousCopies(_ parent: URL, jpeg: Data) throws {
    try checkPreviousDownload(parent, jpeg: jpeg)
    try checkPreviousDateFolders(parent, jpeg: jpeg)
    let area = parent.appendingPathComponent("旧回执", isDirectory: true)
    let old = area.appendingPathComponent("Luma", isDirectory: true)
    let source = area.appendingPathComponent("NAS", isDirectory: true)
    let target = parent.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("旧回执/Mac", isDirectory: true)
    let local = target.appendingPathComponent("260101", isDirectory: true)
    let remote = source.appendingPathComponent("260102", isDirectory: true)
    for folder in [local, remote] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let names = ["A.ARW", "A.JPG"]
    let original = assemble([[""] + names], root: local.path)[0]
    let copy = assemble([[""] + names], root: remote.path)[0]
    var job = TransferJob(route: .backup, source: target.path, destination: source.path,
                          items: [BatchInput(photo: original, rating: 4)])
    job.proofs[original.id] = try names.map { name in
        let from = local.appendingPathComponent(name), to = remote.appendingPathComponent(name)
        try (name == "A.ARW" ? Data("RAW".utf8) : jpeg).write(to: from)
        let hash = try streamHash(from, to: to)
        return try Proof(source: from, destination: to, original: FileStamp.read(from), copy: FileStamp.read(to), digest: hash)
    }
    job.finished = true
    let records = old.appendingPathComponent("Transfers", isDirectory: true)
    try job.save(in: records)
    try jpeg.write(to: local.appendingPathComponent("不在回执中.jpg"))
    let legacy = try Ratings(old.appendingPathComponent("ratings.sqlite"))
    try legacy.link(copy.id, original.id)
    try legacy.set(copy.id, 4)
    let db = try Ratings(area.appendingPathComponent("Luma2/ratings.sqlite"))
    try db.index([], receipts: [:])
    LibrarySettings.reset()
    prefs.removeObject(forKey: "checkedOriginalSource")
    let oldPrefs = LibrarySettings.originalPreferences
    oldPrefs.set(source.path, forKey: "root")
    oldPrefs.set(target.path, forKey: "target")
    defer {
        oldPrefs.removeObject(forKey: "root")
        oldPrefs.removeObject(forKey: "target")
        LibrarySettings.reset()
    }
    LibrarySettings.inheritSourceIfNeeded()
    let browser = Browser(db)
    browser.startLibrary()
    waitForPhotos(browser)
    expect(browser.mac.photos.map(\.id) == [original.id] && browser.mac.photos.first?.browseID != nil &&
           browser.mac.photos.first?.evidence == nil && browser.mac.scannedRoots.isEmpty &&
           browser.mac.requestedCatalog == nil && browser.transfers.jobs.isEmpty && db.locations.isEmpty &&
           db.identities.cached.isEmpty && db.stars.isEmpty && LibrarySettings().localRoots.isEmpty,
           "仅浏览同源已核验的旧副本，保持旧库、任务及默认目录独立")
    print("PASS · 只读核对旧回执，只载入回执中仍在本机的照片")
    let localPhoto = browser.mac.photos[0]
    guard let remotePhoto = browser.library.first else { throw TestError("缺少临时来源照片") }
    let digest = try streamHash(local.appendingPathComponent("A.ARW")).base64EncodedString()
    let receipts = PreviousCopies.receipts(directory: db.directory, root: source.path, target: target.path)
    var migrated = assemble([["2026/2026-01-02"] + names], root: source.path)[0]
    migrated.evidence = PhotoEvidence(digest: digest, stamp: nil, changeSeconds: -1, changeNanos: -1)
    migrated.sharedDigests = Dictionary(uniqueKeysWithValues: job.proofs[original.id]!.map {
        ($0.source.lastPathComponent, $0.digest.base64EncodedString())
    })
    let corrections = db.identities.corrections
    expect(RatedDownloads.previouslyReceived(migrated, local: localPhoto, corrections: corrections),
           "来源路径改变时按旧整组回执与当前本地文件版本关联")
    migrated.sharedDigests?["A.JPG"] = digest
    expect(!RatedDownloads.previouslyReceived(migrated, local: localPhoto, corrections: corrections),
           "同名配对 JPG 被替换时不可凭旧回执跳过接收")
    print("PASS · 旧上传回执匹配已迁移的 NAS 目录，保留配对文件变化检测")
    expect(receipts.agreedStars == [digest: 4] &&
           PreviousCopies.receipts(directory: db.directory, root: source.path, target: remote.path).agreedStars.isEmpty,
           "回执独立对账只输出同一来源和接收目录的主片摘要及旧库正星")
    try testMacStars(db.directory, digest: digest, remote: remotePhoto, local: localPhoto)
    try legacy.set(copy.id, 0)
    try testZeroReceipt(db.directory, local: localPhoto, digest: digest)
    try legacy.set(copy.id, 4)
    let snapshot = RatingSnapshot(db)
    // A previously opened SMB page may already carry two real ctimes.
    let earlier = remotePhoto.browsed(nil) { name -> BrowseVersion.Member? in
        var info = stat()
        guard lstat(remotePhoto.path(name), &info) == 0 else { return nil }
        info.st_ctimespec.tv_sec = info.st_mtimespec.tv_sec - 10
        return BrowseVersion.Member(info)
    }
    let rechecked = try? earlier.identifiedForAction(onSMB: { _ in true }, previous: snapshot)
    expect(rechecked?.frameVersion == remotePhoto.identified(nil).frameVersion &&
           (try? earlier.identifiedForAction(onSMB: { _ in true })) == nil && db.identities.cached.isEmpty,
           "旧回执提供两份文件摘要，能在 SMB 时间再次变化时核准重新读取的画面")
    expect(db.identity(remotePhoto) == digest && db.identity(localPhoto) == digest &&
           browser.mac.knownSourceIdentities == [digest] && browser.mac.previousOnly == [original.id] &&
           db.value(remotePhoto) == 4 && db.value(localPhoto) == 4 &&
           browser.currentDateProgress?.label == "1 / 1" && browser.macDates == ["260102"] &&
           browser.combined.local.progress["260102"]?.label == "1 / 1" &&
           snapshot.previousProgress(for: copy)?.identity == digest && snapshot.previousProgress(for: copy)?.rated == true,
           "同一张原片按回执的 NAS 拍摄日汇总，旧接收日期不再单列，未打开日期也能读取旧星级")
    browser.setLocationFilter(.onMac)
    browser.setFilter(.rated)
    expect(browser.list.map(\.id) == [original.id], "同一照片按位置和星级筛选，优先本机副本")
    browser.setLocationFilter(.localOnly)
    expect(browser.list.isEmpty, "另一日期已有迁移回执的副本不可误判为仅在本地")
    print("PASS · 迁移回执连接跨日副本和两侧评分，未打开日期使用上次记录")

    browser.setFilter(.all)
    browser.setLocationFilter(.onMac)
    browser.rate(0)
    let changes = try db.history(remotePhoto)
    expect(changes.count == 1 && changes[0].localOnly && changes[0].source == "Mac" &&
           db.value(remotePhoto) == 0 && db.value(localPhoto) == 0 &&
           RatingSnapshot(db).previousProgress(for: copy)?.rated == false &&
           browser.currentDateProgress?.label == "0 / 1" &&
           browser.combined.local.progress["260102"]?.label == "0 / 1",
           "新版显式清零优先于历史星级，改星留在本机，两端和日期进度同时更新")
    let reopened = Browser(try Ratings(db.url))
    reopened.startLibrary()
    waitForPhotos(reopened)
    expect(reopened.current.map(reopened.db.value) == 0 && reopened.currentDateProgress?.label == "0 / 1",
           "重开后保留明确清零")
    browser.undo()
    expect(db.value(localPhoto) == 4 && db.value(remotePhoto) == 4 &&
           browser.currentDateProgress?.label == "1 / 1", "撤销清零恢复之前看到的星级")
    browser.rate(5)
    expect(db.value(localPhoto) == 5 && db.value(remotePhoto) == 5 && legacy.stars[copy.id] == 4,
           "新版打星优先于历史星级并保留旧库")
    try db.identities.prepareSharing([digest], legacy: db.legacy.positiveStars)
    expect(try db.identities.pendingRatings([digest]).isEmpty, "旧回执和本机打星不得自行进入共享队列")
    print("PASS · 新版打星与清零优先，重开、撤销、日期更新及共享队列隔离")

    let early = Browser(try Ratings(area.appendingPathComponent("Luma2/早选.sqlite")))
    early.load(checkShared: false)
    waitForPhotos(early)
    early.rate(0)
    early.loadMac()
    waitForPhotos(early)
    expect(early.db.value(remotePhoto) == 0 && early.db.value(localPhoto) == 0 &&
           early.currentDateProgress?.label == "0 / 1", "历史索引晚到时不覆盖首屏已明确清零的评分")
    early.undo()
    expect(early.db.value(remotePhoto) == 4 && early.db.value(localPhoto) == 4,
           "撤销历史索引载入前的操作，应恢复无本机评分时的历史值")
    let prior = try Ratings(area.appendingPathComponent("Luma2/重开.sqlite"))
    try prior.index([remotePhoto], receipts: [:])
    try prior.set(remotePhoto, 2)
    let resumed = Browser(try Ratings(prior.url))
    resumed.startLibrary()
    waitForPhotos(resumed)
    expect(resumed.db.value(remotePhoto) == 2 && resumed.db.value(localPhoto) == 2,
           "新版原本已保存的浏览评分覆盖旧版历史值")
    print("PASS · 异步回执与已有本机浏览评分、首屏清分和撤销相容")

    let sync = Browser(try Ratings(area.appendingPathComponent("Luma2/手动同步.sqlite")))
    sync.startLibrary()
    waitForPhotos(sync)
    try sync.db.identities.prepareSharing([digest], legacy: sync.db.legacy.positiveStars)
    try sync.prepareSharedEdits([digest], flag: StopFlag())
    expect(try sync.db.identities.pendingRatings([digest]).isEmpty,
           "只核验浏览改动，未回放 NAS 评分版本时不能发布历史星级")
    let changed = try sync.db.set(remotePhoto, 3)
    try sync.prepareSharedEdits([digest], flag: StopFlag())
    let outgoing = try sync.db.identities.pendingRatings([digest]).map(\.0)
    expect(outgoing.count == 1 && outgoing.first?.id == changed.id && outgoing.first?.photo == digest &&
           outgoing.first?.localFiles == nil && outgoing.first?.after.stars == 3 &&
           sync.db.identities.cached[remotePhoto.id]?.digest == digest,
           "手动同步仅将授权来源中重新核验的本人评分加入队列")
    _ = try sync.db.undo(changed, expecting: changed.id)
    expect(sync.db.value(localPhoto) == 4 && sync.db.value(remotePhoto) == 4,
           "主动同步重新核验后仍能撤销新版打星")
    print("PASS · 核对已编辑版本，NAS 历史回放前不发布旧星级")

    let mixed = Browser(try Ratings(area.appendingPathComponent("Luma2/跨副本评分.sqlite")))
    mixed.startLibrary()
    waitForPhotos(mixed)
    let scored = try mixed.db.set(localPhoto, 5)
    let verifiedRemote = try remotePhoto.identifiedForAction()
    try mixed.db.index([verifiedRemote], receipts: [:])
    let cleared = try mixed.db.set(verifiedRemote, 0)
    let revisions = try mixed.db.history(verifiedRemote)
    expect(mixed.db.value(verifiedRemote) == 0 && mixed.db.value(localPhoto) == 0 &&
           revisions.map(\.id) == [scored.id, cleared.id],
           "旧本机副本打星后核验来源并清零，两端沿用同一评分历史")
    try mixed.db.identities.prepareSharing([digest], legacy: [:])
    try mixed.prepareSharedEdits([digest], flag: StopFlag())
    expect(try mixed.db.identities.pendingRatings([digest]).isEmpty,
           "核验另一端不能替代最初打星的本机原片，也不能单独发布清零")
    let restored = try mixed.db.undo(cleared, expecting: cleared.id)
    expect(mixed.db.value(localPhoto) == 5 && mixed.db.value(verifiedRemote) == 5,
           "跨副本清零可撤销")
    try mixed.db.index([localPhoto.identifiedForAction()], receipts: [:])
    let published = try mixed.db.identities.pendingRatings([digest]).map(\.0)
    expect(published.map(\.id) == [scored.id, cleared.id, restored.id] &&
           published.allSatisfy { $0.photo == digest && $0.localFiles == nil },
           "核验原片后只发布本版修改一次，旧评分不另行发布")
    print("PASS · 跨副本核验、清零和撤销使用同一条评分历史，原片核验前不发布")

    let annotated = Browser(try Ratings(area.appendingPathComponent("Luma2/跨副本标注.sqlite")))
    annotated.startLibrary()
    waitForPhotos(annotated)
    annotated.auto = false
    annotated.setLocationFilter(.onMac)
    expect(annotated.current?.id == original.id, "先在旧本机副本上打星")
    annotated.rate(5)
    annotated.applyExclusions([local.path])
    annotated.setFilter(.rated)
    expect(annotated.current?.id == copy.id, "之后选中来源副本")
    annotated.rate(3)
    annotated.togglePeople()
    let deadline = Date().addingTimeInterval(3)
    while annotated.current?.evidence == nil && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(annotated.current?.evidence != nil, "打开标注核验来源原片")
    annotated.rate(0)
    annotated.undo()
    expect(annotated.db.value(localPhoto) == 3, "核验后撤销清零恢复上一次来源选择")
    annotated.undo()
    expect(annotated.db.value(localPhoto) == 5, "核验来源副本不会断开此前的本机评分撤销链")
    annotated.applyExclusions([])

    let catalogView = Browser(try Ratings(area.appendingPathComponent("Luma2/目录隔离.sqlite")))
    catalogView.startLibrary()
    waitForPhotos(catalogView)
    let checked = try localPhoto.identifiedForAction()
    try catalogView.db.index([checked], receipts: [:])
    let master = CatalogPhoto(id: 1, name: "A.ARW", rating: 0, date: "2026-01-01")
    let catalog = area.appendingPathComponent("临时目录.lrcat")
    catalogView.mac = LocalIndex(photos: [checked])
    catalogView.mac.catalogIndex = CatalogIndex(url: catalog, data: [checked.id: CatalogGroup(originals: [master])])
    catalogView.mac.catalogIndex.include(checked.id, master)
    let reviewRows = try catalogView.catalogReview().rows
    expect(reviewRows.count == 1 && reviewRows[0].status == .equal && catalogView.db.value(checked) == 4,
           "目录核对仅看本版评分，不能将选片时显示的旧星级标记为待写入")
    print("PASS · 即使同一照片也在本版指定目录里，也不自动将旧星级写入 Lightroom")

    let inherited = LibrarySettings()
    let alternative = area.appendingPathComponent("新来源", isDirectory: true)
    try fm.createDirectory(at: alternative, withIntermediateDirectories: true)
    try jpeg.write(to: alternative.appendingPathComponent("B.JPG"))
    early.loadMac()
    try early.openSource(alternative)
    waitForPhotos(early)
    expect(early.mac.photos.isEmpty && early.db.present.isEmpty && early.db.identity(remotePhoto) == remotePhoto.browseID &&
           early.list.map(\.main) == ["B.JPG"], "手动切换来源时撤销旧副本并丢弃晚到的加载结果")
    try early.openSource(remote.appendingPathComponent("A.ARW"))
    waitForPhotos(early)
    expect(early.current?.files == ["A.ARW"] && early.current.map(early.db.value) == 0 &&
           early.mac.photos.isEmpty, "打开单张不沿用旧回执、本机目录或星级")
    print("PASS · 单张和切换来源立即撤销旧副本访问")
    inherited.save()

    func inventory() -> LocalIndex {
        var result = LocalIndex()
        _ = result.includePreviousCopies(directory: db.directory, root: source.path, target: target.path)
        return result
    }
    var other = job
    other.id = UUID()
    let alternate = target.appendingPathComponent("260103", isDirectory: true)
    try fm.createDirectory(at: alternate, withIntermediateDirectories: true)
    let priorPhoto = assemble([[""] + names], root: alternate.path)[0]
    other.items = [BatchInput(photo: priorPhoto, rating: 2)]
    let proofs = try job.proofs[original.id]!.map { proof in
        let url = alternate.appendingPathComponent(proof.source.lastPathComponent)
        try Data("更早的同名照片".utf8).write(to: url)
        return try Proof(source: url, destination: proof.destination, original: FileStamp.read(url),
                         copy: proof.copy, digest: streamHash(url))
    }
    other.proofs = [priorPhoto.id: proofs]
    other.finished = false
    try other.save(in: records)
    expect(inventory().photos.count == 1, "失败或中断任务不提供凭据")
    other.finished = true
    try other.save(in: records)
    expect(inventory().photos.isEmpty, "同一来源路径对应多个不同摘要时，位置链接不能替代唯一回执")
    other.finished = false
    try other.save(in: records)
    try (jpeg + Data([1])).write(to: local.appendingPathComponent("A.JPG"), options: .atomic)
    expect(inventory().photos.isEmpty && db.value(original.browsed(nil)) == 0,
           "本机配对 JPG 换图时不能沿用旧回执")
    let missing = Browser(try Ratings(area.appendingPathComponent("Luma2/缺少本机副本.sqlite")))
    missing.startLibrary()
    waitForPhotos(missing)
    expect(missing.current?.id == copy.id && missing.mac.photos.isEmpty, "旧副本无法核验仍可在来源选片")
    missing.deleteCurrent()
    expect(missing.notice.contains("无法确认所有副本") && missing.transfers.jobs.isEmpty,
           "旧 Mac 副本无法核验时不能单独回收来源原片")
    var explicit = LibrarySettings()
    explicit.destination = target.path
    explicit.save()
    let localOnly = Browser(try Ratings(area.appendingPathComponent("Luma2/未加载来源.sqlite")))
    localOnly.loadMac()
    waitForPhotos(localOnly)
    localOnly.showUnifiedLibrary()
    waitForPhotos(localOnly)
    guard let row = localOnly.list.firstIndex(where: { BrowseDirectory.pinnedPath($0.id) == BrowseDirectory.pinnedPath(original.id) })
    else { throw TestError("显式接收目录缺少旧照片组") }
    localOnly.select(row)
    localOnly.deleteCurrent()
    expect(localOnly.notice.contains("无法确认所有副本") && localOnly.transfers.jobs.isEmpty,
           "显式选择旧接收目录也不能在未加载来源副本时单独回收本机原片")
    print("PASS · 已知旧副本缺少当前核验时双向阻止整组回收，仍可正常选片")
    try Data("新主片".utf8).write(to: remote.appendingPathComponent("A.ARW"), options: .atomic)
    let replaced = copy.browsed(nil)
    expect(db.identity(replaced) == replaced.browseID && db.value(replaced) == 0 &&
           RatingSnapshot(db).previousProgress(for: replaced) == nil, "同名新主片不误继承历史或新版星级")
    print("PASS · 中断、歧义任务与同名换图均不能建立错误关联")
}
