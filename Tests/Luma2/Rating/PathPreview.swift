import AppKit
import SwiftUI

func checkPathPreview(in root: URL, image: CGImage) throws {
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let base = root.resolvingSymlinksInPath()
    func folder(_ url: URL) throws -> URL {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func photo(_ url: URL, _ time: String) throws {
        let writer = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        let tags = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: time]]
        CGImageDestinationAddImage(writer, image, tags as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { throw fault("写入照片样本失败") }
    }
    let nas = try folder(base.appendingPathComponent("NAS"))
    let old = try folder(nas.appendingPathComponent("241231"))
    let original = old.appendingPathComponent("A.JPG")
    try photo(original, "2025:01:01 00:01:02")
    try Data("RAW".utf8).write(to: old.appendingPathComponent("A.ARW"))
    try Data("edit".utf8).write(to: old.appendingPathComponent("A.xmp"))
    let before = try Data(contentsOf: original)
    let client = try Browser(Ratings(base.appendingPathComponent("ratings.sqlite")))
    client.root = nas.path
    client.networkFolder = true
    client.folderPath = old.path
    client.toggleTasks()
    defer { client.closeWorkspace() }
    guard let page = client.workspace?.tool as? TaskWorkspace else { throw fault("后台任务未打开") }
    let preview = page.paths
    func wait() throws {
        let deadline = Date().addingTimeInterval(10)
        while preview.running && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        guard !preview.running, preview.notice.isEmpty else { throw fault("整理预览失败 · " + preview.notice) }
    }
    expect(!preview.running && preview.items.isEmpty, "打开后台任务不应自动扫描历史路径")
    page.perform(.pause, queue: .paths)
    preview.start(.nas)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    page.update(force: true)
    expect(preview.items.isEmpty && page.overview.queues[.paths]?.first?.state == .held, "暂停后扫描应排队等待")
    page.perform(.resume, queue: .paths)
    try wait()
    guard preview.items.count == 1, let group = preview.items.first, group.category == .layout,
          group.files.map(\.lastPathComponent) == ["A.ARW", "A.JPG", "A.xmp"],
          group.destination?.path == nas.path + "/2025/2025-01-01",
          try Data(contentsOf: original) == before, try fm.contentsOfDirectory(atPath: nas.path) == ["241231"],
          client.folderPath == old.path, preview.selected.isEmpty
    else { throw fault("六位 NAS 目录按配对 JPG 跨年预览，保留原目录和左栏选择") }
    print("PASS · 系统维护手动预览历史 NAS 照片组，不改动文件、目录和选片范围")

    let local = try folder(base.appendingPathComponent("Local"))
    client.target = local
    let day = try folder(local.appendingPathComponent("2024/2024-12-31"))
    try photo(day.appendingPathComponent("correct.JPG"), "2024:12:31 12:00:00")
    try photo(day.appendingPathComponent("wrong.JPG"), "2025:01:01 00:00:00")
    guard home.path.hasPrefix("/tmp/") || home.path.hasPrefix("/private/tmp/") else { throw fault("测试需要隔离的主目录") }
    var legacy = [URL]()
    defer { for url in legacy { try? fm.removeItem(at: url) } }
    for name in ["Luma", "Luma 2"] {
        let retired = try folder(home.appendingPathComponent("Pictures/" + name))
        let sample = retired.appendingPathComponent(name + ".JPG")
        legacy.append(sample)
        try photo(sample, "2023:03:03 03:03:0" + (name == "Luma" ? "1" : "2"))
    }
    preview.start(.mac)
    try wait()
    guard preview.items.count == 4,
          preview.items.filter({ $0.category == .standard }).count == 1,
          preview.items.filter({ $0.category == .date }).first?.destination?.path == local.path + "/2025/2025-01-01",
          preview.items.filter({ $0.destination?.path == local.path + "/2023/2023-03-03" }).count == 2
    else { throw fault("旧默认目录应迁往当前接收目录，Mac 范围不应包含 NAS") }
    preview.start(.folder(day))
    try wait()
    guard preview.items.count == 2, preview.items.contains(where: { $0.category == .standard }) else {
        throw fault("指定目录只扫描所选子树，仍沿用所属图库根目录")
    }
    preview.start(.all)
    try wait()
    expect(preview.items.count == 5, "全部受管理图库应含 NAS 和两个旧默认目录")
    print("PASS · 新旧 Mac 图库、指定子树、全部受管理图库均保留所属归档根目录")

    let loose = try folder(local.appendingPathComponent("Loose"))
    let clip = try Data(contentsOf: file(#filePath).deletingLastPathComponent().appendingPathComponent("NewYear.mov"))
    try clip.write(to: loose.appendingPathComponent("Clip.MOV"))
    try Data("字幕".utf8).write(to: loose.appendingPathComponent("Clip.MOV.SRT"))
    var utc = clip
    utc.replaceSubrange(utc.range(of: Data("meta".utf8))!, with: Data("free".utf8))
    let start = utc.range(of: Data("mvhd".utf8))!.upperBound + 4
    utc.replaceSubrange(start..<(start + 4), with: withUnsafeBytes(of: UInt32(3818536200).bigEndian, Array.init))
    try utc.write(to: loose.appendingPathComponent("UTC.MOV"))
    for name in ["no-date.MXF", "unknown.THM", "unknown.JPG", "Clip.JPG", "Clip.xml"] {
        try Data(name.utf8).write(to: loose.appendingPathComponent(name))
    }
    preview.start(.folder(loose))
    try wait()
    guard preview.items.count == 7, preview.items.filter({ $0.category == .missing }).count == 4,
          preview.items.filter({ $0.category == .ambiguous }).count == 2,
          let movie = preview.items.first(where: { $0.category == .scattered }),
          movie.destination?.path == day.path + "/video", movie.files.map(\.lastPathComponent) == ["Clip.MOV", "Clip.MOV.SRT"]
    else { throw fault("散放视频须按原始开录日预览，缺时间和伴随归属不明单列") }
    preview.start(.folder(loose), options: VideoArchive(timeZone: TimeZone(identifier: "America/Los_Angeles"),
                                                       fallbackDay: "2024-12-30"))
    try wait()
    guard preview.items.filter({ $0.destination?.path == day.path + "/video" }).count == 2,
          preview.items.filter({ $0.destination?.path.hasPrefix(local.path + "/2024/2024-12-30") == true }).count == 3,
          try Data(contentsOf: loose.appendingPathComponent("UTC.MOV")) == utc,
          !fm.fileExists(atPath: day.path + "/video") else { throw fault("批次时区和日期仅影响建议路径") }
    print("PASS · 散放视频只带明确归属的伴随文件，跨午夜、UTC 及缺失时间可核对和指定")

    let copies = try folder(local.appendingPathComponent("Copies"))
    try fm.copyItem(at: day.appendingPathComponent("correct.JPG"), to: copies.appendingPathComponent("renamed.JPG"))
    try photo(copies.appendingPathComponent("correct.JPG"), "2024:12:31 12:01:01")
    try Data("edits".utf8).write(to: copies.appendingPathComponent("correct.xmp"))
    try Data("orphan".utf8).write(to: day.appendingPathComponent("busy.xmp"))
    try photo(copies.appendingPathComponent("busy.JPG"), "2024:12:31 12:02:02")
    try photo(copies.appendingPathComponent("other.JPG"), "2024:12:31 12:03:03")
    preview.start(.mac)
    try wait()
    func item(_ name: String) -> PathSuggestion? { preview.items.first { $0.id == copies.path + "/" + name } }
    guard item("renamed.JPG")?.category == .duplicate, item("busy.JPG")?.category == .conflict,
          let different = item("correct.JPG"), let plan = different.group, let stem = plan.outputStem,
          stem.hasPrefix("correct-"), different.targets.map(\.lastPathComponent) == [stem + ".JPG", stem + ".xmp"],
          try fm.contentsOfDirectory(atPath: day.path).sorted() == ["busy.xmp", "correct.JPG", "wrong.JPG"]
    else { throw fault("不同名称的相同副本单列，已有孤立附属文件阻止整组，明确同名异片预览整组稳定后缀") }
    preview.filter = .date
    preview.selectSafe()
    expect(preview.visible.count == 1 && preview.selected == [day.path + "/wrong.JPG"], "分类选择仅限当前可见的安全项")
    preview.filter = nil
    preview.selectSafe()
    expect(preview.selected.contains(different.id) && preview.selected.contains(copies.path + "/other.JPG") &&
           !preview.selected.contains(copies.path + "/busy.JPG") && !preview.selected.contains(copies.path + "/renamed.JPG") &&
           !preview.selected.contains(day.path + "/correct.JPG") && !preview.selected.contains(loose.path + "/unknown.JPG") &&
           !preview.selected.contains(loose.path + "/Clip.xml"), "重复、冲突、已规范及待核对的项不可勾选")
    preview.start(.folder(copies))
    try wait()
    expect(preview.selected.isEmpty && item("correct.JPG")?.group?.outputStem == stem, "重新扫描清空旧选择，整组改名稳定")
    print("PASS · 预览核对现有副本、冲突和改名，分类选择仅限安全项")

    let source = try folder(base.appendingPathComponent("Card/DCIM"))
    try Data("archive".utf8).write(to: source.appendingPathComponent("History.MPG"))
    let volumes = TransferVolumes(identifyCard: { _ in "scratch" }, outsideCard: { _, _ in true })
    var job = try TransferJob.cardImport(source: source.path, destination: local.path, cardID: "scratch",
                                         video: VideoArchive(fallbackDay: "2024-02-29"), volumes: volumes)
    try job.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 1024, records: base, volumes: volumes,
                    validate: { _ in }, accepted: { _, _ in })
    let recorded = local.appendingPathComponent("2024/2024-02-29/video")
    guard job.complete else { throw fault("缺少已核验的视频归档样本 · \(job.failures)") }
    preview.start(.folder(recorded), options: VideoArchive(fallbackDay: "2024-06-06"))
    try wait()
    expect(preview.items.first?.category == .standard, "仅缺时间的批量日期不得改变已核验过的视频归档日")
    try Data("different".utf8).write(to: recorded.appendingPathComponent("History.MPG"))
    preview.start(.folder(recorded), options: VideoArchive(fallbackDay: "2024-06-06"))
    try wait()
    expect(preview.items.first?.category == .conflict, "同名替换后原核验回执不可复用，需待核对")
    print("PASS · 复核视频内容后沿用已指定归档日，发现同名替换则标记冲突")

    preview.start(.folder(copies), options: VideoArchive(timeZone: TimeZone(identifier: "Asia/Shanghai"),
                                                        fallbackDay: "2025-01-02"))
    try wait()
    let planned = item("correct.JPG")!
    let oldStamp = try FileStamp.read(planned.files[0])
    let rated = planned.group!.photo.browsed(nil)
    try client.db.index([rated], receipts: [:])
    try client.db.set(rated, 4)
    var firstBackup = TransferJob(route: .backup, source: local.path, destination: nas.path,
                                  items: [BatchInput(photo: rated, rating: 4)])
    try firstBackup.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1, volumes: TransferVolumes(writableNAS: { dir($0) }),
                            validate: { _ in }, accepted: { _,_ in })
    defer { try? fm.removeItem(at: firstBackup.url) }
    guard firstBackup.complete else { throw fault("整理前的同名样本缺少备份回执") }
    client.mac.photos = [rated]
    preview.set(planned, selected: true)
    // Replace the hosted preview just like the maintenance back button.
    // Keep the queue on hold so the rename cannot win the race with removal.
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1050, height: 680),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    var disappeared = false
    let host = NSHostingView(rootView: AnyView(PathPlanView(preview: preview, close: {})
        .onDisappear { disappeared = true }))
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    page.perform(.pause, queue: .paths)
    preview.execute()
    host.rootView = AnyView(Text("系统维护"))
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    expect(disappeared && preview.running, "退出真实整理预览后后台任务仍在队列中")
    client.closeWorkspace()
    client.toggleTasks()
    guard let other = client.workspace?.tool as? TaskWorkspace, other.paths === preview,
          other.paths.running, other.paths.progress?.total == 1 else { throw fault("关闭页面不应取消整理") }
    other.perform(.resume, queue: .paths)
    try wait()
    expect(other.paths.scope == .folder(copies) && other.paths.zone == "Asia/Shanghai" &&
           other.paths.fallback == "2025-01-02" && other.paths.selectedBatch == preview.history.first?.id,
           "离开后再进入预览保留范围、视频时区、归档日和所选批次")
    other.update(force: true)
    expect(other.overview.queues[.paths]?.first?.state == .completed &&
           preview.history.first?.moves.first?.renameOnly == true &&
           preview.history.first?.moves.first?.originals.allSatisfy { $0.digest.isEmpty } == true,
           "同卷改名不读原片生成摘要，退出后保留处理进度")
    guard try FileStamp.read(planned.targets[0]) == oldStamp,
          try Data(contentsOf: planned.targets[1]) == Data("edits".utf8),
          !fm.fileExists(atPath: planned.id),
          fm.fileExists(atPath: day.path + "/correct.JPG"),
          fm.fileExists(atPath: copies.path + "/other.JPG"),
          fm.fileExists(atPath: copies.path + "/renamed.JPG")
    else { throw fault("仅移动所选组，整组同卷改名，保留其他副本") }
    guard let new = client.mac.photos.first, new.stem == stem, client.db.value(new) == 4,
          let task = TransferJob.history().first(where: { $0.id == firstBackup.id }), task.complete,
          task.photoProof(for: new)?.source.path == planned.targets[0].path else {
        throw fault("整组改名时保留未提升的选片评分和已有备份回执")
    }
    print("PASS · 执行所选照片组，同卷保留文件身份及未选范围")

    let savedSettings = LibrarySettings()
    let protectedFolder = try folder(local.appendingPathComponent("Private"))
    try photo(protectedFolder.appendingPathComponent("Limited.JPG"), "2025:06:03 14:12:00")
    let limitedMarker = protectedFolder.appendingPathComponent(TransferReceipt.name("Limited"))
    var priorPhoto = TransferReceipt(files: ["Limited.JPG"], complete: true, attempt: UUID())
    priorPhoto.sha256["Limited.JPG"] = Data(repeating: 73, count: 32)
    try JSONEncoder().encode(priorPhoto).write(to: limitedMarker)
    client.excluded.insert(protectedFolder.path)
    client.localAIExcluded.insert(protectedFolder.path)
    preview.start(.folder(protectedFolder))
    try wait()
    guard let protected = preview.items.first, let target = protected.destination,
          protected.rules == PathRules(ai: true, keep: true) else { throw fault("预览应保留排除规则") }
    preview.selectSafe()
    preview.execute()
    try wait()
    expect(fm.fileExists(atPath: target.path + "/Limited.JPG") &&
           client.pathRules(target.path) == client.pathRules(protectedFolder.path) &&
           !client.pathRules(target.deletingLastPathComponent().path).active, "保护设置只跟随所选文件")
    expect(preview.history.first?.moves.first?.output.date == "250603", "保护目录沿用原拍摄日作为日期索引")
    guard let photoBatch = preview.history.first, let movedPhoto = photoBatch.moves.first,
          try TransferReceipt.read(movedPhoto.targetMarker) == priorPhoto else {
        throw fault("仅改路径不得给旧的照片回执签发新批次")
    }
    preview.undo(photoBatch)
    try wait()
    guard try TransferReceipt.read(limitedMarker) == priorPhoto else { throw fault("撤销后须原样恢复旧照片回执") }
    let received = protectedFolder.appendingPathComponent("Received.MPG")
    try Data("movie".utf8).write(to: received)
    var recordedDay = TransferReceipt(files: ["Received.MPG"], complete: true, attempt: UUID(), videoDay: "2025-06-03")
    recordedDay.sha256["Received.MPG"] = try streamHash(received)
    let videoMarker = protectedFolder.appendingPathComponent(TransferReceipt.name("Received"))
    try JSONEncoder().encode(recordedDay).write(to: videoMarker)
    preview.start(.folder(protectedFolder))
    try wait()
    preview.filter = .scattered
    preview.selectSafe()
    preview.execute()
    try wait()
    guard let movedVideo = preview.history.first?.moves.first, movedVideo.shot.isVideo,
          movedVideo.renameOnly == true, try TransferReceipt.read(movedVideo.targetMarker)?.videoDay == "2025-06-03"
    else { throw fault("受保护视频应同卷改名并沿用核验过的拍摄日") }
    savedSettings.saveExclusions()
    prefs.set(savedSettings.aiExclusions, forKey: "aiExcludedFolders")
    print("PASS · 关闭任务页保留进度，同卷直接改名，AI 和批量迁移保护跟随原组")
    let videos = try folder(local.appendingPathComponent("Clips"))
    for name in ["One.MPG", "One.MPG.SRT", "Two.MPG", "Two.xml", "Three.MPG", "Three.xml"] {
        try Data(name.utf8).write(to: videos.appendingPathComponent(name))
    }
    preview.start(.folder(videos), options: VideoArchive(fallbackDay: "2024-06-06"))
    try wait()
    preview.filter = .scattered
    preview.selectSafe()
    let newDay = local.appendingPathComponent("2024/2024-06-06/video")
    try Data("改动".utf8).write(to: videos.appendingPathComponent("Three.xml"))
    preview.execute()
    preview.cancel()
    func settle(_ page: PathPreview) throws {
        let deadline = Date().addingTimeInterval(10)
        while page.running && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard !page.running else { throw fault("路径整理超时") }
    }
    try settle(preview)
    let smb = PathPreview(client, isSMB: { path in
        [nas.path, videos.path].contains { path == $0 || path.hasPrefix($0 + "/") }
    })
    for scope in [PathScope.nas, .all, .folder(old), .folder(videos)] {
        smb.start(scope)
        try settle(smb)
        expect(smb.items.isEmpty && smb.notice.contains("NAS Web"), "实际 SMB 挂载和子目录只引导 NAS 后台执行")
    }
    smb.resume(smb.history.first!)
    try settle(smb)
    expect(smb.notice.contains("NAS Web") && fm.fileExists(atPath: videos.path + "/One.MPG") &&
           !fm.fileExists(atPath: newDay.path + "/One.MPG"), "旧批次继续也不得在 SMB 上复制、回收原片")
    let webPeer = StarPeer()
    webPeer.smbHost = "192.0.2.8"
    client.ratingPeer = { webPeer }
    expect(smb.nasWebURL?.absoluteString == "https://192.0.2.8:8443/", "从已配对设备获得 NAS Web 地址")
    webPeer.smbHost = "192.0.2.8@other.invalid"
    expect(smb.nasWebURL == nil, "NAS Web 链接禁止嵌入凭据或第二主机")
    client.ratingPeer = { nil }
    let reopened = PathPreview(client)
    guard let batch = reopened.history.first else { throw fault("未记录中断批次") }
    reopened.resume(batch)
    try settle(reopened)
    guard try Data(contentsOf: newDay.appendingPathComponent("One.MPG.SRT")) == Data("One.MPG.SRT".utf8),
          try Data(contentsOf: newDay.appendingPathComponent("Two.MPG")) == Data("Two.MPG".utf8),
          try Data(contentsOf: videos.appendingPathComponent("Three.xml")) == Data("改动".utf8),
          fm.fileExists(atPath: videos.path + "/Three.MPG"), !reopened.notice.isEmpty
    else { throw fault("续跑执行安全组，跳过预览后已改动的组 · " + reopened.notice) }
    try Data("用户新字幕".utf8).write(to: newDay.appendingPathComponent("One.MPG.SRT"))
    reopened.undo(batch)
    expect(reopened.progress?.processed == 0 && reopened.progress?.total == 2,
           "撤销仅统计待恢复组，首组处理前进度为零")
    try settle(reopened)
    expect(reopened.progress?.processed == 2 && reopened.progress?.undone == 1 && reopened.progress?.review == 1,
           "撤销后区分已恢复与后续修改的待核对组")
    guard !reopened.notice.isEmpty, fm.fileExists(atPath: newDay.path + "/One.MPG"),
          try Data(contentsOf: newDay.appendingPathComponent("One.MPG.SRT")) == Data("用户新字幕".utf8),
          try Data(contentsOf: videos.appendingPathComponent("Two.MPG")) == Data("Two.MPG".utf8),
          try Data(contentsOf: videos.appendingPathComponent("Two.xml")) == Data("Two.xml".utf8),
          !fm.fileExists(atPath: newDay.path + "/Two.xml"), fm.fileExists(atPath: planned.targets[0].path)
    else { throw fault("按批撤销保留后续编辑及其视频，不影响其他批次 · " + reopened.notice) }
    print("PASS · 重开任务继续中断批次，撤销跳过已修改组，视频伴随文件保留关联")
    // With an attached scratch image this exercises real device boundaries.
    // Otherwise substitute volume discovery only. All writes, checksums,
    // recycle receipts, restarts and restores still go through the app.
    let mounted = environment["LUMA_TEST_PATH_VOLUME"].map(dir)
    if let mounted {
        guard mounted.path.hasPrefix("/private/tmp/luma"), try volumeDevice(mounted) != volumeDevice(base)
        else { throw fault("跨卷测试须挂载独立的临时卷") }
    }
    let otherVolume = try folder((mounted ?? base).appendingPathComponent(UUID().uuidString))
    let retired = try folder(home.appendingPathComponent("Pictures/Luma/Mixed"))
    defer { try? fm.removeItem(at: retired) }
    let sourceFiles = ["Test.MPG", "Test.MPG.SRT"]
    for name in sourceFiles { try Data(name.utf8).write(to: retired.appendingPathComponent(name)) }
    let large = Data(repeating: 77, count: 3 * 1024 * 1024)
    try large.write(to: retired.appendingPathComponent("Test.MPG"))
    let marker = retired.appendingPathComponent(TransferReceipt.name("Test"))
    var previous = TransferReceipt(files: sourceFiles, complete: true, attempt: UUID(), aiExcluded: true, videoDay: "2024-01-02")
    for name in sourceFiles { previous.sha256[name] = try streamHash(retired.appendingPathComponent(name)) }
    try JSONEncoder().encode(previous).write(to: marker)
    client.target = otherVolume
    let cross = mounted == nil ? PathPreview(client, sameVolume: { _, _ in false }) : PathPreview(client)
    cross.start(.folder(retired), options: VideoArchive(fallbackDay: "2024-01-02"))
    try settle(cross)
    guard let movie = cross.items.first, movie.destination?.path == otherVolume.path + "/2024/2024-01-02/video"
    else { throw fault("跨卷迁移预览应使用当前接收目录") }
    cross.selectSafe()
    let detached = otherVolume.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    try fm.moveItem(at: otherVolume, to: detached)
    cross.execute()
    try settle(cross)
    guard let interrupted = cross.history.first, !cross.notice.isEmpty,
          !fm.fileExists(atPath: otherVolume.path), fm.fileExists(atPath: movie.id)
    else { throw fault("断开的目标不得在原卷重建，保留整组源文件") }
    try fm.moveItem(at: detached, to: otherVolume)
    func interrupt(_ stage: String) throws {
        // End only our isolated child. No unwind, catch or cleanup may run.
        let child = Process()
        child.executableURL = file(CommandLine.arguments[0])
        child.arguments = [stage, client.db.url.path]
        try child.run()
        child.waitUntilExit()
        guard child.terminationStatus == 91 else { throw fault("未在预定写入点中断") }
    }
    try interrupt("--path-prefix-interruption")
    let partial = try FileStamp.read(movie.targets[0])
    guard partial.size > 0, partial.size < large.count, fm.fileExists(atPath: movie.id) else {
        throw fault("应在写入中途退出并保留源文件")
    }
    func replaceFirstByte(_ value: UInt8) throws {
        let file = try FileHandle(forWritingTo: movie.targets[0])
        try file.write(contentsOf: Data([value]))
        try file.close()
    }
    try replaceFirstByte(78)
    cross.resume(interrupted)
    try settle(cross)
    guard !cross.notice.isEmpty, try FileStamp.read(movie.targets[0]).size == partial.size,
          try Data(contentsOf: movie.targets[0]).first == 78, fm.fileExists(atPath: movie.id)
    else { throw fault("不能续写已改变的前缀") }
    try replaceFirstByte(77)
    try interrupt("--path-copy-interruption")
    let pendingStamp = try FileStamp.read(movie.targets[0])
    guard pendingStamp.inode == partial.inode, try Data(contentsOf: movie.targets[0]) == large else {
        throw fault("须续写原有预留文件")
    }
    guard fm.fileExists(atPath: movie.id), !fm.fileExists(atPath: movie.targets[1].path),
          try TransferReceipt.read(movie.destination!.appendingPathComponent(TransferReceipt.name("Test")))?.complete == false
    else { throw fault("未完成的跨卷组不得回收原件或发布回执") }
    let savedTarget = otherVolume.appendingPathComponent("interrupted")
    try fm.moveItem(at: movie.targets[0], to: savedTarget)
    try Data(contentsOf: savedTarget).write(to: movie.targets[0])
    let replacement = try FileStamp.read(movie.targets[0])
    cross.resume(interrupted)
    try settle(cross)
    guard !cross.notice.isEmpty, try FileStamp.read(movie.targets[0]) == replacement,
          fm.fileExists(atPath: movie.id), !fm.fileExists(atPath: movie.targets[1].path)
    else { throw fault("同内容的替换文件不属于原整理操作") }
    try fm.moveItem(at: movie.targets[0], to: otherVolume.appendingPathComponent("replacement"))
    try fm.moveItem(at: savedTarget, to: movie.targets[0])
    cross.resume(interrupted)
    try settle(cross)
    guard try FileStamp.read(movie.targets[0]) == pendingStamp, cross.notice.isEmpty else {
        throw fault("强退后应复核并续用已落盘的同一文件 · " + cross.notice)
    }
    let bin = BinEntry.history().first { $0.members.first?.original.path == movie.id }
    guard let bin, bin.members.count == 2, !fm.fileExists(atPath: movie.id),
          let latest = cross.history.first,
          let receipt = try TransferReceipt.read(movie.destination!.appendingPathComponent(TransferReceipt.name("Test"))),
          receipt.complete, receipt.videoDay == "2024-01-02", Set(receipt.files) == Set(sourceFiles)
    else { throw fault("跨卷写入整组回执后在原卷回收 · " + cross.notice) }
    for member in bin.members {
        try PinnedFile(member.location(bin.id), allowVideo: true).verify(member.stamp, member.digest)
        guard try streamHash(movie.destination!.appendingPathComponent(member.original.lastPathComponent)) == member.digest,
              receipt.sha256[member.original.lastPathComponent] == member.digest else { throw fault("回收和归档内容须与回执一致") }
    }
    try interrupt("--path-undo-interruption")
    let restoredStamp = try FileStamp.read(marker)
    let retry = PathPreview(client)
    guard let interruptedUndo = retry.history.first, interruptedUndo.id == latest.id,
          interruptedUndo.canResume, try TransferReceipt.read(marker)?.attempt == previous.attempt
    else { throw fault("撤销强退前应已恢复旧回执") }
    let originalMarker = retired.appendingPathComponent(".saved-receipt")
    try fm.moveItem(at: marker, to: originalMarker)
    var otherReceipt = previous
    otherReceipt.attempt = UUID()
    try JSONEncoder().encode(otherReceipt).write(to: marker)
    retry.resume(interruptedUndo)
    try settle(retry)
    guard !retry.notice.isEmpty, try TransferReceipt.read(marker)?.attempt == otherReceipt.attempt else {
        throw fault("不同传输的回执不得被覆盖")
    }
    try fm.moveItem(at: marker, to: retired.appendingPathComponent(".other-receipt"))
    try fm.moveItem(at: originalMarker, to: marker)
    retry.resume(interruptedUndo)
    try settle(retry)
    guard retry.notice.isEmpty, retry.history.first?.canUndo == false, retry.history.first?.canResume == false,
          try FileStamp.read(marker) == restoredStamp else { throw fault("强退后应认出已恢复的旧回执 · " + retry.notice) }
    guard !fm.fileExists(atPath: movie.targets[0].path), try Data(contentsOf: movie.files[1]) == Data("Test.MPG.SRT".utf8),
          !BinEntry.history().contains(where: { $0.id == bin.id }),
          BinEntry.history().contains(where: { $0.members.first?.original == movie.targets[0] })
    else { throw fault("跨卷撤销恢复原件并回收新副本 · " + cross.notice) }
    print("PASS · 跨卷写入强退后复用同一文件并拒绝替换，撤销强退后认出原回执")
    print("PASS · 跨卷整组独占写入并回读，逐文件原卷回收，撤销保留副本")
    client.target = local
    let savedPhoto = copies.appendingPathComponent("other.JPG")
    let savedShot = assemble([["","other.JPG"]], root: copies.path)[0].browsed(nil).identified(nil, checkGroup: true)
    let owned = try folder(local.appendingPathComponent("Personal"))
    try photo(owned.appendingPathComponent("Registered.JPG"), "2024:12:31 15:00:00")
    let registered = assemble([["","Registered.JPG"]], root: owned.path)[0]
    client.mac.catalogIndex.data[registered.id] = CatalogGroup(originals: [CatalogPhoto(id: 8, name: "Registered.JPG", rating: 2, date: "")])
    client.mac.photos = [savedShot, registered]
    try client.db.index([savedShot], receipts: [:])
    try client.db.set(savedShot, 5)
    for field in ["favorite", "tag:灯光", "album:精选"] { try client.db.mark(savedShot, field, true) }
    var backup = TransferJob(route: .backup, source: local.path, destination: nas.path, items: [BatchInput(photo: savedShot, rating: 5)])
    try backup.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1, volumes: TransferVolumes(writableNAS: { dir($0) }),
                       validate: { _ in }, accepted: { _,_ in })
    defer { try? fm.removeItem(at: backup.url) }
    guard backup.complete else { throw fault("整理前的备份验证失败") }
    client.transfers.refresh()
    preview.start(.mac)
    try wait()
    for item in preview.items where [savedPhoto.path, registered.path(registered.main)].contains(item.id) {
        preview.set(item, selected: true)
    }
    preview.execute()
    try settle(preview)
    guard fm.fileExists(atPath: registered.path(registered.main)), preview.notice.contains("Lightroom"),
          let moved = client.mac.photos.first(where: { $0.folder == day.path && $0.main == "other.JPG" }),
          !client.mac.photos.contains(where: { $0.id == savedShot.id }),
          client.db.value(moved) == 5, client.db.identity(moved) == client.db.identity(savedShot),
          client.db.collections(moved) == ["favorite", "tag:灯光", "album:精选"],
          let verified = TransferJob.history().first(where: { $0.id == backup.id }), verified.complete,
          verified.photoProof(for: moved)?.source.path == moved.path(moved.main)
    else { throw fault("暂缓 Lightroom 登记组，增量迁移身份、评分、收藏及核验记录 · " + preview.notice) }
    print("PASS · 暂缓 Lightroom 引用，保留迁移照片的身份、标注和备份证据")

    let race = try folder(local.appendingPathComponent("Race"))
    let edit = race.appendingPathComponent("Edited.xmp")
    try photo(race.appendingPathComponent("Edited.JPG"), "2024:12:31 18:08:02")
    try photo(race.appendingPathComponent("New.JPG"), "2024:12:31 18:08:03")
    try Data("before".utf8).write(to: edit)
    let fixedTime = Date(timeIntervalSince1970: 1700000000)
    try fm.setAttributes([.modificationDate: fixedTime], ofItemAtPath: edit.path)
    preview.start(.folder(race))
    try wait()
    preview.selectSafe()
    let handle = try FileHandle(forWritingTo: edit)
    try handle.write(contentsOf: Data("after!".utf8))
    try handle.close()
    try fm.setAttributes([.modificationDate: fixedTime], ofItemAtPath: edit.path)
    try Data("race".utf8).write(to: day.appendingPathComponent("New.JPG"))
    preview.execute()
    try settle(preview)
    guard fm.fileExists(atPath: edit.path), try Data(contentsOf: edit) == Data("after!".utf8),
          fm.fileExists(atPath: race.path + "/New.JPG"), try Data(contentsOf: day.appendingPathComponent("New.JPG")) == Data("race".utf8),
          !preview.notice.isEmpty else { throw fault("预览后同大小、同修改时间的编辑和并发占位均阻止整组") }
    print("PASS · 预览后原位修图与同名占位均不被覆盖")

    let peer = StarPeer()
    let changing = group.files[0]
    let payload = try Data(contentsOf: changing)
    try fm.setAttributes([.modificationDate: fixedTime], ofItemAtPath: changing.path)
    func changePreservingStamp(_ data: Data) throws {
        let file = try FileHandle(forWritingTo: changing)
        try file.write(contentsOf: data)
        try file.close()
        try fm.setAttributes([.modificationDate: fixedTime], ofItemAtPath: changing.path)
    }
    let sourceGroup = try group.files.map { url in
        ["path": "241231/" + url.lastPathComponent, "sha256": try streamHash(url).base64EncodedString()]
    }
    peer.groups = [["location": "241231/a", "revision": 7, "files": sourceGroup]]
    let store = try SharedLibrary(client.db.url)
    _ = try store.receive(peer, root: nas.path)
    client.sharedCheckpoint = try store.receive(peer, root: nas.path)
    client.library = try store.snapshot(root: nas.path)!.photos
    let previousFrame = client.library[0].frameVersion
    preview.start(.folder(old))
    try wait()
    preview.selectSafe()
    let replacementBytes = Data(repeating: 12, count: payload.count)
    PathMove.beforeNetworkRetirement = { try changePreservingStamp(replacementBytes) }
    defer { PathMove.beforeNetworkRetirement = nil }
    preview.execute()
    try settle(preview)
    PathMove.beforeNetworkRetirement = nil
    guard !preview.notice.isEmpty, try Data(contentsOf: changing) == replacementBytes,
          let unfinished = preview.history.first, unfinished.canResume else {
        throw fault("NAS 整理回读后发生等长原位修改，必须保留最新内容")
    }
    try changePreservingStamp(payload)
    preview.resume(unfinished)
    try settle(preview)
    let offline = try SharedLibrary(client.db.url).snapshot(root: nas.path)
    guard let current = offline?.photos.first, current.id == nas.path + "/2025/2025-01-01/a",
          current.frameVersion == previousFrame, current.sharedRevision == nil, peer.sent.isEmpty,
          client.library.first?.id == current.id else { throw fault("路径整理后离线索引需保留原画面，待 NAS 确认新版本 · " + preview.notice) }
    print("PASS · 配对图库离线重开保留已整理路径和画面，未向 NAS 发送评分或旧路径版本")
    guard let networkBatch = preview.history.first, let recycle = BinEntry.history().first(where: {
        $0.pathBatch == networkBatch.id && $0.members.count == 3
    }) else { throw fault("NAS 同卷整理应独占创建、回读并在原卷回收") }
    for member in recycle.members { try member.verify(at: member.location(recycle.id)) }
    for target in group.targets { guard fm.fileExists(atPath: target.path) else { throw fault("缺少归档成员") } }
    let occupied = old.appendingPathComponent("A.xmp")
    try Data("other edit".utf8).write(to: occupied, options: .withoutOverwriting)
    preview.undo(networkBatch)
    try settle(preview)
    guard !preview.notice.isEmpty, try Data(contentsOf: occupied) == Data("other edit".utf8),
          !fm.fileExists(atPath: original.path) else { throw fault("撤销不能覆盖已有文件") }
    try fm.moveItem(at: occupied, to: base.appendingPathComponent("other.xmp"))
    preview.undo(networkBatch)
    try settle(preview)
    guard preview.notice.isEmpty, try Data(contentsOf: original) == before,
          try Data(contentsOf: occupied) == Data("edit".utf8),
          !group.targets.contains(where: { fm.fileExists(atPath: $0.path) }),
          !BinEntry.history().contains(where: { $0.id == recycle.id }),
          BinEntry.history().contains(where: { $0.pathBatch == networkBatch.id && $0.members.count == 3 }) else {
        throw fault("NAS 组应可恢复原位置并回收归档副本 · " + preview.notice)
    }
    print("PASS · NAS 同卷整组回读后回收，撤销不覆盖并恢复原路径")
}
