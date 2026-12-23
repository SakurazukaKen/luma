import AppKit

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
    preview.start(.nas)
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
}
