import AppKit

func checkGroupTransfers(in base: URL) throws {
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    let root = base.resolvingSymlinksInPath()
    let source = root.appendingPathComponent("source")
    let day = "2025/2025-12-31"
    let names = ["A.ARW", "A.JPG", "A.xmp", "A.acr"]
    func seed(_ folder: URL, _ names: [String]) throws {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in names { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
    }
    try seed(source, names)
    let shot = assemble([[""] + names], root: source.path)[0]
    func job(_ route: Route, _ target: URL) -> TransferJob {
        TransferJob(route: route, source: source.path, destination: target.path,
                    items: [BatchInput(photo: shot, rating: 0, catalogDate: "2025-12-31")])
    }
    func run(_ task: inout TransferJob, local: [Shot] = []) throws {
        try task.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 4, records: root,
                         volumes: TransferVolumes(writableNAS: { dir($0) }), localPhotos: local,
                         validate: { _ in }, accepted: { _,_ in })
    }

    try checkBackupPerformance(root: root, photo: shot)
    try checkIndexedArchive(root: root, local: shot.identified(nil, checkGroup: true))
    try checkArchiveRecovery(in: root.appendingPathComponent("archive-recovery"))
    try checkTaskRecovery(root.appendingPathComponent("task-recovery"))
    try testBinCatalog(root.appendingPathComponent("bin-catalog"), jpeg: Data("fixture".utf8))
    for route in [Route.download, .backup] {
        let target = root.appendingPathComponent(route.rawValue)
        let folder = target.appendingPathComponent(day)
        try seed(folder, ["A.ARW"])
        let original = folder.appendingPathComponent("A.ARW")
        try Data("other".utf8).write(to: original)
        var task = job(route, target)
        try run(&task)
        guard task.complete, let group = task.proofs[shot.id], group.count == names.count,
              let stem = group.first?.destination.deletingPathExtension().lastPathComponent, stem != "A",
              group.allSatisfy({ $0.destination.deletingPathExtension().lastPathComponent == stem }),
              try Data(contentsOf: original) == Data("other".utf8),
              !fm.fileExists(atPath: folder.appendingPathComponent("A.JPG").path)
        else { throw fault(route.rawValue + " 同名异片须保留原文件，并为整组使用同一后缀") }
        for proof in group {
            guard try Data(contentsOf: proof.destination) == Data(proof.source.lastPathComponent.utf8) else {
                throw fault("改名后文件内容错误")
            }
        }
        task = job(route, target)
        try run(&task)
        guard task.complete, task.reused == [shot.id], task.proofs[shot.id] == group,
              photoReceipts([task])[folder.path + "/" + stem.lowercased()] != nil
        else { throw fault("改名后重传未复用原副本和照片身份") }
    }
    print("PASS · 同名异片整组改名，重传复用")

    let compareRoot = root.appendingPathComponent("Compare")
    let compareFolder = compareRoot.appendingPathComponent(day)
    try seed(compareFolder, ["A.ARW"])
    let primary = compareFolder.appendingPathComponent("A.ARW")
    var replaced = false
    let meter = TransferMeter(StopFlag()) { phase, _, _ in
        if phase.contains("比对已有文件") && !replaced {
            replaced = true
            try? Data("another".utf8).write(to: primary, options: .atomic)
        }
    }
    var compared = job(.download, compareRoot)
    try compared.execute(meter, limit: 100, records: root, validate: { _ in }, accepted: { _,_ in })
    guard replaced, compared.complete,
          try Data(contentsOf: primary) == Data("another".utf8),
          compared.proofs[shot.id]?.allSatisfy({ $0.destinationStem != "A" }) == true,
          !fm.fileExists(atPath: compareFolder.appendingPathComponent("A.JPG").path) else {
        throw fault("已有主片须在批次读取时比对，再为异片单独写入并回读整组")
    }

    let other = root.appendingPathComponent("Edited")
    let local = root.appendingPathComponent("Mac")
    try seed(other, names)
    let newer = Date().addingTimeInterval(30)
    for name in ["A.xmp", "A.acr"] {
        let edit = other.appendingPathComponent(name)
        try Data("newer".utf8).write(to: edit)
        try fm.setAttributes([.modificationDate: newer], ofItemAtPath: edit.path)
    }
    func inventory() -> [Shot] { LocalIndex.read(catalog: nil, roots: [other]).managedPhotos }
    var reused = job(.download, local)
    try run(&reused, local: inventory())
    guard reused.complete, reused.reused == [shot.id],
          reused.proofs[shot.id]?.allSatisfy({ $0.destination.deletingLastPathComponent().path == other.path }) == true,
          !fm.fileExists(atPath: local.appendingPathComponent(day + "/A.ARW").path)
    else { throw fault("未复用其他位置的完整组") }

    try fm.removeItem(at: other.appendingPathComponent("A.JPG"))
    var fresh = job(.download, local)
    try run(&fresh, local: inventory())
    guard fresh.complete, fresh.reused.isEmpty, !fm.fileExists(atPath: other.appendingPathComponent("A.JPG").path),
          fresh.proofs[shot.id]?.count == 4 else { throw fault("其他目录的不完整组不应阻止接收完整副本") }

    let folder = local.appendingPathComponent(day)
    try fm.removeItem(at: folder.appendingPathComponent("A.JPG"))
    for name in ["A.xmp", "A.acr"] {
        let edit = folder.appendingPathComponent(name)
        try Data("newer".utf8).write(to: edit)
        try fm.setAttributes([.modificationDate: newer], ofItemAtPath: edit.path)
    }
    try run(&fresh, local: inventory())
    guard fresh.complete, try Data(contentsOf: folder.appendingPathComponent("A.JPG")) == Data("A.JPG".utf8),
          try Data(contentsOf: folder.appendingPathComponent("A.xmp")) == Data("newer".utf8),
          try Data(contentsOf: folder.appendingPathComponent("A.acr")) == Data("newer".utf8)
    else { throw fault("补件须保留本机较新的修图文件") }
    print("PASS · 复用完整副本，补齐标准目录，保留较新修图")

    let uncertain = root.appendingPathComponent("No original")
    try seed(uncertain.appendingPathComponent(day), ["A.xmp"])
    var ambiguous = job(.backup, uncertain)
    try run(&ambiguous)
    guard ambiguous.failures[shot.id]?.contains("待核对") == true, ambiguous.proofs.isEmpty,
          !fm.fileExists(atPath: uncertain.appendingPathComponent(day + "/A.ARW").path)
    else { throw fault("只有孤立附属文件时不能推断原片归属") }
    try fresh.save()
    try ambiguous.save()
    defer {
        try? fm.removeItem(at: fresh.url)
        try? fm.removeItem(at: ambiguous.url)
    }
    let monitor = try Browser(Ratings(root.appendingPathComponent("monitor.sqlite")))
    monitor.transfers.refresh()
    monitor.toggleTasks()
    guard let page = monitor.workspace?.tool as? TaskWorkspace,
          page.overview.queues[.download]?.contains(where: { $0.state == .completed }) == true,
          page.overview.queues[.upload]?.contains(where: { $0.state.issue }) == true,
          page.overview.completed < page.overview.tasks.count else {
        throw fault("任务总览只可将取得整组回执的传输计入完成，需保留其他组的异常")
    }
    let scratch = root.appendingPathComponent("受控传输")
    try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
    try seed(source, ["B.JPG", "C.JPG"])
    let extra = assemble([["", "B.JPG", "C.JPG"]], root: source.path)
    var mixed = job(.backup, scratch)
    mixed.items += extra.map { BatchInput(photo: $0, rating: 0, catalogDate: "2025-12-31") }
    try checkTransferSelection(mixed, browser: monitor, root: root)
    try mixed.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1024, records: root,
                      volumes: TransferVolumes(writableNAS: { dir($0) }), validate: { item in
        if item.photo.id != shot.id { throw ImportConflict(message: "失败样本") }
    }, accepted: { _,_ in })
    try mixed.save()
    defer { try? fm.removeItem(at: mixed.url) }
    monitor.transfers.volumes.writableNAS = { dir($0) }
    monitor.transfers.refresh()
    page.update(force: true)
    guard let failure = page.overview.queues[.upload]?.first(where: { $0.transferID == mixed.id && $0.filename == "B.JPG" }),
          failure.state == .failed else { throw fault("未列出按组失败") }
    page.perform(.pause, queue: .upload)
    page.perform(.retry, queue: .upload, item: failure)
    expect(!fm.fileExists(atPath: scratch.appendingPathComponent(day + "/B.JPG").path), "队列暂停时仍能重试入队")
    page.perform(.resume, queue: .upload)
    let deadline = Date().addingTimeInterval(6)
    while monitor.copying != nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    page.update(force: true)
    guard try Data(contentsOf: scratch.appendingPathComponent(day + "/B.JPG")) == Data("B.JPG".utf8),
          !fm.fileExists(atPath: scratch.appendingPathComponent(day + "/C.JPG").path),
          let journal = monitor.transfers.jobs.first(where: { $0.id == mixed.id }),
          journal.proofs[shot.id] == mixed.proofs[shot.id], journal.failures.count == 1 else {
        throw fault("仅重试 B，须保留 A 的回执和 C 的失败")
    }
    page.perform(.history, queue: .upload)
    guard page.overview.queues[.upload]?.filter({ $0.transferID == mixed.id }).map(\.state) == [.failed],
          TransferJob.history().first(where: { $0.id == mixed.id })?.proofs.count == 2 else {
        throw fault("清历史只隐藏完成项，保留核验回执和失败")
    }
    monitor.toggleTasks()
    print("PASS · 归属不明保留原位，按照片重试并保留已成功的传输回执")

    for route in [Route.backup, .download] {
        let target = root.appendingPathComponent("Private " + route.rawValue)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        var task = job(route, target)
        try task.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1024, records: root,
                         volumes: TransferVolumes(writableNAS: { dir($0) }), access: AnalysisAccess(folders: [source.path]),
                         validate: { _ in }, accepted: { _,_ in })
        let access = AnalysisAccess(folders: [])
        guard task.complete, let copy = LocalIndex.read(catalog: nil, roots: [target]).photos.first,
              !access.allows(copy), (try? access.stamps(copy)) == nil,
              (try? access.reference(file(copy.path(copy.main)))) == nil, access.allows(shot) else {
            throw fault("新副本未单独继承 AI 排除")
        }
    }
    print("PASS · AI 排除随新副本保留，其他同内容副本可用")

    for sleep in [false, true] {
        let target = root.appendingPathComponent(sleep ? "Sleep" : "SMB")
        let offline = root.appendingPathComponent("Offline")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        var task = job(.backup, target)
        var interrupted = false
        let meter = TransferMeter(StopFlag()) { phase,_,_ in
            guard !interrupted, phase.contains("回读校验") else { return }
            interrupted = true
            if sleep { NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil) }
            else { try! fm.moveItem(at: target, to: offline) }
        }
        do {
            try task.execute(meter, limit: 1024, records: root, volumes: TransferVolumes(writableNAS: { dir($0) }),
                             validate: { _ in }, accepted: { _,_ in throw fault("中断时登记了完整组") })
        } catch where interrupted {}
        let record = root.appendingPathComponent(task.id.uuidString + ".json")
        task = try JSONDecoder().decode(TransferJob.self, from: Data(contentsOf: record))
        guard interrupted, task.resumePending == true, task.proofs.isEmpty, !task.complete else {
            throw fault("中断时丢失恢复点或错误登记完成")
        }
        if !sleep { try fm.moveItem(at: offline, to: target) }
        let folder = target.appendingPathComponent(day)
        let jpg = folder.appendingPathComponent("A.JPG")
        guard fm.fileExists(atPath: jpg.path),
              LocalIndex.read(catalog: nil, roots: [target]).photos.isEmpty else { throw fault("待核验组不可发布") }
        try Data("bad!!".utf8).write(to: jpg)
        try run(&task)
        guard !task.complete, task.proofs.isEmpty else { throw fault("重启后没有重新读取旧文件") }
        try Data("A.JPG".utf8).write(to: jpg)
        try run(&task)
        guard task.complete, task.resumePending != true, task.reused == [shot.id],
              task.proofs[shot.id]?.count == 4, try Data(contentsOf: source.appendingPathComponent("A.JPG")) == Data("A.JPG".utf8)
        else { throw fault("重连后整组核验未恢复") }
    }
    print("PASS · 回读断线和休眠后，重启保留待核验组，拒绝损坏副本并复用完整文件")

    let automatic = root.appendingPathComponent("Auto")
    var rated = job(.download, automatic)
    rated.items = [BatchInput(photo: shot, rating: 5, catalogDate: "2025-12-31")]
    rated.automatic = true
    try run(&rated)
    guard rated.complete, try Data(contentsOf: automatic.appendingPathComponent(day + "/A.xmp")) == Data("A.xmp".utf8)
    else { throw fault("自动接收改写了修图文件") }
    print("PASS · 自动接收原样保留修图文件")

    // A local edit may never have existed on the NAS. Relaunch the Mac
    // client with a saved request and the same library scope.
    try fm.removeItem(at: source.appendingPathComponent("A.xmp"))
    let incoming = assemble([[""] + names.filter { $0 != "A.xmp" }], root: source.path)[0]
    let restart = root.appendingPathComponent("Restart")
    let retained = restart.appendingPathComponent(day)
    try seed(retained, ["A.ARW", "A.xmp"])
    var settings = LibrarySettings()
    settings.source = source.path
    settings.destination = restart.path
    settings.save()
    defer { LibrarySettings.reset() }
    var saved = TransferJob(route: .download, source: source.path, destination: restart.path,
                            items: [BatchInput(photo: incoming, rating: 0, catalogDate: "2025-12-31")])
    saved.resumePending = true
    try saved.save()
    defer { try? fm.removeItem(at: saved.url) }
    let client = try Browser(Ratings(root.appendingPathComponent("client.sqlite")))
    client.startLibrary()
    let timeout = Date().addingTimeInterval(5)
    while Date() < timeout && (client.macLoading || client.scanning != nil ||
            !client.transfers.jobs.contains(where: { $0.id == saved.id && $0.complete })) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    guard client.transfers.jobs.contains(where: { $0.id == saved.id && $0.complete }),
          try Data(contentsOf: retained.appendingPathComponent("A.xmp")) == Data("A.xmp".utf8),
          try Data(contentsOf: retained.appendingPathComponent("A.JPG")) == Data("A.JPG".utf8)
    else { throw fault("重启未恢复补件，或未保留仅在本地存在的修图文件") }
    print("PASS · 同一图库重开自动恢复补件，保留独有的修图文件")
}

