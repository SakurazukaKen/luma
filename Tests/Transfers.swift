import AppKit

func checkTransferTiming() throws {
    var timing = TransferTiming()
    timing.record(checking: false, bytes: 1000, seconds: 10)
    precondition(timing.remaining(volume: 2000) == nil)
    timing.record(checking: true, bytes: 50, seconds: 1)
    precondition(timing.remaining(volume: 2000) == nil)
    timing.record(checking: true, bytes: 450, seconds: 9)
    // 1000 bytes left to read at 100 B/s and 1500 left to verify at 50 B/s.
    guard timing.remaining(volume: 2000) == 40, timing.remaining(volume: 500) == 0 else {
        throw fault("传输剩余时间未分别计入写入与校验")
    }
    print("PASS · transfer ETA waits for both passes and accounts for their different rates")
}

// Drive both passes and a long pause without waiting or changing system power settings.
private final class TransferTestProcess: ProcessInfo, @unchecked Sendable {
    let flag = StopFlag()
    var elapsed = 0.0
    var activity: NSObjectProtocol?
    override var systemUptime: TimeInterval { elapsed }
    override func beginActivity(options: ActivityOptions, reason: String) -> NSObjectProtocol {
        precondition(activity == nil && options.contains(.userInitiated))
        let token = NSObject()
        activity = token
        return token
    }
    override func endActivity(_ token: NSObjectProtocol) {
        precondition(activity === token)
        activity = nil
        if flag.isPaused {
            elapsed += 3600
            flag.togglePause()
        }
    }
}

