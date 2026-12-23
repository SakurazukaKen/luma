import AppKit

func checkVideos(in path: URL) throws {
    try fm.createDirectory(at: path, withIntermediateDirectories: true)
    let base = path.resolvingSymlinksInPath()
    let card = base.appendingPathComponent("Card/DCIM")
    let camera = card.appendingPathComponent("Camera")
    let local = base.appendingPathComponent("Local")
    let nas = base.appendingPathComponent("NAS")
    for folder in [camera, nas] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let volumes = TransferVolumes(identifyCard: { _ in "card" }, outsideCard: { _, _ in true }, writableNAS: { _ in nas })
    func run(_ task: inout TransferJob) throws {
        try task.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 1024, records: base, volumes: volumes,
                         validate: { _ in }, accepted: { _, _ in })
    }

    let movies = ["A.MP4", "B.MOV", "C.M4V", "D.AVI", "E.MKV", "F.MTS", "G.M2TS", "H.MXF", "I.MPG"]
    let companions = ["A.XML", "a.thm", "A.LRV", "A.srt"]
    for name in movies + companions {
        try Data(name.utf8).write(to: camera.appendingPathComponent(name))
    }
    var task = try TransferJob.cardImport(source: card.path, destination: local.path, cardID: "card",
                                          video: VideoArchive(fallbackDay: "2024-02-29"), volumes: volumes)
    try run(&task)
    guard task.complete, task.proofs.count == 9 else { throw fault("视频未完整核验 · \(task.failures)") }
    for name in movies + companions {
        let target = local.appendingPathComponent("2024/2024-02-29/video/" + name)
        guard try Data(contentsOf: target) == Data(name.utf8) else { throw fault("视频或伴随文件内容变化") }
    }
    guard try scan(local.path, progress: { _ in }, cancelled: { false }).isEmpty else { throw fault("视频进入照片索引") }
    print("PASS · 九类视频与明确归属的伴随文件按指定日期原样导入，不进入照片索引")

    let mixed = card.appendingPathComponent("Mixed")
    try fm.createDirectory(at: mixed, withIntermediateDirectories: true)
    let retained = ["NY.MOV", "NY.xml", "NY.MOV.SRT", "unknown.thm", "Notes.txt"]
    for name in retained + ["NY.xmp"] { try Data(name.utf8).write(to: mixed.appendingPathComponent(name)) }
    try fm.createDirectory(at: mixed.appendingPathComponent("Other"), withIntermediateDirectories: false)
    let photo = mixed.appendingPathComponent("NY.JPG")
    let output = CGImageDestinationCreateWithURL(photo as CFURL, "public.jpeg" as CFString, 1, nil)!
    let tags = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2024:02:29 15:30:00"]]
    let image = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    CGImageDestinationAddImage(output, image.makeImage()!, tags as CFDictionary)
    guard CGImageDestinationFinalize(output) else { throw fault("写入照片失败") }
    var mixedJob = try TransferJob.cardImport(source: card.path, destination: local.path, cardID: "card",
                                              video: VideoArchive(fallbackDay: "2024-02-29"), volumes: volumes)
    try run(&mixedJob)
    let day = local.appendingPathComponent("2024/2024-02-29/video")
    let report = try String(contentsOf: mixedJob.log(), encoding: .utf8)
    guard mixedJob.complete, try Data(contentsOf: day.appendingPathComponent("NY.MOV.SRT")) == Data("NY.MOV.SRT".utf8),
          !fm.fileExists(atPath: day.appendingPathComponent("NY.xml").path),
          report.contains("NY.xml"), report.contains("unknown.thm"), report.contains("待核对")
    else { throw fault("同名照片和视频的伴随文件归属判断或待核对记录有误") }
    try mixedJob.removeCardSources(volumes: volumes, records: base)
    guard try Set(fm.contentsOfDirectory(atPath: mixed.path)) == Set(retained + ["Other"]),
          try Set(fm.contentsOfDirectory(atPath: camera.path)) == Set(movies + companions)
    else { throw fault("清卡范围必须限于照片和照片附属文件") }
    print("PASS · 同名照片与视频只带走可确认的伴随文件，清卡保留卡上视频、伴随文件、未知文件及目录")

    // AVAssetWriter fixture: one JPEG frame, 120 seconds beginning 30 seconds before local midnight.
    let clip = try Data(contentsOf: file(#filePath).deletingLastPathComponent().appendingPathComponent("NewYear.mov"))
    let travel = base.appendingPathComponent("Travel/DCIM")
    try fm.createDirectory(at: travel, withIntermediateDirectories: true)
    try clip.write(to: travel.appendingPathComponent("Midnight.MOV"))
    try Data("字幕".utf8).write(to: travel.appendingPathComponent("Midnight.SRT"))
    var utc = clip
    // Omit the local mdta tag and set the movie header's UTC creation time to 2025-01-01 00:30.
    utc.replaceSubrange(utc.range(of: Data("meta".utf8))!, with: Data("free".utf8))
    let start = utc.range(of: Data("mvhd".utf8))!.upperBound + 4
    utc.replaceSubrange(start..<(start + 4), with: withUnsafeBytes(of: UInt32(3818536200).bigEndian, Array.init))
    try utc.write(to: travel.appendingPathComponent("UTC.MOV"))
    var bad = clip
    bad.replaceSubrange(bad.range(of: Data("2024-12-31".utf8))!, with: Data("2999-12-31".utf8))
    try bad.write(to: travel.appendingPathComponent("Future.MOV"))
    try Data("missing".utf8).write(to: travel.appendingPathComponent("Missing.MXF"))
    var pending = try TransferJob.cardImport(source: travel.path, destination: local.path, cardID: "card", volumes: volumes)
    try run(&pending)
    guard !pending.complete, pending.proofs.count == 1, pending.failures.count == 3,
          try Data(contentsOf: local.appendingPathComponent("2024/2024-12-31/video/Midnight.MOV")) == clip
    else { throw fault("跨午夜必须用原始时区和开录时间，UTC、异常和缺失时间须待核对") }
    var legacy = pending
    legacy.failureKinds = nil
    guard legacy.videosNeedingDates.count == 3 else { throw fault("旧版日期错误仍可修正") }
    var localized = pending
    localized.failures = localized.failures.mapValues { _ in "Needs date" }
    let reloaded = try JSONDecoder().decode(TransferJob.self, from: JSONEncoder().encode(localized))
    guard reloaded.videosNeedingDates.count == 3 else { throw fault("改写提示文字不能改变日期修正操作") }
    var resolved = pending
    resolved.assignVideoDates(VideoArchive(timeZone: TimeZone(identifier: "America/Los_Angeles"), fallbackDay: "2024-12-30"))
    try run(&resolved)
    guard resolved.complete,
          try Data(contentsOf: local.appendingPathComponent("2024/2024-12-31/video/UTC.MOV")) == utc,
          try Data(contentsOf: local.appendingPathComponent("2024/2024-12-30/video/Future.MOV")) == bad,
          try Data(contentsOf: local.appendingPathComponent("2024/2024-12-30/video/Missing.MXF")) == Data("missing".utf8)
    else { throw fault("批次时区或日期错误，或改写了视频元数据") }
    print("PASS · 跨年视频按开录地日期归档，UTC 使用批次时区，缺失及异常可批量指定日期")

    // A full backup started later has no batch overrides. It must preserve
    // the verified import decision and never copy video into photo tasks.
    let prior = nas.appendingPathComponent("2024/2024-12-31/video")
    try fm.createDirectory(at: prior, withIntermediateDirectories: true)
    try Data("old".utf8).write(to: prior.appendingPathComponent("Midnight.MOV"))
    try Data("old subtitle".utf8).write(to: prior.appendingPathComponent("Midnight.SRT"))
    var backup = try TransferJob.fullBackup(source: local.path, destination: nas.path, photos: [])
    try run(&backup)
    let renamed = try fm.contentsOfDirectory(atPath: prior.path).filter { $0.hasPrefix("Midnight-") }
    guard backup.complete, backup.proofs.count == 14, renamed.count == 2,
          let movie = renamed.first(where: { $0.hasSuffix(".MOV") }),
          try Data(contentsOf: prior.appendingPathComponent(movie)) == clip,
          try Data(contentsOf: prior.appendingPathComponent(movie.replacingOccurrences(of: ".MOV", with: ".SRT"))) == Data("字幕".utf8),
          try Data(contentsOf: prior.appendingPathComponent("Midnight.MOV")) == Data("old".utf8),
          try Data(contentsOf: prior.appendingPathComponent("Midnight.SRT")) == Data("old subtitle".utf8),
          try Data(contentsOf: prior.appendingPathComponent("UTC.MOV")) == utc,
          try Data(contentsOf: nas.appendingPathComponent("2024/2024-12-30/video/Future.MOV")) == bad,
          try Data(contentsOf: nas.appendingPathComponent("2024/2024-02-29/video/NY.MOV.SRT")) == Data("NY.MOV.SRT".utf8),
          try scan(nas.path, progress: { _ in }, cancelled: { false }).isEmpty
    else { throw fault("NAS 备份丢失视频归档日、同名文件或伴随文件 · \(backup.failures)") }
    try run(&backup)
    guard backup.complete, backup.reused.count == 14 else { throw fault("重试未复用已核验视频") }
    print("PASS · NAS 备份沿用核验过的视频日期，同名异片整组加后缀，重复运行复用")

    let shared = base.appendingPathComponent("Shared/DCIM")
    try fm.createDirectory(at: shared, withIntermediateDirectories: true)
    for name in ["Same.MOV", "Same.MP4", "Same.MP4.XML", "Same.MOV.SRT", "Same.THM"] {
        try Data(name.utf8).write(to: shared.appendingPathComponent(name))
    }
    var duplicate = try TransferJob.cardImport(source: shared.path, destination: local.path, cardID: "card",
        video: VideoArchive(fallbackDay: "2024-11-30"), volumes: volumes)
    try run(&duplicate)
    let outputs = local.appendingPathComponent("2024/2024-11-30/video")
    let files = try fm.contentsOfDirectory(atPath: outputs.path).filter { !$0.hasPrefix(".") }
    guard duplicate.complete, duplicate.proofs.count == 2, duplicate.reviewFiles == [shared.path + "/Same.THM"],
          files.count == 4, let mp4 = files.first(where: { $0.hasSuffix(".MP4") }),
          try Data(contentsOf: outputs.appendingPathComponent(mp4 + ".XML")) == Data("Same.MP4.XML".utf8),
          try Data(contentsOf: outputs.appendingPathComponent("Same.MOV.SRT")) == Data("Same.MOV.SRT".utf8)
    else { throw fault("同主名视频或带完整文件名的伴随文件发生冲突 · \(duplicate.failures)") }
    print("PASS · 同一目录同主名视频分别归档，完整文件名跟随改名，共用主名的伴随文件留原位")
}