private func checkIndexedArchive(root: URL, local: Shot) throws {
    let b = try Browser(Ratings(root.appendingPathComponent("archive-index.sqlite")))
    let other = root.appendingPathComponent("existing/other-folder")
    try fm.createDirectory(at: other, withIntermediateDirectories: true)
    for name in local.files {
        try fm.copyItem(at: file(local.path(name)), to: other.appendingPathComponent(name))
    }
    var remote = assemble([[""] + local.files], root: other.path)[0].identified(nil, checkGroup: true)
    remote.sharedDigests = Dictionary(uniqueKeysWithValues: local.files.map { name in
        (name, name == local.photoName ? local.evidence!.digest : local.evidence!.companions![name]!.digest)
    })
    remote.evidence = PhotoEvidence(digest: local.evidence!.digest, stamp: nil, changeSeconds: -1, changeNanos: -1)
    b.root = other.deletingLastPathComponent().path
    b.target = dir(local.folder)
    b.sharedCheckpoint = LibraryCheckpoint(root: b.root, cursor: "checked", total: 1, complete: true,
        lastSync: Date(), excluded: [], aiExcluded: [], ratingsReconciled: true, protected: true,
        ratingService: "test", ratingMode: .automatic)
    b.mac.photos = [local]
    b.library = [remote]
    b.list = [local]
    b.checkedPhotos = [local.cacheID]
    func selected() -> [TransferReview.Release] { b.checkedReleases(b.transferReview().releases) }
    guard selected().map(\.shot.id) == [local.id] else { throw fault("整组双副本未评分，仅因缺上传任务被拒绝") }
    b.list = [remote]
    b.checkedPhotos = [remote.cacheID]
    guard selected().map(\.shot.id) == [local.id] else { throw fault("合并视图应找到唯一 Mac 副本") }
    b.mac.previousOnly = [local.id]
    guard selected().isEmpty else { throw fault("旧目录不得回收") }
    b.mac.previousOnly = []
    b.library[0].sharedDigests?["A.JPG"] = Data(repeating: 0, count: 32).base64EncodedString()
    guard selected().isEmpty else { throw fault("同一 RAW 的不同 JPG 不得回收") }
    b.library = [remote]
    b.sharedExcluded = [other.path]
    guard selected().isEmpty else { throw fault("排除目录不得回收") }
    print("PASS · 双副本无需上传回执，逐成员匹配，保护独立修图和排除目录")
}