func checkTransferProgress(_ folder: URL) throws {
    let source = folder.appendingPathComponent("DCIM")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    for name in ["A.JPG", "B.JPG"] { try Data(name.utf8).write(to: source.appendingPathComponent(name)) }
    let items = assemble([["", "A.JPG", "B.JPG"]], root: source.path).map {
        BatchInput(photo: $0, rating: 0, catalogDate: "260101")
    }
    for (route, read, target) in [(Route.download, "来源读取", "Mac"), (.card, "存储卡读取", "Mac"), (.backup, "Mac读取", "NAS")] {
        let destination = folder.appendingPathComponent(route.rawValue)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let volumes = TransferVolumes(identifyCard: { _ in "fixture" }, outsideCard: { _, _ in true },
                                      writableNAS: { _ in destination })
        var job = TransferJob(route: route, source: source.path, destination: destination.path, items: items, cardID: "fixture")
        var reports = [(title: String, detail: String)]()
        let process = TransferTestProcess()
        let meter = TransferMeter(process.flag, process: process) { title, detail, _ in reports.append((title, detail)) }
        let timeout = DispatchWorkItem { process.flag.stop() }
        defer { timeout.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        try job.execute(meter, limit: 5, records: folder, volumes: volumes, validate: { item in
            precondition(process.activity != nil)
            process.elapsed += 10
            if item.photo.main == "A.JPG" { process.flag.togglePause() }
        }, accepted: { _, _ in
            precondition(process.activity != nil)
            process.elapsed += 20
        })
        guard process.activity == nil, process.elapsed == 3660,
              reports.first(where: { $0.title.contains("第 2/2 批 · 写入") })?.detail.contains("约 1 分钟") == true
        else { throw fault("任务暂停时间被计入估算或结束后仍保持系统活动") }
        guard job.complete,
              let writing = reports.first(where: { $0.title.contains("第 1/2 批 · 写入") }),
              writing.detail.contains(read), writing.detail.contains(target + " 写入"),
              writing.detail.contains("剩余（含校验）估算中"),
              let checking = reports.first(where: { $0.title.contains("第 1/2 批 · 回读校验") }),
              checking.detail.contains(target + " 回读"), !checking.detail.contains("写入"),
              !checking.detail.contains("A.JPG") else {
            throw fault("传输进度未区分来源读取、目标写入与回读 · " + route.rawValue)
        }
    }
    print("PASS · transfer rates by route, pause-adjusted ETA and scoped user-initiated activity")
}

func transferTests(_ root: URL) throws {
    try checkTransferTiming()
    let folder = root.resolvingSymlinksInPath().appendingPathComponent("transfer-tests")
    try checkTransferProgress(folder.appendingPathComponent("progress"))
    try checkStageConflict(folder.appendingPathComponent("stage-conflict"))
    try checkCardRemoval(folder)
    try checkBackupLifecycle(folder.appendingPathComponent("lifecycle"))
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let source = folder.appendingPathComponent("260101")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    for name in ["A.JPG", "A.ARW", "B.JPG"] {
        try Data(name.utf8).write(to: source.appendingPathComponent(name))
    }
    let local = assemble([["260101", "A.JPG","A.ARW","B.JPG"]], root: folder.path)
    let items = local.map { BatchInput(photo: $0, rating: 0, catalogDate: "2026-01-01", bytes: 6) }
    precondition(batches(items, limit: 10).count == 2)
    precondition(batches(items, limit: 12).count == 1)
    let share = folder.appendingPathComponent("share")
    try fm.createDirectory(at: share, withIntermediateDirectories: true)
    let collision = folder.appendingPathComponent("collision")
    try fm.createDirectory(at: collision, withIntermediateDirectories: true)
    let staging = try StagedGroup(items[1], base: collision, nas: true)
    try staging.write(editRating: false) { _, _ in }
    let added = source.appendingPathComponent("B.acr")
    try Data("late".utf8).write(to: added)
    do {
        _ = try staging.verify { _,_ in }
        throw fault("来源新增组员仍发布完成")
    } catch is ImportConflict {}
    try fm.removeItem(at: added)
    let existing = staging.folder.appendingPathComponent("B.ARW")
    try Data("unrelated".utf8).write(to: existing)
    for late in [false, true] {
        let group = try StagedGroup(items[1], base: collision, nas: true)
        if late { try fm.removeItem(at: existing) }
        do {
            try group.write(editRating: false) { _, _ in }
            if late { try Data("unrelated".utf8).write(to: existing) }
            _ = try group.verify { _, _ in }
            throw fault("同名 JPG 与无关 RAW 合并")
        } catch is ImportConflict {}
        precondition(!fm.fileExists(atPath: staging.folder.appendingPathComponent("B.JPG").path))
    }
    let upload = try StagedGroup(items[0], base: share, nas: true, direct: true)
    try upload.write(editRating: false) { _, _ in }
    try Data("other".utf8).write(to: upload.folder.appendingPathComponent("Other.JPG"))
    func visible(_ linked: Bool = false) -> [String] {
        LocalIndex.read(catalog: nil, roots: linked ? [] : [share],
                        linkedFolders: linked ? [upload.folder.path] : []).photos.map(\.main)
    }
    guard visible() == ["Other.JPG"], visible(true) == ["Other.JPG"] else {
        throw fault("未回读照片组进入 Mac 索引")
    }
    _ = try upload.verify { _, _ in }
    precondition(visible() == ["A.ARW", "Other.JPG"] && visible(true) == visible())
    let browser = try Browser(Ratings(folder.appendingPathComponent("visibility.sqlite")))
    browser.root = share.path
    browser.load(true)
    waitFor { browser.scanning == nil }
    precondition(browser.library.count == 2)
    try Data("A.xmp".utf8).write(to: source.appendingPathComponent("A.xmp"))
    let updated = assemble([["", "A.JPG", "A.ARW", "A.xmp"]], root: source.path)[0]
    let supplement = try StagedGroup(BatchInput(photo: updated, rating: 0, catalogDate: "2026-01-01"), base: share, nas: true, direct: true)
    try supplement.write(editRating: false) { _, _ in }
    browser.load()
    waitFor { browser.scanning == nil }
    guard browser.library.map(\.main) == ["Other.JPG"] else { throw fault("在线缓存绕过了待核验标记") }
    _ = try supplement.verify { _, _ in }
    try fm.removeItem(at: source.appendingPathComponent("A.xmp"))
    browser.load(true)
    waitFor { browser.scanning == nil }
    precondition(browser.library.first?.files == updated.files)
    print("PASS · pending SMB groups hidden in ordinary and linked-folder scans until verified")
    let oldPhoto = local[1].identified(nil)
    let newFile = file(oldPhoto.path(oldPhoto.main))
    try Data("changed".utf8).write(to: newFile)
    do {
        _ = try backupGroup(BackupItem(photo: oldPhoto, value: 5, catalogDate: "260101", bytes: 0), base: share)
        throw fault("同路径换图后沿用了旧身份和评分")
    } catch is ImportConflict {}
    do {
        try BinEntry.deletion([oldPhoto], expected: [:]).store(in: folder.appendingPathComponent("bin"))
        fatalError("误删同路径换入的新照片")
    } catch {}
    precondition(fm.fileExists(atPath: newFile.path))
    try Data("B.JPG".utf8).write(to: newFile)
    let companion = source.appendingPathComponent("B.acr")
    let selected = local[1].identified(nil)
    try Data("new".utf8).write(to: companion)
    do {
        try BinEntry.deletion([selected], expected: [:]).store(in: folder.appendingPathComponent("bin"))
        fatalError("回收时遗漏新增组员")
    } catch {}
    precondition(fm.fileExists(atPath: newFile.path))
    try fm.removeItem(at: companion)
    let takeover = share.appendingPathComponent("2026/2026-01-01/B.JPG")
    do {
        let group = try StagedGroup(items[1], base: share, nas: true, direct: true)
        try group.write(editRating: false) { _, bytes in
            if bytes > 0 { try Data("user file".utf8).write(to: takeover, options: .atomic) }
        }
        _ = try group.verify { _, _ in }
        fatalError("接受了被替换的写入目标")
    } catch {}
    guard try Data(contentsOf: takeover) == Data("user file".utf8) else { throw fault("清理中断写入误删替换文件") }
    let interrupted = folder.appendingPathComponent("partialMac")
    try fm.createDirectory(at: interrupted, withIntermediateDirectories: true)
    let inbound = try StagedGroup(items[0], base: interrupted, nas: false)
    try inbound.write(editRating: false) { _, _ in }
    try Data("collision".utf8).write(to: inbound.folder.appendingPathComponent("A.JPG"))
    do { _ = try inbound.verify { _, _ in }; fatalError("覆盖接收目录文件") } catch {}
    guard LocalIndex.read(catalog: nil, roots: [interrupted]).photos.isEmpty else {
        throw fault("提交中断，接收目录索引了混合照片组")
    }
    print("PASS · stale ratings, substituted target and interrupted Mac publication")
    try checkSerialTransfers(items, source: source, folder: folder.appendingPathComponent("serial"))
    try checkTransferResume(items, source: source, folder: folder.appendingPathComponent("resume"))
    let taskData = folder.appendingPathComponent("task-data")
    var task = TransferJob(route: .download, source: source.path,
        destination: folder.appendingPathComponent("mac").path, items: items)
    var phases = [String]()
    let meter = TransferMeter(StopFlag()) { text, _, _ in phases.append(text) }
    try task.execute(meter, limit: 1024, records: taskData, validate: { _ in }, accepted: { _,_ in })
    precondition(task.complete && meter.written == 2 && meter.verified == 2)
    precondition(phases.first { $0.contains("回读校验") }?.contains("复用 2/2") == true)
    let saved = try Data(contentsOf: taskData.appendingPathComponent("\(task.id).json"))
    var retry = try JSONDecoder().decode(TransferJob.self, from: saved)
    try fm.removeItem(at: task.proofs[local[1].id]!.first!.destination)
    var recopied = [String]()
    try retry.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1024, records: taskData,
        validate: { _ in }, accepted: { item,_ in recopied.append(item.photo.id) })
    precondition(retry.complete && recopied == [local[1].id])
    let downloaded = try Browser(Ratings(folder.appendingPathComponent("downloaded.sqlite")))
    downloaded.onMac = true
    downloaded.root = source.path
    downloaded.target = dir(retry.destination)
    downloaded.transfers.jobs = [retry]
    downloaded.loadMac(catalog: nil, roots: [downloaded.target])
    downloaded.load(true)
    waitFor { !downloaded.macLoading && downloaded.scanning == nil }
    downloaded.setFilter(.backedUp)
    precondition(downloaded.list.count == 2)
    let jpg = source.appendingPathComponent("A.JPG"), detached = folder.appendingPathComponent("detached.JPG")
    try fm.moveItem(at: jpg, to: detached)
    downloaded.load(true)
    waitFor { downloaded.scanning == nil }
    try fm.moveItem(at: detached, to: jpg)
    guard downloaded.list.map(\.stem) == ["B"] else { throw fault("NAS 原组已不完整，下载副本仍显示已备份") }
    let changed = retry.proofs[local[0].id]!.first { $0.destination.lastPathComponent == "A.JPG" }!
    try Data("ERROR".utf8).write(to: changed.destination)
    var originalTimes = [timespec(), timespec(tv_sec: changed.copy.seconds, tv_nsec: changed.copy.nanos)]
    precondition(utimensat(AT_FDCWD, changed.destination.path, &originalTimes, 0) == 0)
    var damaged = retry
    try damaged.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1024, records: taskData,
        validate: { _ in }, accepted: { _, _ in fatalError("corrupt target accepted") })
    guard !damaged.complete && damaged.proofs[local[0].id] == nil else { throw fault("仅凭文件时间复用了损坏照片组") }
    do { try retry.removeCardSources(); fatalError("non-card deletion") } catch {}
    var incomplete = TransferJob(route: .card, source: source.path, destination: folder.path, items: items)
    incomplete.failures[local[0].id] = "conflict"
    do { try incomplete.removeCardSources(); fatalError("incomplete card deletion") } catch {}
    let stopping = StopFlag()
    stopping.stop()
    do {
        try retry.execute(TransferMeter(stopping) { _,_,_ in }, limit: 1024, records: taskData,
            validate: { _ in }, accepted: { _,_ in })
        fatalError("ignored cancellation")
    } catch {}
    print("PASS · batch phase ordering, restart, missing destination repair, card cleanup gates, cancellation")
    let dest = folder.appendingPathComponent("dest")
    try fm.createDirectory(at: dest, withIntermediateDirectories: true)
    let groups = try items.map { try StagedGroup($0, base: dest, nas: true) }
    for g in groups { try g.write(editRating: false) { _,_ in } }
    precondition(!fm.fileExists(atPath: dest.path + "/2026/2026-01-01/A.JPG"))
    let proof = try groups[0].verify { _,_ in }
    try Data("wrong".utf8).write(to: groups[1].parts[0].temp!)
    do {
        _ = try groups[1].verify { _,_ in }
        fatalError("accepted corrupt target")
    } catch {}
    let exclusive = folder.appendingPathComponent("exclusive")
    try fm.createDirectory(at: exclusive, withIntermediateDirectories: true)
    let targetDay = exclusive.appendingPathComponent("2026/2026-01-01")
    let firstFile = targetDay.appendingPathComponent("A.ARW")
    let otherFile = targetDay.appendingPathComponent("A.JPG")
    do {
        let interrupted = try StagedGroup(items[0], base: exclusive, nas: true, direct: true)
        do {
            try interrupted.write(editRating: false) { _,_ in throw fault("cancel") }
            fatalError("interruption ignored")
        } catch {}
        precondition(!fm.fileExists(atPath: firstFile.path))
    }
    let keep = Data("protected".utf8)
    try keep.write(to: firstFile)
    do {
        let mixed = try StagedGroup(items[0], base: exclusive, nas: true, direct: true)
        try mixed.write(editRating: false) { _,_ in }
        do { _ = try mixed.verify { _,_ in }; fatalError("conflict accepted") } catch is ImportConflict {}
    }
    precondition(!fm.fileExists(atPath: otherFile.path))
    do {
        _ = try streamHash(file(local[0].path("A.ARW")), to: firstFile)
        fatalError("exclusive creation overwritten")
    } catch is ImportConflict {}
    let protected = try Data(contentsOf: firstFile)
    precondition(protected == keep)
    print("PASS · exclusive destination, cancellation and conflict rollback")
    try fm.removeItem(at: firstFile)
    let rated = try StagedGroup(BatchInput(photo: items[0].photo, rating: 5, catalogDate: "2026-01-01"), base: exclusive, nas: true, direct: true)
    try rated.write(editRating: true) { _,_ in }
    let backups = try rated.verify { _,_ in }
    guard backups.count == 2 && !fm.fileExists(atPath: targetDay.appendingPathComponent("A.xmp").path)
    else { throw fault("上传写入了来源没有的星级文件") }
    let records = folder.appendingPathComponent("records")
    let unplugged = folder.appendingPathComponent("unplugged")
    try fm.moveItem(at: dest, to: unplugged)
    let both = BinEntry(members: proof.map(\.localSource) + proof.map(\.savedCopy), retained: [])
    do { try both.store(in: records); fatalError("卷离线仍继续删除") } catch {}
    precondition(proof.allSatisfy { fm.fileExists(atPath: $0.source.path) })
    try fm.moveItem(at: unplugged, to: dest)
    try both.store(in: records)
    precondition(both.members.allSatisfy { fm.fileExists(atPath: $0.location(both.id).path) && !fm.fileExists(atPath: $0.original.path) })
    try both.restore(in: records)
    let entry = BinEntry(members: proof.map(\.localSource), retained: proof.map(\.savedCopy))
    do {
        try entry.store(in: records, afterMove: { throw URLError(.networkConnectionLost) })
        fatalError("归档期间评分服务断开，未回滚")
    } catch is URLError {}
    precondition(proof.allSatisfy { fm.fileExists(atPath: $0.source.path) && fm.fileExists(atPath: $0.destination.path) })
    let deadline = Calendar.current.date(byAdding: .month, value: 1, to: entry.date)!
    precondition(!entry.eligible(at: deadline) && entry.eligible(at: deadline.addingTimeInterval(1)))
    try entry.store(in: records)
    precondition(!fm.fileExists(atPath: source.path + "/A.JPG"))
    do { try entry.purge(allowLastCopy: true, in: records); fatalError("early purge") } catch {}
    try Data("conflict".utf8).write(to: source.appendingPathComponent("A.JPG"))
    do { try entry.restore(in: records); fatalError("overwrote new file") } catch {}
    try fm.removeItem(at: source.appendingPathComponent("A.JPG"))
    try entry.restore(in: records)
    var expired = BinEntry(members: proof.map(\.localSource), retained: proof.map(\.savedCopy))
    expired.date = Calendar.current.date(byAdding: .day, value: -40, to: Date())!
    try expired.store(in: records)
    let unrelated = expired.members[0].location(expired.id).deletingLastPathComponent().appendingPathComponent("Other.JPG")
    try Data("keep".utf8).write(to: unrelated)
    try expired.purge(allowLastCopy: false, in: records)
    precondition(fm.fileExists(atPath: unrelated.path))
    precondition(fm.fileExists(atPath: proof[0].destination.path))
    let result = try scan(source.path, progress: { _ in }, cancelled: { false })
    precondition(result == [["","B.JPG"]])
    let stay = BinMember(original: file(local[1].path("B.JPG")), stamp: try FileStamp.read(file(local[1].path("B.JPG"))),
                         digest: try streamHash(file(local[1].path("B.JPG"))))
    var last = BinEntry(members: [stay], retained: [])
    last.date = expired.date
    try last.store(in: records)
    var tampered = last
    tampered.date = last.date.addingTimeInterval(-3600)
    do { try tampered.purge(allowLastCopy: true, in: records); fatalError("changed manifest accepted") } catch {}
    // Simulate a receipt write failure after the last unlink.
    let receipt = last.manifest(records.appendingPathComponent("Deleted"))
    try fm.createDirectory(at: receipt, withIntermediateDirectories: true)
    let confirmed = Date()
    do {
        try last.purge(allowLastCopy: true, in: records, clock: { confirmed })
        fatalError("missing receipt accepted")
    } catch {}
    precondition(!fm.fileExists(atPath: stay.location(last.id).path))
    try fm.removeItem(at: receipt)
    do { try last.purge(allowLastCopy: false, in: records); fatalError("missing confirmation") } catch {}
    try last.purge(allowLastCopy: true, in: records, clock: { confirmed.addingTimeInterval(86400) })
    let deleted = BinEntry.history(in: records.appendingPathComponent("Deleted"))
    precondition(deleted.first { $0.id == last.id }?.purgedAt == confirmed)
    precondition(!fm.fileExists(atPath: stay.location(last.id).path))
    var all = BinEntry(members: proof.map(\.savedCopy), retained: [])
    all.date = expired.date
    try all.store(in: records)
    do { try all.purge(allowLastCopy: false, in: records); fatalError("last copy without confirmation") } catch {}
    let replaced = all.members[1].location(all.id)
    try fm.removeItem(at: replaced)
    try fm.createSymbolicLink(at: replaced, withDestinationURL: unrelated)
    do { try all.purge(allowLastCopy: true, in: records); fatalError("deleted a link") } catch {}
    precondition(fm.fileExists(atPath: unrelated.path))
    precondition(fm.fileExists(atPath: all.members[0].location(all.id).path))
    print("PASS · batch readback, corruption, archive, restore conflict, retention, symlink and unrelated-file protection")
}

