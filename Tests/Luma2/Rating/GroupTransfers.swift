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
        if phase.contains("回读校验") && !replaced {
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
