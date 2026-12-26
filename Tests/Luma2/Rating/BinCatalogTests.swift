import AppKit
import SQLite3

func testBinCatalog(_ base: URL, jpeg: Data) throws {
    let folder = base.appendingPathComponent("非日期目录")
    let bin = base.appendingPathComponent("Recycle")
    let bridge = base.appendingPathComponent("Bridge")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let catalog = base.appendingPathComponent("Test.lrcat")
    func sql(_ query: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(catalog.path, &db) == SQLITE_OK,
              sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK else { throw fault("临时目录创建失败") }
    }
    try sql("""
        CREATE TABLE AgLibraryRootFolder(id_local,absolutePath);
        CREATE TABLE AgLibraryFolder(id_local,rootFolder,pathFromRoot);
        CREATE TABLE AgLibraryFile(id_local,folder,idx_filename);
        CREATE TABLE Adobe_images(rootFile,captureTime,rating,id_local,masterImage);
        INSERT INTO AgLibraryRootFolder VALUES (1,'\(base.path)/');
        INSERT INTO AgLibraryFolder VALUES (1,1,'非日期目录/');
        INSERT INTO AgLibraryFile VALUES (1,1,'A.ARW'),(2,1,'B.JPG'),(3,1,'D.JPG');
        INSERT INTO Adobe_images VALUES (1,NULL,4,11,NULL),(1,NULL,5,12,11),(2,NULL,0,13,NULL),
          (3,NULL,2,14,NULL),(3,NULL,1,15,NULL);
        """)
    func recycle(_ names: [String]) throws -> BinEntry {
        let members = try names.map { name -> BinMember in
            let url = folder.appendingPathComponent(name)
            try jpeg.write(to: url)
            return try BinMember(original: url, stamp: FileStamp.read(url), digest: streamHash(url))
        }
        let entry = BinEntry(members: members, retained: [])
        try entry.store(in: bin)
        return entry
    }
    let a = try recycle(["A.ARW","A.JPG","A.xmp"])
    let b = try recycle(["B.JPG"])
    let c = try recycle(["C.JPG"])
    let d = try recycle(["D.JPG"])
    let sync = BinCatalog(catalog: catalog, directory: bin, bridge: bridge)
    let pick = try sync.pick([a,b,c,d,a])!
    expect(pick.rows.map(\.image) == [11,13] && pick.rows.map(\.rating) == [4,0], "准确匹配主照片，排除虚拟副本、重复和未登记记录")
    expect(try sync.reconcile().count == 1, "首次移除批次只发送一次")
    try jpeg.write(to: b.members[0].original)
    expect(try sync.pick([b]) == nil, "同名路径已占用不能选中")
    expect((try? b.restore(in: bin)) == nil, "恢复不得覆盖文件")
    try sql("DELETE FROM Adobe_images WHERE id_local=11")
    try a.restore(in: bin)
    try c.restore(in: bin)
    let fresh = BinCatalog(catalog: catalog, directory: bin, bridge: bridge)
    let restored = try fresh.reconcile().filter(\.returning)
    expect(restored.count == 1 && restored.first?.rows == [pick.rows[0]], "只恢复成功且曾在目录中的主照片，保留原星级")
    expect(try fresh.reconcile().count == 2, "重复启动不能重复导入")
    let other = BinCatalog(catalog: base.appendingPathComponent("Other.lrcat"), directory: bin, bridge: bridge)
    expect(try other.reconcile().isEmpty, "不能将任务转交其他目录")
    try Data("ERROR\t待重试".utf8).write(to: restored[0].reply)
    _ = try fresh.reconcile(retry: true)
    expect(!fm.fileExists(atPath: restored[0].reply.path), "重试只重置失败回执")
    print("PASS · 旧回收批量匹配 LrC 主照片，恢复后沿用原目录与星级，排除同名替换及未登记照片")
}