// Measure live pages during both passes. FileHandle.read can retain every
// autoreleased NSData until the outer dispatch block finishes.
private func transferFootprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
    let code = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    precondition(code == KERN_SUCCESS)
    return Int(info.phys_footprint / 1048576)
}

func transferMemoryTest(_ base: URL) throws {
    let source = base.appendingPathComponent("memory/260101")
    let target = base.appendingPathComponent("memory/backup")
    for dir in [source, target] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    let payload = Data(repeating: 7, count: 8 * 1024 * 1024)
    let items = try (0..<16).map { index -> BatchInput in
        let name = "test-\(index).ARW"
        try payload.write(to: source.appendingPathComponent(name))
        let photo = assemble([["", name]], root: source.path)[0]
        return BatchInput(photo: photo, rating: 5, catalogDate: "260101")
    }
    var stages = [StagedGroup]()
    let start = transferFootprint()
    var peak = start
    let sample: Traffic = { _,_ in peak = max(peak, transferFootprint()) }
    for item in items {
        let stage = try StagedGroup(item, base: target, nas: true, direct: true)
        try stage.write(editRating: false, traffic: sample)
        stages.append(stage)
    }
    for stage in stages { _ = try stage.verify(traffic: sample) }
    let delta = peak - start
    if delta > 64 { throw fault("迁移 128 MiB 时内存增长过大 · \(delta) MiB") }
    print("PASS · migration memory growth during 128 MiB write + verify:", delta, "MiB")
}

