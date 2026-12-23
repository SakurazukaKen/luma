import AppKit

func checkImportPhotos(in base: URL, image: CGImage) throws {
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    let fixture = base.resolvingSymlinksInPath()
    let card = fixture.appendingPathComponent("card/DCIM")
    let source = card.appendingPathComponent("210101")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    func photo(_ name: String, _ time: String, _ offset: String) throws {
        let url = source.appendingPathComponent(name)
        let output = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        let tags = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: time,
                                                   kCGImagePropertyExifOffsetTimeOriginal: offset]]
        CGImageDestinationAddImage(output, image, tags as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw fault("写入测试 EXIF 失败") }
    }
    try photo("NY.ARW", "2025:12:31 23:59:59", "-08:00")
    try photo("NY.JPG", "2026:01:01 00:00:01", "+08:00")
    let destination = fixture.appendingPathComponent("Custom")
    let volumes = TransferVolumes(identifyCard: { _ in "card" }, outsideCard: { _, _ in true })
    let rows = try scan(card.path, progress: { _ in }, cancelled: { false })
    let items = assemble(rows, root: card.path).map { BatchInput(photo: $0, rating: 0) }
    var job = TransferJob(route: .card, source: card.path, destination: destination.path, items: items, cardID: "card")
    try job.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 1024, records: fixture, volumes: volumes,
                    validate: { _ in }, accepted: { _, _ in })
    for name in ["NY.ARW", "NY.JPG"] {
        let copy = destination.appendingPathComponent("2025/2025-12-31/" + name)
        guard job.complete, fm.fileExists(atPath: copy.path),
              try Data(contentsOf: copy) == Data(contentsOf: source.appendingPathComponent(name))
        else { throw fault("跨年导入未按 RAW 相机当地拍摄日归档整组") }
    }
    print("PASS · 存储卡跨年导入优先采用 RAW 的相机当地日期")

    try Data("missing exif".utf8).write(to: source.appendingPathComponent("Dawn.ARW"))
    try photo("Dawn.JPG", "2026:01:01 00:00:01", "+14:00")
    try Data("catalog".utf8).write(to: source.appendingPathComponent("Catalog.JPG"))
    let photos = assemble(try scan(card.path, progress: { _ in }, cancelled: { false }), root: card.path)
    let withCatalog = photos.map { BatchInput(photo: $0, rating: 0, catalogDate: "1999-12-31") }
    for route in [Route.download, .backup] {
        let root = fixture.appendingPathComponent(route == .backup ? "NAS" : "Manual")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        var task = TransferJob(route: route, source: card.path, destination: root.path, items: withCatalog)
        try task.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 1024, records: fixture,
                         volumes: TransferVolumes(writableNAS: { _ in root }), validate: { _ in }, accepted: { _, _ in })
        let expected = ["2025/2025-12-31/NY.ARW", "2025/2025-12-31/NY.JPG", "2026/2026-01-01/Dawn.ARW",
                        "2026/2026-01-01/Dawn.JPG", "1999/1999-12-31/Catalog.JPG"]
        let files = task.proofs.values.flatMap { $0.map { $0.destination.path } }
        guard task.complete, Set(files) == Set(expected.map { root.path + "/" + $0 }),
              files.allSatisfy(fm.fileExists(atPath:)) else { throw fault(route.rawValue + " 未按拍摄日归档") }
        print("PASS · " + route.rawValue + " 先用 RAW，缺失时依次采用配对 JPG 和已有拍摄日期")
    }

    let review = fixture.appendingPathComponent("Review")
    var undated = TransferJob(route: .download, source: card.path, destination: review.path,
        items: photos.map { BatchInput(photo: $0, rating: 0, catalogDate: "2026-02-29") })
    try undated.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 1024, records: fixture,
                        validate: { _ in }, accepted: { _, _ in })
    let unsolved = photos.first { $0.stem == "Catalog" }!
    let copies = try scan(review.path, progress: { _ in }, cancelled: { false })
    guard !undated.complete, undated.proofs.count == 2, undated.failures[unsolved.id]?.contains("待核对") == true,
          !copies.flatMap({ $0 }).contains("Catalog.JPG"), fm.fileExists(atPath: unsolved.path(unsolved.main))
    else { throw fault("不能把目录名或文件时间用作拍摄日，日期不明的照片组须待核对") }
    print("PASS · 日期不明时待核对，不影响其他照片组")

    var known = unsolved.identified(nil)
    known.evidence?.capture = Capture(day: "2024-02-29")
    let recovered = try transfer(known, 0, root: card.path, destination: review)
    guard recovered.path == review.path + "/2024/2024-02-29",
          fm.fileExists(atPath: recovered.appendingPathComponent("Catalog.JPG").path)
    else { throw fault("未使用已有拍摄时间") }
    print("PASS · 原片无 EXIF 时可复用已确认相同照片的拍摄日期")

    let nas = fixture.appendingPathComponent("NAS")
    let receipt = try backupGroup(BackupItem(photo: known, value: 0, catalogDate: nil, bytes: 0), base: nas)
    let indexed = assemble([receipt.row], root: nas.path)
    guard indexed.count == 1, indexed[0].folder == nas.path + "/2024/2024-02-29",
          fm.fileExists(atPath: indexed[0].path(indexed[0].main)) else { throw fault("NAS 索引回执丢失年份目录") }
    print("PASS · NAS 回执能定位到年份目录下的原片")

    guard home.path.hasPrefix("/tmp/") || home.path.hasPrefix("/private/tmp/") else { throw fault("测试需要隔离的主目录") }
    for name in ["Luma", "Luma 2"] {
        let old = home.appendingPathComponent("Pictures/" + name)
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        let history = old.appendingPathComponent("old.JPG")
        try Data("history".utf8).write(to: history)
        var retry = TransferJob(route: .download, source: card.path, destination: old.path, items: items)
        do {
            try retry.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 1024, records: fixture,
                              validate: { _ in }, accepted: { _, _ in })
            throw fault("旧任务不应继续向旧默认目录写入")
        } catch where error.localizedDescription.contains("旧默认目录已停止接收") {}
        guard try fm.contentsOfDirectory(atPath: old.path) == ["old.JPG"],
              try Data(contentsOf: history) == Data("history".utf8) else { throw fault("重试改变了旧目录内容") }
    }
    print("PASS · 恢复旧任务不再写入旧目录，已有原片保留原位")
}
