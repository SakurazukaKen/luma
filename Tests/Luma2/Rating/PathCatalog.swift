import AppKit
import SQLite3

func checkPathCatalog(in base: URL, jpeg: Data) throws {
    let source = base.appendingPathComponent("Loose")
    let target = base.appendingPathComponent("2025/2025-01-02")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    let catalog = base.appendingPathComponent("Test.lrcat")
    let other = base.appendingPathComponent("Other.lrcat")
    func update(_ sql: String, in url: URL = catalog) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(url.path, &db) == SQLITE_OK, sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
        else { throw fault("无法创建隔离目录") }
    }
    let schema = """
        CREATE TABLE AgLibraryRootFolder(id_local,absolutePath);
        CREATE TABLE AgLibraryFolder(id_local,rootFolder,pathFromRoot);
        CREATE TABLE AgLibraryFile(id_local,folder,idx_filename);
        CREATE TABLE Adobe_images(rootFile,captureTime,rating,id_local,masterImage);
        INSERT INTO AgLibraryRootFolder VALUES (1,'\(base.path)/');
        INSERT INTO AgLibraryFolder VALUES (1,1,'Loose/'),(2,1,'2025/2025-01-02/');
        """
    try update(schema, in: other)
    try update(schema + """
        INSERT INTO AgLibraryFile VALUES (1,1,'Master.JPG');
        INSERT INTO Adobe_images VALUES (1,NULL,0,11,NULL),(1,NULL,5,12,11);
        """)
    let client = try Browser(Ratings(base.appendingPathComponent("ratings.sqlite")))
    client.target = base
    Lightroom.selectCatalog(catalog)
    defer { prefs.removeObject(forKey: "ratingCatalog") }
    var page = PathPreview(client)
    func wait() throws {
        let deadline = Date().addingTimeInterval(10)
        while page.running && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard !page.running else { throw fault("等待路径整理超时") }
    }
    func scan() throws {
        page.start(.folder(source), options: VideoArchive(fallbackDay: "2025-01-02"))
        try wait()
        page.selectSafe()
        guard !page.selected.isEmpty else { throw fault("缺少待整理样本 · " + page.notice) }
    }
    let master = source.appendingPathComponent("Master.JPG")
    try jpeg.write(to: master)
    try scan()
    Lightroom.selectCatalog(other)
    page.execute()
    try wait()
    expect(fm.fileExists(atPath: master.path) && page.notice.contains("Lightroom") &&
           page.history.first?.canUndo == false, "预览后切换指定目录不得绕过 Lightroom 登记")
    print("PASS · 预览后更换 Lightroom 目录时保留原位")

    Lightroom.selectCatalog(catalog)
    let edit = source.appendingPathComponent("Master.xmp")
    let edited = Data("later edits".utf8)
    try edited.write(to: edit)
    for (i, name) in ["Conflict", "Safe", "Virtual", "Target"].enumerated() {
        try (jpeg + Data([UInt8(i)])).write(to: source.appendingPathComponent(name + ".JPG"))
    }
    try scan()
    try update("""
        INSERT INTO AgLibraryFile VALUES (2,1,'Conflict.JPG'),(3,1,'Virtual.JPG'),(4,2,'Target.JPG');
        INSERT INTO Adobe_images VALUES (2,NULL,0,21,NULL),(2,NULL,4,22,NULL),
            (3,NULL,5,31,39),(4,NULL,0,41,NULL);
        """)
    let before = try Data(contentsOf: catalog)
    page.execute()
    try wait()
    guard try Data(contentsOf: edit) == edited, try Data(contentsOf: master) == jpeg,
          ["Conflict", "Virtual", "Target"].allSatisfy({ fm.fileExists(atPath: source.path + "/" + $0 + ".JPG") }),
          fm.fileExists(atPath: target.path + "/Safe.JPG"), try Data(contentsOf: catalog) == before,
          page.notice.contains("插件"), page.notice.contains("歧义"), page.notice.contains("目标"),
          !page.notice.contains("Safe.JPG")
    else { print("FAIL · 无插件时只移动未登记组 · " + page.notice); exit(1) }
    print("PASS · 主照片、虚拟副本孤立引用、重复主照片和目标引用都保留，安全组继续")

    guard let batch = page.history.first else { throw fault("缺少路径整理历史") }
    try update("""
        INSERT INTO AgLibraryFile VALUES (5,2,'Safe.JPG');
        INSERT INTO Adobe_images VALUES (5,NULL,2,51,NULL);
        """)
    let newEdit = Data("after pause".utf8)
    try newEdit.write(to: edit)
    let saved = try Data(contentsOf: catalog)
    let archived = base.appendingPathComponent("saved.lrcat")
    try fm.moveItem(at: catalog, to: archived)
    try fm.copyItem(at: other, to: catalog)
    page = PathPreview(client)
    page.resume(batch)
    try wait()
    expect(page.notice.contains("替换") && fm.fileExists(atPath: source.path + "/Conflict.JPG"),
           "续跑不得信任同一路径下替换的目录")
    try fm.moveItem(at: catalog, to: base.appendingPathComponent("empty.lrcat"))
    try fm.moveItem(at: archived, to: catalog)
    page.resume(batch)
    try wait()
    guard try Data(contentsOf: edit) == newEdit, page.notice.contains("歧义") else {
        throw fault("重开任务核对目录时须保留后续修图")
    }
    page.undo(batch)
    try wait()
    guard fm.fileExists(atPath: target.path + "/Safe.JPG"), !fm.fileExists(atPath: source.path + "/Safe.JPG"),
          page.notice.contains(target.path + "/Safe.JPG · Lightroom 已登记"), try Data(contentsOf: catalog) == saved,
          page.history.first?.canUndo == true else {
        print("FAIL · 撤销须提示后来登记的主照片 · " + page.notice); exit(1)
    }
    print("PASS · 更换同名目录后不能续跑，恢复后保留修图及后来登记的主照片")

    // Commit an external catalog change as soon as the renamed photo
    // appears, while the application is verifying the full group.
    let late = source.appendingPathComponent("Late.JPG")
    let moved = target.appendingPathComponent("Late.JPG")
    try (jpeg + Data("new".utf8)).write(to: late)
    try Data(repeating: 7, count: 16 * 1024 * 1024).write(to: source.appendingPathComponent("Late.acr"))
    try scan()
    page.clearSelection()
    guard let item = page.items.first(where: { $0.id == late.path }) else { throw fault("缺少并发整理样本") }
    page.set(item, selected: true)
    page.execute()
    let deadline = Date().addingTimeInterval(10)
    while page.running && !fm.fileExists(atPath: moved.path) && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.001))
    }
    guard fm.fileExists(atPath: moved.path) else { throw fault("未到达目标路径 · " + page.notice) }
    try update("""
        INSERT INTO AgLibraryFile VALUES (6,2,'Late.JPG');
        INSERT INTO Adobe_images VALUES (6,NULL,4,61,NULL);
        """)
    try wait()
    expect(page.history.first?.canUndo == false && page.history.first?.canResume == true &&
           page.notice.contains("Lightroom") && fm.fileExists(atPath: moved.path),
           "移动后目录引用发生变化，不能报告整理成功或擅自回滚")
    print("PASS · 移动中新增引用时保留现状并标记待核对")
}