func checkCardRemoval(_ folder: URL) throws {
    let card = folder.appendingPathComponent("card/DCIM")
    let source = card.appendingPathComponent("260101")
    let records = folder.appendingPathComponent("card-records")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    let files = ["First.ARW", "First.JPG", "First.xmp", "Last.JPG"]
    let other = ["First.MOV", "Other.bin"]
    for name in files + other { try Data(name.utf8).write(to: source.appendingPathComponent(name)) }
    let rows = try scan(card.path, progress: { _ in }, cancelled: { false })
    let items = assemble(rows, root: card.path).map { BatchInput(photo: $0, rating: 0, catalogDate: "2026-01-01") }
    let destination = folder.appendingPathComponent("import")
    var job = TransferJob(route: .card, source: card.path, destination: destination.path, items: items, cardID: "A")
    var mounted = "A"
    let volumes = TransferVolumes(identifyCard: { _ in mounted }, outsideCard: { _, url in url.path.hasPrefix(destination.path + "/") || url.path == destination.path })
    try job.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 3, records: records, volumes: volumes,
                    validate: { _ in }, accepted: { _, _ in })
    precondition(job.complete)
    func rejected(_ task: TransferJob) throws {
        do { try task.removeCardSources(volumes: volumes, records: records); fatalError("unsafe clear") } catch {}
        let preserved = try fm.contentsOfDirectory(atPath: source.path)
        precondition(Set(preserved) == Set(files + other))
    }
    let extra = source.appendingPathComponent("Last.ARW")
    try Data("late".utf8).write(to: extra)
    var blocked = false
    do { try job.removeCardSources(volumes: volumes, records: records) } catch { blocked = true }
    guard blocked && files.allSatisfy({ fm.fileExists(atPath: source.appendingPathComponent($0).path) }) else {
        throw fault("清卡未拦截新增配对原片")
    }
    try fm.removeItem(at: extra)
    mounted = "other"
    try rejected(job)
    mounted = "A"
    var incompleteGroup = job
    incompleteGroup.proofs[items[0].photo.id]!.removeLast()
    guard !incompleteGroup.complete else { throw fault("清单遗漏文件仍显示整组已核验") }
    try rejected(incompleteGroup)
    var tampered = job
    tampered.items.removeLast()
    tampered.proofs[items.last!.photo.id] = nil
    try rejected(tampered)
    let last = destination.appendingPathComponent("2026/2026-01-01/Last.JPG")
    let detached = folder.appendingPathComponent("detached")
    try fm.moveItem(at: last, to: detached)
    try Data("damaged".utf8).write(to: last)
    try rejected(job)
    try fm.removeItem(at: last)
    try fm.moveItem(at: detached, to: last)
    let oldManifest = job
    let stop = StopFlag()
    stop.stop()
    do {
        try job.execute(TransferMeter(stop) { _, _, _ in }, limit: 3, records: records, volumes: volumes,
                        validate: { _ in }, accepted: { _, _ in })
        fatalError("忽略了中断")
    } catch {}
    let record = records.appendingPathComponent("\(job.id).json")
    job = try JSONDecoder().decode(TransferJob.self, from: Data(contentsOf: record))
    guard !job.complete, job.proofs.isEmpty else { throw fault("历史核验结果进入了当前清卡清单") }
    try rejected(oldManifest)
    try rejected(job)
    try job.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 3, records: records, volumes: volumes,
                    validate: { _ in }, accepted: { _, _ in fatalError("重复接收已核验的卡外副本") })
    try job.removeCardSources(volumes: volumes, records: records)
    let remaining = try fm.contentsOfDirectory(atPath: source.path)
    precondition(Set(remaining) == Set(other))
    print("PASS · offline import, card swap, changed manifest, failed copy and scoped manual clear")
}

