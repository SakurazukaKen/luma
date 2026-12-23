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
        client.resumePairedLibrary()
        let end = Date().addingTimeInterval(5)
        while (client.checkingProtection || client.scanning != nil || client.macLoading || client.copying != nil) && Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        expect(client.sharedCheckpoint?.ratingsReconciled == true, "评分未合并 " + client.sharedRatingStatus)
    }
    sync()
    peer.put(skip, stars: 4)
    peer.put(conflict, stars: 1)
    peer.put(conflict, stars: 2)
    peer.put(cleared, stars: 3)
    peer.put(id, stars: 1)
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
    else { throw TestError("评分稳定后须原样自动接收整组 " + client.transfers.details + client.sharedRatingStatus) }
    waitForPhotos(client)
    sync()
    expect(client.transfers.jobs.filter { $0.destination == local.path }.count == 1 &&
           job.items.first?.rating == 5 && client.mac.photos.count == 1 &&
           !AnalysisAccess(folders: []).allows(client.mac.photos[0]), "改星只接收一次，普通排除、清分和冲突不接收，继承 AI 排除")
    print("PASS · Web 连续打星、清分、冲突、排除与空间恢复，原样接收整组")
    let choices = client.transferReview().ratedReleases
    expect(choices.count == 1, "已评分的整组副本可主动归档")
    let first = client
    var archived: Result<Int, Error>?
    DispatchQueue.global().async {
        let result = Result { try first.release(choices, device: peer, catalog: nil,
                                              in: root.appendingPathComponent("Recycle")) }
        DispatchQueue.main.async { archived = result }
    }
    let timeout = Date().addingTimeInterval(5)
    while archived == nil && Date() < timeout { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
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

    let third = root.appendingPathComponent("Mac C")
    let fresh = try seed("ZNew")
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
    let completed = client.transfers.jobs.filter { $0.complete && $0.destination == third.path }
    expect(Set(completed.filter { $0.historical == true }.compactMap { $0.items.first?.photo.stem }) == ["A", "Clear"],
           "首次接入前 Web 已评分的照片与旧评分都应进入历史补齐")

    expect(completed.min(by: { $0.date < $1.date })?.items.first?.photo.stem == "ZNew",
           "可用传输槽应先接收新评分，历史原片排在后面")
    print("PASS · 新评分和历史评分同时可接收时优先新照片")
}
