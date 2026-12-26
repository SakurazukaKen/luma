import AppKit

func testAutomaticReception(_ base: URL) throws {
    LibrarySettings.reset()
    let root = base.resolvingSymlinksInPath().appendingPathComponent("两台 Mac")
    let source = root.appendingPathComponent("NAS")
    let peer = StarPeer()
    func seed(_ name: String) throws -> String {
        let folder = source.appendingPathComponent(name)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var files = [[String: Any]]()
        for ext in ["ARW", "JPG", "xmp"] {
            let path = name + "/" + name + "." + ext
            let url = source.appendingPathComponent(path)
            try Data(path.utf8).write(to: url)
            files.append(["path": path, "sha256": try streamHash(url).base64EncodedString()])
        }
        peer.groups.append(["location": name + "/" + name.lowercased(), "revision": 1,
                            "capture": ["day": "2025-05-01"], "files": files])
        let digest = files[0]["sha256"] as! String
        peer.known.insert(digest)
        return digest
    }
    let id = try seed("A")
    let skip = try seed("Skip")
    let cleared = try seed("Clear")
    let conflict = try seed("Conflict")
    let local = root.appendingPathComponent("Mac A")
    var settings = LibrarySettings()
    settings.source = source.path
    settings.destination = local.path
    settings.aiExclusions = [source.appendingPathComponent("A").path]
    settings.exclusions = [source.appendingPathComponent("Skip").path]
    expect(settings.receiveRated && settings.minimumFreeGB == 20, "默认接收，保留 20 GB")
    settings.minimumFreeGB = 100_000
    settings.save()
    defer { LibrarySettings.reset() }
    var time = Date()
    var client = try Browser(Ratings(root.appendingPathComponent("A.sqlite")))
    client.ratingPeer = { peer }
    client.transfers.clock = { time }
    client.configureMacRatings(.automatic, pairing: peer.pairingID)
    client.startLibrary()
    waitForPhotos(client)
    func sync() {
        // A busy poll coalesces requests. Finish the previous poll before
        // requesting the refresh that sees this test's rating change.
        func drain() {
            let end = Date().addingTimeInterval(5)
            while (client.checkingProtection || client.scanning != nil || client.macLoading ||
                   client.copying != nil || client.copyCheck != nil) && Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        drain()
        client.resumePairedLibrary()
        drain()
        expect(client.sharedCheckpoint?.ratingsReconciled == true, "评分未合并 " + client.sharedRatingStatus)
    }
    sync()
    peer.put(skip, stars: 4)
    peer.put(conflict, stars: 1)
    peer.put(conflict, stars: 2)
    peer.put(cleared, stars: 3)
    peer.put(id, stars: 1)
    let year = local.appendingPathComponent("2025").path
    client.excluded.insert(year)
    sync()
    expect(client.transfers.rated.requests.isEmpty && !fm.fileExists(atPath: year),
           "本机目标的上级目录已排除时不得排队或创建目录")
    guard let download = client.library.first(where: { $0.evidence?.digest == id }) else { throw TestError("缺少下载测试照片") }
    var queued = TransferJob(route: .download, source: source.path, destination: local.path,
                             items: [BatchInput(photo: download, rating: 1)], automatic: true)
    expect(!client.canStart(queued), "自动下载已排队也必须复核本机日期排除")
    queued.automatic = nil
    expect(client.canStart(queued), "保留按文件夹手动传输的能力")
    client.excluded.remove(year)
    sync()
    let raw = local.appendingPathComponent("2025/2025-05-01/A.ARW")
    expect(client.library.contains { client.db.value($0) == 1 } && !fm.fileExists(atPath: raw.path),
           "打星立即可见，稳定前不应落盘")
    func change(_ id: String, _ stars: Int) {
        let last = peer.history.last(where: { $0["photo"] as? String == id })!
        peer.put(id, stars: stars)
        let index = peer.history.count - 1
        peer.history[index]["base"] = [last["id"]!]
        peer.history[index]["before"] = last["after"]
    }
    time.addTimeInterval(8)
    change(id, 5)
    change(cleared, 0)
    sync()
    time.addTimeInterval(9)
    sync()
    expect(!client.transfers.status.contains("空间"), "改星应重置 10 秒等待")
    time.addTimeInterval(1)
    sync()
    expect(!fm.fileExists(atPath: raw.path) && client.transfers.status.contains("空间"), "空间不足应暂停")
    client.toggleTasks()
    let status = (client.workspace?.tool as? TaskWorkspace)?.overview
    expect(status?.queues[.download]?.contains(where: { $0.photo == id && $0.state == .held }) == true,
           "任务总览保留因空间不足而暂停的接收请求")
    let tasks = client.workspace!.tool as! TaskWorkspace
    tasks.perform(.pause, queue: .download)
    tasks.perform(.pause)
    client.toggleTasks()
    settings.minimumFreeGB = 1
    settings.save()
    client.applySettings()
    waitForPhotos(client)
    sync()
    expect(!fm.fileExists(atPath: raw.path), "全局暂停仍须允许接收请求排队")
    client.toggleTasks()
    (client.workspace!.tool as! TaskWorkspace).perform(.resume)
    client.toggleTasks()
    client = try Browser(Ratings(root.appendingPathComponent("A.sqlite")))
    client.ratingPeer = { peer }
    client.transfers.clock = { time }
    client.startLibrary()
    waitForPhotos(client)
    sync()
    time.addTimeInterval(11)
    sync()
    client.toggleTasks()
    let reopened = client.workspace!.tool as! TaskWorkspace
    expect(reopened.overview.queues[.download]?.contains(where: { $0.photo == id && $0.state == .held }) == true &&
           !fm.fileExists(atPath: raw.path), "单独暂停接收应在全局恢复和重启后保留")
    // The first paired poll may finish after the simulated clock advances.
    // Resume after the actual request's stability deadline.
    if let ready = client.transfers.rated.requests[id]?.ready { time = max(time, ready) }
    reopened.perform(.resume, queue: .download)
    client.toggleTasks()
    sync()
    let end = Date().addingTimeInterval(4)
    while !client.transfers.jobs.contains(where: { $0.complete }) && Date() < end {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    guard let job = client.transfers.jobs.first(where: { $0.complete }), job.proofs.values.first?.count == 3,
          try Data(contentsOf: raw) == Data("A/A.ARW".utf8),
          try Data(contentsOf: raw.deletingPathExtension().appendingPathExtension("xmp")) == Data("A/A.xmp".utf8),
          fm.fileExists(atPath: source.appendingPathComponent("A/A.ARW").path), peer.sent.isEmpty
    else { throw TestError("评分稳定后须原样自动接收整组 · \(client.transfers.jobs.filter { $0.complete }.map { $0.destination }) · \(client.transfers.status) · \(peer.sent.count) · " + client.transfers.details + client.sharedRatingStatus) }
    waitForPhotos(client)
    sync()
    expect(client.transfers.jobs.filter { $0.destination == local.path }.count == 1 &&
           job.items.first?.rating == 5 && client.mac.photos.count == 1 &&
           !AnalysisAccess(folders: []).allows(client.mac.photos[0]), "改星只接收一次，普通排除、清分和冲突不接收，继承 AI 排除")
    print("PASS · Web 连续打星、清分、冲突、排除与空间恢复，原样接收整组")
    let choices = client.transferReview().ratedReleases
    expect(choices.count == 1, "已评分的整组副本可主动归档")
    let first = client
    peer.archiveRoot = source
    var archived: Result<Int, Error>?
    DispatchQueue.global().async {
        let result = Result { try first.release(choices, device: peer, catalog: nil,
                                              in: root.appendingPathComponent("Recycle")) }
        DispatchQueue.main.async { archived = result }
    }
    let timeout = Date().addingTimeInterval(5)
    while archived == nil && Date() < timeout { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    peer.archiveRoot = nil
    expect(try archived?.get() == 1 && !fm.fileExists(atPath: raw.path), "主动归档仅回收本机副本")
    client = try Browser(Ratings(root.appendingPathComponent("A.sqlite")))
    client.ratingPeer = { peer }
    client.transfers.clock = { time }
    client.startLibrary()
    waitForPhotos(client)
    sync()
    time.addTimeInterval(11)
    sync()
    expect(!fm.fileExists(atPath: raw.path) && client.library.contains { client.db.value($0) == 5 },
           "归档后重启保留评分，原星级不回拉")
    change(id, 4)
    sync()
    time.addTimeInterval(11)
    var capacity: Int64 = 1_000_000_001
    var checks = 0
    client.transfers.volumes.available = { _ in capacity }
    peer.onRatingCheck = {
        checks += 1
        capacity = 999_999_999
    }
    sync()
    expect(checks == 0 && !fm.fileExists(atPath: raw.path) && client.localTasks().contains {
        $0.photo == id && $0.state == .held
    }, "应在写入前为缺件预留空间")
    capacity = 1_000_001_000
    sync()
    expect(checks == 1 && !fm.fileExists(atPath: raw.path) && client.transfers.jobs.contains {
        !$0.complete && $0.resumePending == true && ($0.retryCount ?? 0) == 0
    }, "写入后空间不足应等待，不能计入故障重试")
    peer.onRatingCheck = nil
    client.transfers.volumes.available = RatedDownloads.available
    sync()
    let changed = Date().addingTimeInterval(3)
    while !fm.fileExists(atPath: raw.path) && Date() < changed { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    expect(try Data(contentsOf: raw) == Data("A/A.ARW".utf8), "改星后重新接收")
    waitForPhotos(client)
    sync()
    expect(client.mac.photos.count == 1 &&
           client.transfers.jobs.filter { $0.destination == local.path && $0.complete }.count == 2,
           "重新接收后新副本可见且不重复下载")
    print("PASS · 主动归档后重连保留评分，改星重新下载")
    change(cleared, 3)
    sync()
    peer.onRatingCheck = {
        peer.onRatingCheck = nil
        change(cleared, 0)
    }
    time.addTimeInterval(11)
    sync()
    sync()
    let cancelled = raw.deletingLastPathComponent().appendingPathComponent("Clear.ARW")
    guard let photo = client.library.first(where: { $0.stem == "Clear" }),
          client.db.knownStars(photo) == 0, !fm.fileExists(atPath: cancelled.path),
          fm.fileExists(atPath: raw.path) else { throw TestError("传输中 Web 清分应安全停止，保留已接收副本") }
    expect(client.transfers.jobs.contains { $0.items.first?.photo.stem == "Clear" &&
           $0.ratingWithdrawn == true && $0.resumePending != true }, "撤销的自动下载不能继续显示为待重试")
    try client.db.set(photo, 2)
    sync()
    time.addTimeInterval(11)
    sync()
    let resumed = client.transfers.jobs.filter { $0.items.first?.photo.stem == "Clear" }
    expect(resumed.count == 1 && resumed[0].complete && fm.fileExists(atPath: cancelled.path),
           "Mac 重新打星复用中断任务并核验全组")
    print("PASS · 传输时 Web 清分，Mac 重新打星复用中断任务")
    let extra = source.appendingPathComponent("Clear/Clear.acr")
    try Data("edit".utf8).write(to: extra)
    let index = peer.groups.firstIndex { $0["location"] as? String == "Clear/clear" }!
    var files = peer.groups[index]["files"] as! [[String: Any]]
    files.append(["path": "Clear/Clear.acr", "sha256": try streamHash(extra).base64EncodedString()])
    peer.groups[index]["files"] = files
    peer.groups[index]["revision"] = 2
    change(cleared, 5)
    sync()
    time.addTimeInterval(11)
    sync()
    let sidecar = cancelled.deletingPathExtension().appendingPathExtension("acr")
    expect(fm.fileExists(atPath: sidecar.path) &&
           client.transfers.jobs.contains { $0.complete && $0.proofs[photo.id]?.count == 4 },
           "NAS 补入附属文件后改星应重新核验整组")
    change(cleared, 0)
    sync()
    expect(try Data(contentsOf: sidecar) == Data("edit".utf8), "清分保留已接收副本")
    print("PASS · 后增附属文件重新核验，清分保留完整副本")
    let second = root.appendingPathComponent("Mac B")
    settings.destination = second.path
    settings.receiveRated = false
    settings.save()
    client = try Browser(Ratings(root.appendingPathComponent("B/B.sqlite")))
    client.ratingPeer = { peer }
    client.transfers.clock = { time }
    client.configureMacRatings(.automatic, pairing: peer.pairingID)
    client.startLibrary()
    waitForPhotos(client)
    sync()
    time.addTimeInterval(12)
    sync()
    guard let image = client.library.first(where: { $0.stem == "A" && client.db.value($0) == 4 }), client.mac.photos.isEmpty,
          !fm.fileExists(atPath: second.appendingPathComponent("2025/2025-05-01/A.ARW").path)
    else { throw TestError("关闭的 Mac 只同步评分") }
    client.toggleTasks()
    let controls = client.workspace!.tool as! TaskWorkspace
    controls.perform(.pause, queue: .ratings)
    controls.perform(.pause)
    change(id, 2)
    client.resumePairedLibrary()
    let deadline = Date().addingTimeInterval(5)
    while client.checkingProtection && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    expect(!client.checkingProtection && client.db.value(image) == 4, "已单独暂停评分，Web 新评分不应进入图库")
    controls.perform(.resume, queue: .ratings)
    sync()
    expect(client.db.value(image) == 2, "全局暂停期间独立恢复评分应补回 Web 修改")
    controls.perform(.resume)
    client.toggleTasks()
    sync()
    var manual = TransferJob(route: .download, source: source.path, destination: second.path,
                             items: [BatchInput(photo: image, rating: 0)])
    try manual.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1024,
                       validate: { _ in }, accepted: { _,_ in })
    expect(manual.complete && manual.proofs[image.id]?.count == 3, "关闭后可手动下载")
    print("PASS · 第二台 Mac 关闭自动接收，评分和手动下载可用")

    settings.receiveRated = true
    settings.save()
    client = try Browser(Ratings(root.appendingPathComponent("B/B.sqlite")))
    client.ratingPeer = { peer }
    client.transfers.clock = { time }
    client.startLibrary()
    waitForPhotos(client)
    sync()
    time.addTimeInterval(11)
    sync()
    let received = client.transfers.jobs.filter { $0.destination == second.path }
    expect(received.count == 1 && received.first?.id == manual.id && client.mac.photos.count == 1,
           "重新启用接收后已有手动整组回执不得重复入队")
    print("PASS · 启用接收跳过已有手动整组回执")

    // Simulate a local import that predates the transfer journal.
    let priorJobs = client.transfers.jobs
    client.transfers.jobs = []
    let existingShot = client.mac.photos[0].identified(nil, checkGroup: true)
    try client.db.index([existingShot], receipts: [:])
    client.mac.photos = [existingShot]
    client.combine()
    client.db.locations[image.id] = nil
    _ = client.readyDownload()
    expect(client.transfers.rated.requests[id] == nil && client.db.locations[image.id] == existingShot.id &&
           client.transfers.jobs.isEmpty, "已确认的本地整组直接关联，无需传输回执")
    var incomplete = existingShot
    incomplete.evidence?.companions?["A.xmp"] = nil
    client.mac.photos = [incomplete]
    _ = client.readyDownload()
    expect(client.transfers.rated.requests[id] != nil, "缺件不能仅按主文件或旧路径关联")
    var changedSidecar = image
    changedSidecar.sharedDigests?["A.xmp"] = cleared
    expect(!RatedDownloads.covers(changedSidecar, with: existingShot),
           "同名配套文件内容不同不能认作已接收")
    client.mac.photos = [existingShot]
    client.transfers.jobs = priorJobs
    print("PASS · 排除目录入队前跳过，已有整组直接关联，缺件仍可接收")

    let third = root.appendingPathComponent("Mac C")
    let fresh = try seed("ZNew")
    let promote = try seed("Old1")
    let partial = try seed("Old2")
    let live = try seed("Current")
    peer.history = []
    peer.put(id, stars: 4)
    peer.history[0]["initial"] = true
    peer.put(cleared, stars: 1)
    peer.history[1]["at"] = RatingChange.now - 86_400_000
    peer.put(fresh, stars: 2)
    settings.receiveRated = true
    settings.destination = third.path
    settings.save()
    client = try Browser(Ratings(root.appendingPathComponent("C/C.sqlite")))
    client.ratingPeer = { peer }
    client.transfers.clock = { time }
    client.configureMacRatings(.automatic, pairing: peer.pairingID)
    client.startLibrary()
    waitForPhotos(client)
    sync()
    time.addTimeInterval(11)
    sync()
    func awaitCompleted(_ count: Int) {
        let deadline = Date().addingTimeInterval(4)
        while client.transfers.jobs.filter({ $0.complete && $0.destination == third.path }).count < count && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }
    awaitCompleted(3)
    let completed = client.transfers.jobs.filter { $0.complete && $0.destination == third.path }
    expect(Set(completed.filter { $0.historical == true }.compactMap { $0.items.first?.photo.stem }) == ["A", "Clear"],
           "首次接入前 Web 已评分的照片与旧评分都应进入历史补齐")

    expect(completed.min(by: { $0.date < $1.date })?.items.first?.photo.stem == "ZNew",
           "可用传输槽应先接收新评分，历史原片排在后面")
    print("PASS · 新评分和历史评分同时可接收时优先新照片")

    let day = third.appendingPathComponent("2025/2025-05-01")
    let existing = day.appendingPathComponent("Old2.ARW")
    try Data("Old2/Old2.ARW".utf8).write(to: existing)
    let original = try FileStamp.read(existing)
    let legacy = third.appendingPathComponent("250501/Other.JPG")
    try fm.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("older".utf8).write(to: legacy)
    for photo in [promote, partial] {
        peer.put(photo, stars: 3)
        peer.history[peer.history.count - 1]["initial"] = true
    }
    sync()
    // Hold the device's final rating response while the user keeps browsing.
    let gate = DispatchSemaphore(value: 0)
    var checking = false
    peer.onRatingCheck = {
        peer.onRatingCheck = nil
        DispatchQueue.main.async { checking = true }
        _ = gate.wait(timeout: .now() + 10)
    }
    time.addTimeInterval(11)
    client.resumePairedLibrary()
    let limit = Date().addingTimeInterval(5)
    while !checking && Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    expect(checking, "历史补齐应进入发布前核对")
    for text in ["Old", "Current"] {
        client.search()
        client.searchField.stringValue = text
        client.searchSession?.parse(applyNow: true)
        waitForPhotos(client)
        expect(client.list.map(\.stem).sorted() == (text == "Old" ? ["Old1", "Old2"] : ["Current"]),
               "历史接收不能阻塞检索 · " + client.searchSummary)
        for index in client.list.indices {
            client.select(index)
            expect(client.current?.id == client.list[index].id, "补齐期间连续切换照片")
        }
    }
    client.rate(5)
    peer.put(skip, stars: 4)
    let publishDeadline = Date().addingTimeInterval(5)
    while Date() < publishDeadline && (!peer.sent.contains { $0["photo"] as? String == live } ||
           !client.library.contains { $0.evidence?.digest == skip && client.db.value($0) == 4 }) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    expect(client.copying != nil && peer.sent.contains { $0["photo"] as? String == live } &&
           client.library.contains { $0.evidence?.digest == skip && client.db.value($0) == 4 },
           "大组回读结束前 Mac 和 Web 的改星都要送达")
    client.toggleTasks()
    let history = client.workspace!.tool as! TaskWorkspace
    let active = history.overview.queues[.historical]?.first { $0.photo == promote && $0.state == .active }
    expect(active?.transferID != nil, "任务页显示正在接收的历史照片")
    history.perform(.pause, queue: .historical)
    client.toggleTasks()
    // The local rating becomes stable while history still owns the writer.
    time.addTimeInterval(11)
    gate.signal()
    sync()
    sync()
    let current = day.appendingPathComponent("Current.ARW")
    let promoted = day.appendingPathComponent("Old1.ARW")
    let missing = day.appendingPathComponent("Old2.xmp")
    awaitCompleted(4)
    expect((try? Data(contentsOf: current)) == Data("Current/Current.ARW".utf8) &&
           !fm.fileExists(atPath: promoted.path) && !fm.fileExists(atPath: missing.path) &&
           peer.sent.contains { $0["photo"] as? String == live },
           "单独暂停历史补齐后，新评分仍可送达并完成原片接收 · \(client.sharedRatingStatus) · \(client.transfers.status)")
    change(promote, 5)
    sync()
    client.toggleTasks()
    let pending = (client.workspace!.tool as! TaskWorkspace).overview
    expect(pending.queues[.download]?.contains { $0.photo == promote && $0.state == .waiting } == true &&
           pending.queues[.historical]?.contains { $0.photo == promote } != true,
           "新评分应提升已有工作并离开暂停的历史队列")
    client.toggleTasks()
    print("PASS · 历史补齐期间检索与打星，独立暂停后新任务继续，改星提升原任务")

    time.addTimeInterval(11)
    sync()
    awaitCompleted(5)
    let reused = client.transfers.jobs.filter { $0.items.first?.photo.stem == "Old1" }
    expect(reused.count == 1 && reused.first?.id == active?.transferID && reused.first?.complete == true &&
           reused.first?.historical == false, "暂停的历史传输被改星后应复用回执并核验全组")
    change(promote, 0)
    sync()
    settings.minimumFreeGB = 100_000
    settings.save()
    client = try Browser(Ratings(root.appendingPathComponent("C/C.sqlite")))
    client.ratingPeer = { peer }
    client.transfers.clock = { time }
    client.startLibrary()
    waitForPhotos(client)
    sync()
    time.addTimeInterval(11)
    sync()
    client.toggleTasks()
    let resumedPage = client.workspace!.tool as! TaskWorkspace
    expect(resumedPage.paused(.historical) &&
           resumedPage.overview.queues[.historical]?.contains { $0.photo == partial && $0.state == .held } == true &&
           !fm.fileExists(atPath: missing.path), "重启保留历史队列的显式暂停")
    let downloads = client.transfers.rated
    let cursor = downloads.cursor
    resumedPage.showPhotos(.historical)
    let previousRows = resumedPage.matrix?.rows.map(\.id)
    let previousCount = resumedPage.overview.queues[.historical]?.count
    downloads.cursor = nil
    resumedPage.update(force: true)
    expect(previousRows?.contains(partial) == true && resumedPage.matrix?.rows.map(\.id) == previousRows &&
           resumedPage.overview.queues[.historical]?.count == previousCount && client.readyDownload() == nil,
           "刷新期间保留待接收行和总数，但不可用旧计划启动传输")
    var revoked = client.sharedCheckpoint
    revoked?.revoked = true
    expect(!downloads.showsPlan(revoked, settings: settings, root: client.root, target: client.target.path) &&
           !downloads.showsPlan(client.sharedCheckpoint, settings: settings, root: client.root, target: second.path),
           "撤权和切换目录不可沿用待接收清单")
    downloads.cursor = cursor
    resumedPage.showOverview()
    print("PASS · 历史补齐的队列和照片明细在轮询期间保持一致")
    resumedPage.perform(.resume, queue: .historical)
    client.toggleTasks()
    sync()
    expect(client.transfers.status.contains("空间") && !fm.fileExists(atPath: missing.path),
           "恢复历史补齐仍需遵守自动接收的剩余空间要求")
    settings.minimumFreeGB = 1
    settings.save()
    client.applySettings()
    waitForPhotos(client)
    sync()
    awaitCompleted(6)
    let receipts = client.transfers.jobs.filter { $0.destination == third.path }
    expect(try receipts.count == 6 && receipts.allSatisfy { $0.complete } &&
           receipts.contains { $0.historical == true && $0.proofs.values.first?.count == 3 && $0.items.first?.photo.stem == "Old2" } &&
           FileStamp.read(existing) == original && Data(contentsOf: missing) == Data("Old2/Old2.xmp".utf8) &&
           Data(contentsOf: promoted) == Data("Old1/Old1.ARW".utf8) && Data(contentsOf: legacy) == Data("older".utf8),
           "恢复只补剩余缺件，保留清分后的副本、已存在原片与旧目录")
    print("PASS · 历史补齐跨重启保留暂停，空间恢复后只补缺件并保留旧目录")
}

func testUnverifiedNAS(_ base: URL) throws {
    let mount = "/Volumes/media"
    let report = """
    {"/Volumes/media":{"multi_channel_status":{
      "1":{"flags":["main"],"state":"session active","port":"445","server_inet":"192.0.2.4"},
      "2":{"flags":[],"state":"session active","port":"445","server_inet":"192.0.2.5"}}}}
    """
    let endpoint = OriginalMount.primaryAddress(Data(report.utf8), mount: mount)
    let server = OriginalMount.smb(host: "192.0.2.4", root: "media/photos")
    let alias = OriginalMount.smb(host: "nas._smb._tcp.local", root: "media/photos", endpoint: endpoint)
    expect(alias.matchesPin(server.identifier) && alias.matchesPin(alias.identifier),
           "Finder 的 Bonjour 挂载通过活动主连接匹配相同 IP 和共享根")
    expect(!alias.matchesPin(OriginalMount.smb(host: "192.0.2.5", root: "media/photos").identifier) &&
           !alias.matchesPin(OriginalMount.smb(host: "192.0.2.4", root: "media/other").identifier) &&
           !OriginalMount.smb(host: "nas._smb._tcp.local", root: "media/photos").matchesPin(server.identifier),
           "其他服务器、不同共享目录或缺失的会话不能替代配对地址")
    expect(OriginalMount.primaryAddress(Data(report.utf8), mount: mount + "-1") == nil, "重名挂载不能借用会话")
    for (before, after) in [("active", "closed"), ("445", "1445"), ("192.0.2.4", "nas.local"), ("[]", "[\"main\"]")] {
        let invalid = report.replacingOccurrences(of: before, with: after)
        expect(OriginalMount.primaryAddress(Data(invalid.utf8), mount: mount) == nil,
               "无法确认唯一活动 SMB 主连接时保留离线")
    }
    LibrarySettings.reset()
    defer { LibrarySettings.reset() }
    let root = base.appendingPathComponent("UnrelatedSMB")
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    var settings = LibrarySettings()
    settings.source = root.path
    settings.address = "smb://studio.invalid/library"
    settings.save()
    let peer = StarPeer()
    let client = try Browser(Ratings(base.appendingPathComponent("unrelated.sqlite")))
    client.ratingPeer = { peer }
    client.networkFolder = true
    peer.smbHost = "studio.invalid"
    for (host, relative) in [("studio.invalid", "library/photos/2026"), ("other.invalid", "library/photos"),
                             ("studio.invalid", "archive/photos"), ("studio.invalid", "library/photos")] {
        client.transfers.volumes.mount = { _ in .smb(host: host, root: relative) }
        client.resumePairedLibrary()
        let deadline = Date().addingTimeInterval(5)
        while client.checkingProtection && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        let matched = host == "studio.invalid" && relative == "library/photos"
        expect(!client.checkingProtection && peer.requestedInventory == matched && peer.sent.isEmpty,
               "仅配对服务声明的准确 SMB 图库根可自动绑定")
    }
    waitForPhotos(client)
    for declared in ["library/moved", ""] {
        let previous = peer.smbChecks
        peer.smbRoot = declared
        client.online = true
        client.resumePairedLibrary()
        let deadline = Date().addingTimeInterval(5)
        while (client.checkingProtection || client.checkingMount || client.scanning != nil) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        expect(peer.smbChecks > previous && !client.online, "服务声明的 SMB 根已变更或缺失，旧挂载必须暂停原片访问")
    }
    waitForPhotos(client)
}