func checkBackupLifecycle(_ folder: URL) throws {
    let mac = folder.appendingPathComponent("Mac")
    let share = folder.appendingPathComponent("NAS")
    let day = mac.appendingPathComponent("260102")
    let excluded = mac.appendingPathComponent("Private/260102")
    for location in [share, day, excluded] { try fm.createDirectory(at: location, withIntermediateDirectories: true) }
    for star in 0...6 {
        for suffix in ["ARW", "JPG", "xmp"] {
            let name = "IMG\(star).\(suffix)"
            try Data(name.utf8).write(to: (star == 6 ? excluded : day).appendingPathComponent(name))
        }
    }
    let browser = try Browser(Ratings(folder.appendingPathComponent("lifecycle.sqlite")))
    browser.onMac = true
    browser.target = mac
    browser.root = share.path
    browser.excluded = [excluded.deletingLastPathComponent().path]
    browser.loadMac(catalog: nil, roots: [mac])
    waitFor { !browser.macLoading }
    let photos = browser.candidates(.all, backup: true).photos
    guard photos.count == 7 else { throw fault("全量备份漏掉排除目录") }
    for shot in photos {
        let rating = Int(shot.stem.suffix(1))!
        if (1...5).contains(rating) { try browser.db.set(shot, rating) }
    }
    let rated = browser.candidates(.ratedBackup, backup: true).photos
    precondition(Set(rated.map(\.stem)) == Set((1...5).map { "IMG\($0)" }))
    let records = folder.appendingPathComponent("backup-records")
    let items = photos.map { BatchInput(photo: $0, rating: browser.db.value($0), catalogDate: "2026-01-02") }
    var task = TransferJob(route: .backup, source: mac.path, destination: share.path, items: items)
    try task.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 24, records: records,
                     volumes: TransferVolumes(writableNAS: { _ in share }), validate: { _ in },
                     accepted: { item, location in
        try browser.db.link(location.path + "/" + item.photo.stem.lowercased(), item.photo.id)
    })
    precondition(task.complete)
    browser.transfers.jobs = [task]
    browser.loadMac(catalog: nil, roots: [mac])
    browser.load(true)
    waitFor { !browser.macLoading && browser.scanning == nil }
    precondition(browser.library.count == 7 && browser.library.allSatisfy { $0.files.count == 3 })
    browser.setFilter(.backedUp)
    precondition(browser.list.count == 7)
    try browser.db.set(photos.first { $0.stem == "IMG2" }!, 4)
    for i in browser.library.indices {
        let shot = browser.library[i]
        let proof = shot.evidence!
        browser.library[i].sharedDigests = Dictionary(uniqueKeysWithValues: shot.files.map { name in
            (name, name == shot.photoName ? proof.digest : proof.companions![name]!.digest)
        })
        browser.library[i].evidence = PhotoEvidence(digest: proof.digest, stamp: nil, changeSeconds: -1, changeNanos: -1)
    }
    browser.refreshBackupStates()
    precondition(browser.library.allSatisfy { browser.db.backupState[$0.id] == .backedUp })
    let remote = browser.library.firstIndex { $0.stem == "IMG0" }!
    let shared = browser.library[remote]
    browser.library[remote].sharedDigests?["IMG0.xmp"] = Data(repeating: 3, count: 32).base64EncodedString()
    browser.refreshBackupStates()
    precondition(browser.db.backupState[shared.id] == nil && browser.transferReview().releases.isEmpty)
    browser.library[remote] = shared
    let review = browser.transferReview()
    precondition(review.downloads.isEmpty && review.imports.count == 5)
    precondition(review.changes.map(\.shot.stem) == ["IMG2"])
    precondition(review.releases.map(\.shot.stem) == ["IMG0"])
    precondition(fm.fileExists(atPath: day.appendingPathComponent("IMG0.ARW").path))
    let unsigned = day.appendingPathComponent("IMG0.ARW")
    let retained = share.appendingPathComponent("2026/2026-01-02/IMG0.JPG")
    let bin = folder.appendingPathComponent("recycle")
    func release() -> Bool {
        var result: Bool?
        DispatchQueue.global().async {
            let success: Bool
            do { success = try browser.release(review.releases, device: nil, catalog: nil, in: bin) == 1 }
            catch { success = false }
            DispatchQueue.main.async { result = success }
        }
        waitFor { result != nil }
        return result == true
    }
    let detached = folder.appendingPathComponent("detached.JPG")
    try fm.moveItem(at: retained, to: detached)
    try Data("bad copy".utf8).write(to: retained)
    precondition(!release() && fm.fileExists(atPath: unsigned.path))
    try fm.removeItem(at: retained)
    try fm.moveItem(at: detached, to: retained)
    browser.excluded.insert(day.path)
    precondition(!release() && fm.fileExists(atPath: unsigned.path))
    browser.excluded.remove(day.path)
    precondition(release() && !fm.fileExists(atPath: unsigned.path))
    let indexed = browser.mac.photos
    browser.mac.photos.removeAll { $0.stem == "IMG0" }
    browser.refreshBackupStates()
    precondition(browser.db.backupState[shared.id] == .archived)
    browser.mac.photos = indexed
    let manifest = try fm.contentsOfDirectory(at: bin, includingPropertiesForKeys: nil).first!
    let entry = try JSONDecoder().decode(BinEntry.self, from: Data(contentsOf: manifest))
    precondition(entry.members.count == 3 && entry.retained.count == 3 &&
                 entry.retained.allSatisfy { fm.fileExists(atPath: $0.original.path) })
    try entry.restore(in: bin)
    precondition(fm.fileExists(atPath: unsigned.path))
    let concurrent = try Ratings(browser.db.url)
    try concurrent.set(review.releases[0].shot, 5)
    precondition(!release() && fm.fileExists(atPath: unsigned.path), "另一连接已有新评分，旧列表不得回收")
    print("PASS · review without side effects, changed NAS, exclusion, concurrent rating, confirmed Mac-only release and restore")
    let sidecar = share.appendingPathComponent("2026/2026-01-02/IMG5.xmp")
    try Data("changed".utf8).write(to: sidecar)
    try fm.removeItem(at: share.appendingPathComponent("2026/2026-01-02/IMG4.JPG"))
    browser.load()
    waitFor { browser.scanning == nil }
    guard !browser.library.contains(where: { $0.stem == "IMG4" }) else { throw fault("缓存仍展示缺少配对 JPG 的传输组") }
    guard Set(browser.list.map(\.stem)) == ["IMG0", "IMG1", "IMG2", "IMG3", "IMG6"] else {
        throw fault("附属文件已变化仍把整组列为已备份")
    }
    try Data("new".utf8).write(to: day.appendingPathComponent("IMG3.acr"))
    browser.loadMac(catalog: nil, roots: [mac])
    waitFor { !browser.macLoading }
    precondition(Set(browser.list.map(\.stem)) == ["IMG0", "IMG1", "IMG2", "IMG6"])
    print("PASS · unrated and all star levels, excluded subtrees and whole-group backup status")
}