private func checkTransferSelection(_ original: TransferJob, browser: Browser, root: URL) throws {
    var running = original, waiting = original, next = original
    running.items = [original.items[0]]
    waiting.requestedGroups = [original.items[1].photo.id]
    guard next.excludeQueued([running, waiting]) == 2, next.items.count == 1,
          next.items.first?.photo.id == original.items.last?.photo.id,
          next.excludeQueued([original]) == 1, next.items.isEmpty,
          waiting.excludeQueued([original]) == 0 else { throw fault("入队去重影响了其他组或重试范围") }
    let target = root.appendingPathComponent("queue-test")
    let day = target.appendingPathComponent("2025/2025-12-31")
    try fm.createDirectory(at: day, withIntermediateDirectories: true)
    var job = TransferJob(route: .backup, source: original.source, destination: target.path, items: original.items)
    var competing: URL?
    let volumes = TransferVolumes(writableNAS: { dir($0) })
    try job.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1024, records: root, volumes: volumes,
                    beforePublish: { item, folder in
        guard competing == nil else { return }
        let marker = folder.appendingPathComponent(TransferReceipt.name(item.photo.stem))
        try Data("other writer".utf8).write(to: marker, options: .atomic)
        competing = marker
    }, validate: { _ in }, accepted: { _,_ in })
    guard let competing, try Data(contentsOf: competing) == Data("other writer".utf8),
          job.finished, job.proofs.count == 2, job.failureKind(original.items[0].photo.id) == .review
    else { throw fault("待核验记录变化应单独待核对并保留其他组") }

    let retryRoot = root.appendingPathComponent("resume-conflicts-first")
    try fm.createDirectory(at: retryRoot, withIntermediateDirectories: true)
    var retry = TransferJob(route: .backup, source: original.source, destination: retryRoot.path, items: original.items)
    let priority = retry.items[1].photo.id
    retry.failures = [priority: "上次回执未能确认"]
    retry.requestedGroups = Set(retry.items.map { $0.photo.id })
    retry.resumePending = true
    var order = [String]()
    try retry.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1024, records: root, volumes: volumes,
                      validate: { _ in }, accepted: { item, _ in order.append(item.photo.id) })
    guard retry.complete, order.first == priority, order.count == original.items.count else {
        throw fault("未在续传新照片前先核验明确选入的异常组")
    }

    // Remove only the isolated fixture's markers to force a full comparison.
    for item in job.items { try fm.removeItem(at: day.appendingPathComponent(TransferReceipt.name(item.photo.stem))) }
    var reports = [(String, String, Double)]()
    try job.execute(TransferMeter(StopFlag()) { reports.append(($0,$1,$2)) }, limit: 1024, records: root,
                    volumes: volumes, validate: { _ in }, accepted: { _,_ in })
    guard job.complete, job.reused.count == 3,
          reports.contains(where: { $0.0.contains("比对已有文件  3/3") && $0.1.contains("已校验 0/3") && $0.2 == 1 }),
          reports.contains(where: { $0.0.contains("写入或复用  3/3") && $0.2 == 1 }),
          reports.last?.1.contains("已校验 3/3") == true else { throw fault("比对、复用与核验进度混淆") }
    let choices = job.items.map { item in
        TransferReview.Release(shot: item.photo, retained: item.photo, job: job.id, group: [], version: [],
                               cursor: nil, catalog: nil, catalogGroup: nil)
    }
    let saved = browser.list, checked = browser.checkedPhotos
    defer { browser.list = saved; browser.checkedPhotos = checked }
    browser.list = choices.prefix(2).map(\.shot)
    browser.checkedPhotos = [choices[0].shot.cacheID, choices[2].shot.cacheID]
    guard browser.checkedReleases(choices).map(\.shot.id) == [choices[0].shot.id] else { throw fault("回收超出当前结果的勾选范围") }
    browser.checkedPhotos = []
    guard browser.checkedReleases(choices).isEmpty else { throw fault("未勾选不能回收") }
    print("PASS · 分阶段进度、队列去重、核验冲突隔离和搜索勾选回收")
    let resumeTarget = root.appendingPathComponent("partial-backup")
    try fm.createDirectory(at: resumeTarget, withIntermediateDirectories: true)
    var partial = TransferJob(route: .backup, source: original.source, destination: resumeTarget.path, items: original.items)
    let manifest = root.appendingPathComponent(partial.id.uuidString + ".json")
    let first = partial.items[0].photo.id
    var interruptedJob: TransferJob?
    do {
        try partial.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1024, records: root,
                            volumes: volumes, beforePublish: { item, _ in
            guard item.photo.id != first else { return }
            // The main JSON still predates the first successful group.
            interruptedJob = try TransferJob.load(at: manifest)
            throw CancellationError()
        }, validate: { _ in }, accepted: { _,_ in })
        throw fault("没有在第二组中断")
    } catch is CancellationError {}
    guard var resumed = interruptedJob, resumed.proofs.count == 1, resumed.proofs[first] != nil else {
        throw fault("整批结束前未保存首组核验回执")
    }
    var checkedGroups = [String]()
    var duplicateRead = false
    let resumedMeter = TransferMeter(StopFlag()) { phase, _, _ in
        if phase.contains("比对已有文件") { duplicateRead = true }
    }
    try resumed.execute(resumedMeter, limit: 1024, records: root, volumes: volumes,
                        validate: { checkedGroups.append($0.photo.id) }, accepted: { _,_ in })
    guard resumed.complete, checkedGroups.count == 2, !checkedGroups.contains(first), !duplicateRead,
          resumedMeter.total == 3, resumedMeter.verified == 3, resumedMeter.bytes == 0,
          try TransferJob.load(at: manifest).complete else { throw fault("恢复重跑已完成组、重复比对或重写了已有文件") }
    print("PASS · 整批未结束即可恢复首组，续跑只核验另外两组，已写文件零重传、免二次比对")
    // Use a separate local fixture so the following transfer tests keep all
    // their originals. Only mount discovery is synthetic.
    let local = root.appendingPathComponent("early-cleanup")
    let records = root.appendingPathComponent("early-records")
    try fm.createDirectory(at: local, withIntermediateDirectories: true)
    guard let proofs = job.proofs[job.items[0].photo.id], proofs.count > 1 else { throw fault("缺少整组回执") }
    let members = try proofs.map { proof -> BinMember in
        let original = local.appendingPathComponent(proof.source.lastPathComponent)
        try fm.copyItem(at: proof.source, to: original)
        return try BinMember(original: original, stamp: FileStamp.read(original), digest: proof.digest)
    }
    let entry = BinEntry(members: members, retained: proofs.map(\.savedCopy))
    let mounts = TransferVolumes(mount: { path in
        path == day.path ? .smb(host: "fixture", root: "photos") : .local
    })
    guard entry.canReviewEarly(nasRoot: target.path), !entry.canReviewEarly(nasRoot: local.path),
          !BinEntry(members: members, retained: []).canReviewEarly(nasRoot: target.path),
          !BinEntry(members: members, retained: Array(entry.retained.dropLast())).canReviewEarly(nasRoot: target.path),
          !BinEntry(members: members, retained: entry.retained, pathBatch: UUID()).canReviewEarly(nasRoot: target.path)
    else { throw fault("提前清理范围错误") }
    try entry.store(in: records)
    guard (try? entry.purge(allowLastCopy: true, in: records, nasRoot: target.path)) == nil else {
        throw fault("本地目录冒充 NAS 提前清理")
    }
    let remote = entry.retained.last!.original
    let detached = root.appendingPathComponent("detached-sidecar")
    try fm.moveItem(at: remote, to: detached)
    guard (try? entry.purge(allowLastCopy: false, in: records, nasRoot: target.path, volumes: mounts)) == nil,
          members.allSatisfy({ fm.fileExists(atPath: $0.location(entry.id).path) })
    else { throw fault("NAS 缺件时清理了本机回收站") }
    try fm.moveItem(at: detached, to: remote)
    guard (try? entry.purge(allowLastCopy: false, in: records, nasRoot: target.path, volumes: mounts)) == nil,
          members.allSatisfy({ fm.fileExists(atPath: $0.location(entry.id).path) })
    else { throw fault("SMB 可读但无同步证明时误清理") }
    let peer = StarPeer()
    peer.archiveRoot = target
    let retained = entry.retained
    let prefix = target.path.count + 1
    let path = retained[0].original.deletingPathExtension()
    let key = String(path.deletingLastPathComponent().path.dropFirst(prefix)) + "/" + path.lastPathComponent.lowercased()
    let files = retained.map { ["path": String($0.original.path.dropFirst(prefix)), "sha256": $0.digest.base64EncodedString()] }
    peer.groups = [["location":key, "revision":1, "files":files]]
    let db = try Ratings(root.appendingPathComponent("early.sqlite"))
    let store = try SharedLibrary(db.url)
    _ = try store.receive(peer, root: target.path)
    _ = try store.receive(peer, root: target.path)
    let verification = ArchiveVerification(root: target.path, database: db.url, groups: [retained.map(\.original)], peer: peer)
    try entry.purge(allowLastCopy: false, in: records, nasRoot: target.path, volumes: mounts, verification: verification)
    guard !entry.expired, BinEntry.history(in: records).isEmpty,
          members.allSatisfy({ !fm.fileExists(atPath: $0.location(entry.id).path) }),
          entry.retained.allSatisfy({ fm.fileExists(atPath: $0.original.path) }) else { throw fault("提前清理未保留 NAS 副本") }
    print("PASS · 手动清理复核 NAS 整组，拒绝本机目录、缺件、路径整理和最后一份副本")
}
