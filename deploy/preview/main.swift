import Foundation

func expect(_ condition: Bool, _ message: String) {
    if !condition {
        fputs("FAIL \(message)\n", stderr)
        exit(1)
    }
    print("PASS", message)
}

guard let path = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
      home.resolvingSymlinksInPath() == URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath() else {
    fputs("Run via deploy/preview/test.sh with a fresh temporary home.\n", stderr)
    exit(1)
}
expect(support.path == home.path + "/Library/Application Support/LumaSpec26Preview", "独立试用评分库目录")
expect(cacheBase.path == home.path + "/Library/Caches/local.sakura.LumaSpec26Preview", "独立预览缓存")
let other = TestPreferences()
var draft = LibrarySettings(other)
draft.exclusions = [path + "/Private"]
draft.saveExclusions(other)
expect(LibrarySettings(other).exclusions == draft.exclusions && LibrarySettings().exclusions.isEmpty,
       "试用版排除规则与其他配置分开")
expect(importRoot("/tmp/old-location").deletingLastPathComponent().path == support.path,
       "从不恢复旧导入目录或用户的图片目录")
expect(LibrarySettings().source == Bundle.main.resourceURL!.appendingPathComponent("Demo", isDirectory:true).path,
       "首次及每次启动只打开随包示例")

let fixture = home.appendingPathComponent("2026-12-20", isDirectory: true)
let receiver = home.appendingPathComponent("receiver", isDirectory: true)
try fm.createDirectory(at: fixture, withIntermediateDirectories: false)
try fm.createDirectory(at: receiver, withIntermediateDirectories: false)
let image = fixture.appendingPathComponent("fixture.jpg")
try Data("preview-only".utf8).write(to: image)
let shot = assemble(try scan(fixture.path, progress: { _ in }, cancelled: { false }), root: fixture.path)[0].identified(nil)
let db = try Ratings(support.appendingPathComponent("ratings.sqlite"))
try db.index([shot], receipts: [:])
_ = try db.set(shot, 4)
expect(db.value(shot) == 4, "可为手动打开的照片评分")
func denied(_ message: String, _ operation: () throws -> Void) {
    do {
        try operation()
        expect(false, message)
    } catch {
        expect(error.localizedDescription.contains("试用"), message)
    }
}
denied("只读来源不能执行拷贝") {
    _ = try transfer(shot, 4, root: fixture.path, destination: receiver)
}
let deletion = try BinEntry.deletion([shot], expected: [:])
denied("不能将原片移入回收站") {
    try deletion.store(in: home.appendingPathComponent("recycle"))
}
expect(try Data(contentsOf: image) == Data("preview-only".utf8), "原片内容不变")
let catalog = fixture.appendingPathComponent("fixture.lrcat")
try Data("preview-only".utf8).write(to: catalog)
denied("不得读取 Lightroom 目录") {
    _ = try LocalIndex.catalogInfo(catalog)
}
expect(Lightroom.active == nil && Lightroom.selectedCatalog() == nil, "不探测 Lightroom 或插件")
denied("不向 Lightroom 写任务") {
    _ = try Lightroom.enqueue([ImportItem(shot: shot, folder: fixture, rating: 4)], catalog: catalog, in: receiver)
}
expect(try fm.contentsOfDirectory(atPath: receiver.path).isEmpty, "传输和 Lightroom 均未生成文件")

var local = LibrarySettings()
let demoDatabase = local.ratingsURL
local.source = fixture.path
expect(local.ratingsURL.deletingLastPathComponent() != demoDatabase.deletingLastPathComponent(),
       "个人来源与共享示例分开保存评分、模特档案和相册")
let localDB = try Ratings(local.ratingsURL)
try localDB.index([shot], receipts: [:])
expect(localDB.value(shot) == 0, "同图在个人来源不沿用示例评分")
_ = try localDB.set(shot, 2)
expect(db.value(shot) == 4, "个人评分不会更新可共享记录")

var missing = assemble([["", "unmounted.jpg"]], root: fixture.path)[0]
missing.evidence = shot.evidence
missing.sharedDigests = [missing.main: shot.evidence!.digest]
let view = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false, connected: true,
                       filter: .all, search: PhotoSearch())
expect(view.run([shot, missing], keep: nil, flag: StopFlag())?.counts.offline == 1,
       "共享索引保留未缓存照片并显示为离线")