// Hold one job at the start of readback. A second job targeting another
// directory on the same disk must not publish files until readback finishes.
func checkSerialTransfers(_ items: [BatchInput], source: URL, folder: URL) throws {
    let reading = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
    let started = DispatchSemaphore(value: 0), published = DispatchSemaphore(value: 0)
    let workers = DispatchGroup()
    for (index, item) in items.enumerated() {
        DispatchQueue.global().async(group: workers) {
            var job = TransferJob(route: .download, source: source.path,
                                  destination: folder.appendingPathComponent("target-\(index)").path, items: [item])
            var paused = false
            let meter = TransferMeter(StopFlag()) { phase, _, _ in
                if index == 0 && !paused && phase.contains("回读校验") {
                    paused = true
                    reading.signal()
                    precondition(resume.wait(timeout: .now() + 10) == .success)
                }
            }
            if index == 1 { started.signal() }
            do {
                try job.execute(meter, limit: 1, records: folder, validate: { _ in }, accepted: { _, _ in
                    if index == 1 { published.signal() }
                })
                precondition(job.complete)
            } catch { fatalError(error.localizedDescription) }
        }
        if index == 0 { precondition(reading.wait(timeout: .now() + 5) == .success) }
    }
    precondition(started.wait(timeout: .now() + 5) == .success)
    precondition(published.wait(timeout: .now() + 0.25) == .timedOut)
    resume.signal()
    precondition(workers.wait(timeout: .now() + 5) == .success)
    precondition(published.wait(timeout: .now()) == .success)
    print("PASS · same-disk jobs remain serialized through readback")
}

func checkTransferResume(_ items: [BatchInput], source: URL, folder: URL) throws {
    let ratings = try Ratings(folder.appendingPathComponent("ratings.sqlite"))
    var job = TransferJob(route: .download, source: source.path,
                          destination: folder.appendingPathComponent("mac").path, items: items)
    let record = folder.appendingPathComponent("\(job.id).json")
    let first = items[0].photo.id, second = items[1].photo.id
    let box = folder.appendingPathComponent("bridge")
    let catalog = folder.appendingPathComponent("mock.lrcat")
    try Data("catalog".utf8).write(to: catalog)
    job.catalog = catalog
    for attempt in 1...2 {
        let flag = StopFlag()
        do {
            try job.execute(TransferMeter(flag) { _, _, _ in }, limit: 1024, records: folder, validate: { _ in
                if attempt == 2 { flag.stop() }
            }, accepted: { item, _ in
                try ratings.set(item.photo.id, item.rating, export: true)
                flag.stop()
            })
            fatalError("忽略了中断")
        } catch where flag.value {}
        job = try JSONDecoder().decode(TransferJob.self, from: Data(contentsOf: record))
        if attempt == 1 {
            let submitted = try job.queueDownloads(in: box, records: folder)!.job
            job = try JSONDecoder().decode(TransferJob.self, from: Data(contentsOf: record))
            let duplicate = try job.queueDownloads(in: box, records: folder)
            precondition(duplicate == nil)
            let ack = "OK\t" + job.photoProof(for: items[0].photo)!.destination.path + "\n"
            try Data(ack.utf8).write(to: submitted.appendingPathExtension("result"))
            try fm.removeItem(at: submitted)
        }
        guard !job.complete, ratings.copies[first] == 0, ratings.copies[second] == nil,
              job.proofs.count == (attempt == 1 ? 1 : 0) else { throw fault("中断后本次核验进度错误") }
    }
    // Another export after the interruption must survive rechecking the same copy.
    try ratings.set(first, 5, export: true)
    try job.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 1024, records: folder, validate: { _ in },
                    accepted: { item, _ in try ratings.set(item.photo.id, item.rating, export: true) })
    guard job.complete, ratings.copies[first] == 5, ratings.copies[second] == 0 else {
        throw fault("连续中断后重复提交了已核验照片组的导出记录")
    }
    let pending = try job.queueDownloads(in: box, records: folder)!.job
    let payload = try String(contentsOf: pending, encoding: .utf8)
    precondition(!payload.contains(job.photoProof(for: items[0].photo)!.destination.path))
    precondition(payload.contains(job.photoProof(for: items[1].photo)!.destination.path))
    print("PASS · repeated interruption preserves exports while requiring fresh group verification")
}
