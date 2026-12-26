import AppKit
import SwiftUI

#if !LUMA_TESTING
#error("Use Tests/build-isolated.sh with isolated preferences and credentials")
#endif

let env = ProcessInfo.processInfo.environment
guard let home = env["HOME"], home == env["CFFIXED_USER_HOME"], home.hasPrefix("/private/tmp/"),
      let sandbox = env["TMPDIR"], sandbox.hasPrefix("/private/tmp/") else { throw fault("请使用隔离目录") }
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let folder = dir(sandbox).appendingPathComponent(UUID().uuidString)
try fm.createDirectory(at: folder, withIntermediateDirectories: true)
let view = Browser(try Ratings(folder.appendingPathComponent("ratings.sqlite")))
view.root = folder.path
view.online = true
view.infoOpen = false
let photos = assemble([["260101","A.jpg","B.jpg","C.jpg"]], root: folder.path)
try testFaceGrouping(photos)
view.library = photos
view.recount()
view.rebuild()
precondition(view.list.count == 3)

let first = PeopleFace(id: "A1", frame: "frame A", box: [0.4,0.3,0.6,0.5], shot: photos.first)
let person = PeopleGroup(id: "first", name: "蓝", count: 2, cover: first)
let hits = PeopleMatches(cacheIDs: Set(photos.prefix(2).map(\.cacheID)), total: 3, represented: 2)
let filter = PeopleFilter(source: .nas, version: "a", selection: PeopleSelection(groups: [person]), matches: hits)
view.applyPeople(filter, search: PhotoSearch(exclude: [.filename("A.jpg")]))
precondition(view.list.map(\.main) == ["B.jpg"], "人脸结果与严格条件取交集，缺失画面不代选")
precondition(view.query.contains("蓝") && view.searchSummary.contains("1 张未载入"))
view.invalidatePeople()
precondition(view.list.isEmpty && !view.query.isEmpty, "授权失效保留可清除的筛选，不得静默放宽")
view.applySearch(PhotoSearch())
precondition(view.list.count == 3 && view.query.isEmpty)
print("PASS · 人脸与图库组合、失效及清除")

// Simulate a one-row first page and a second page. A name query is always
// against the entire directory, and resolving uses selected IDs in click order.
final class Directory: PeopleDirectory {
    var groups: [PeopleGroup]
    var current = "a"
    var mergeResult: (version: String, groups: [PeopleGroup])?
    var writes = 0
    var pageSize = 1
    func currentGroupIfPresent(_ prior: PeopleGroup, version: String, flag: StopFlag) throws -> PeopleGroup? {
        groups.first { $0.id == prior.id }
    }
    init(_ first: PeopleGroup, extra: [PeopleGroup] = []) {
        groups = [first, PeopleGroup(id: "second", name: "绿", count: 1, cover: first.cover)] + extra
    }
    func ignored(q: String, offset: Int, limit: Int, version: String?, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        throw fault("意外查询已忽略的人脸")
    }
    func list(q: String, offset: Int, limit: Int, version: String?, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        precondition(!Thread.isMainThread && (version == nil || version == current))
        let choices = groups.filter { q.isEmpty || $0.name.contains(q) }
        return PeopleDirectoryPage(version: current, total: choices.count, rows: Array(choices.dropFirst(offset).prefix(min(limit, pageSize))))
    }
    func similar(group: String, q: String, offset: Int, limit: Int, version: String,
                 flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        precondition(!Thread.isMainThread && version == current)
        let choices = groups.reversed().filter { $0.id != group && (q.isEmpty || $0.name.contains(q)) }
        return PeopleDirectoryPage(version: current, total: choices.count, rows: Array(choices.dropFirst(offset).prefix(1)))
    }
    func members(group: String, offset: Int, limit: Int, version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleFace> {
        guard let row = groups.first(where: { $0.id == group }) else { throw PeopleDirectoryError.changed }
        return PeopleDirectoryPage(version: current, total: row.count, rows: [row.cover])
    }
    func search(groups: [String], mode: PeopleMode, version: String, flag: StopFlag) throws -> PeopleMatches {
        precondition(!Thread.isMainThread && groups == ["first", "second"] && mode == .any && version == "a")
        return hits
    }
    func change(_ edit: PeopleChange, version: String, flag: StopFlag) throws -> (version: String, group: String) {
        writes += 1
        precondition(!Thread.isMainThread && version == current)
        if case let .merge(ids) = edit {
            if let mergeResult {
                precondition(ids == ["first", "second"])
                current = mergeResult.version
                groups = mergeResult.groups
                return (current, ids[0])
            }
            precondition(ids == ["first", "third", "second"])
            if writes == 1 { throw PeopleDirectoryError.conflict }
            let target = groups[0]
            groups = [PeopleGroup(id: target.id, name: target.name, count: 4, cover: target.cover)]
            current = "b"
            return (current, target.id)
        }
        throw PeopleDirectoryError.changed
    }
}
let directory = Directory(person)
let session = PeopleSession(view) { source, library, flag, _ in
    precondition(!Thread.isMainThread && library.photos.count == 3 && source == .local)
    return directory
}
func settle(_ target: PeopleSession = session) {
    let deadline = Date().addingTimeInterval(4)
    while target.busy && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(!target.busy)
}
// Exercise the real scroll view with all pages already resident and no photo I/O.
// Opt in to timing only on an otherwise idle Mac, outside the default test suite.
if let count = env["LUMA_WALL_BENCH"].flatMap(Int.init), count >= 160 {
    let rows = (2..<count).map { PeopleGroup(id: "p\($0)", name: "", count: $0, cover: first) }
    let source = Directory(person, extra: rows)
    source.pageSize = 48
    let paged = PeopleSession(view, managing: true) { _, _, _, _ in source }
    paged.start()
    settle(paged)
    while paged.groups.count < count { paged.more(); settle(paged) }
    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1500, height: 854),
                         styleMask: [.borderless], backing: .buffered, defer: false)
    let host = NSHostingView(rootView: PeopleManager(session: paged).frame(width: 1500, height: 854))
    panel.contentView = host
    host.layoutSubtreeIfNeeded()
    func scroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > 800 { return scroll }
        return view.subviews.lazy.compactMap { scroll(in: $0) }.first
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.35))
    guard let grid = scroll(in: host), let doc = grid.documentView else {
        throw fault("缺少人物墙")
    }
    let end = doc.frame.height - grid.contentView.bounds.height
    var elapsed = [Double]()
    let steps = max(12, Int(end / 48))
    for i in Array(1...steps) + Array((0..<steps).reversed()) {
        let start = CACurrentMediaTime()
        grid.contentView.scroll(to: NSPoint(x: 0, y: end * CGFloat(i) / CGFloat(steps)))
        grid.reflectScrolledClipView(grid.contentView)
        host.layoutSubtreeIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        elapsed.append((CACurrentMediaTime() - start) * 1000)
    }
    elapsed.sort()
    let p95 = elapsed[elapsed.count * 95 / 100]
    print("WALL groups=\(count) steps=\(elapsed.count) median=\(elapsed[elapsed.count/2])ms p95=\(p95)ms max=\(elapsed.last!)ms over16ms=\(elapsed.filter { $0 > 16.7 }.count)")
    exit(p95 < 16.7 ? 0 : 1)
}

view.applySearch(PhotoSearch(include: [.filename("A")]))
session.start()
settle()
precondition(session.groups.count == 1 && session.total == 2)
session.toggle(session.groups[0])
session.more()
settle()
precondition(session.groups.count == 2)
session.query = "绿"
settle()
precondition(session.groups.map(\.id) == ["second"])
session.toggle(session.groups[0])
session.mode = .any
var resolved: PeopleFilter?
session.resolve { resolved = $0 }
settle()
precondition(resolved?.selection.groups.map(\.name) == ["蓝","绿"] && resolved?.matches?.represented == 2)
session.beginMerge()
settle()
precondition(session.mergeDraft?.target == nil && session.mergeDraft?.groups.first?.id == "first")
session.more()
settle()
precondition(session.mergeDraft?.groups.count == 2)
session.chooseKeeper(person)
settle()
precondition(session.mergeDraft?.target?.id == "first" && session.mergeDraft?.groups.map(\.id) == ["second"])
session.toggleMerge(session.mergeDraft!.groups[0])
session.mergeQuery = "无匹配"
settle()
precondition(session.mergeDraft?.total == 0 && session.mergeDraft?.selected.map(\.id) == ["second"])
session.cancelMerge()
precondition(session.mergeDraft == nil && session.query == "绿" && session.groups.map(\.id) == ["second"])
precondition(session.selection.groups.map(\.id) == ["first","second"] && session.mode == .any && directory.writes == 0)
print("PASS · 合并草稿独立，取消恢复原查询、列表、多人选择与匹配模式")
session.rename(session.groups[0], "蓝绿")
settle()
precondition(session.groups.isEmpty && session.selection.groups.isEmpty && !session.issue.isEmpty && session.blocked)
session.reload()
settle()
precondition(directory.writes == 1, "过期写入禁止重放")
print("PASS · 全库人物分页、跨页多选、联合筛选、过期拒绝")

let wallDirectory = Directory(person)
let wall = PeopleSession(view, managing: true) { _, _, _, _ in wallDirectory }
wall.start()
settle(wall)
wall.nextPage()
wall.nextPage()
precondition(wall.paging && !wall.busy)
wall.open(person)
settle(wall)
precondition(wall.detail?.id == person.id && wall.members.count == 1 && !wall.paging)
wall.back()
wall.nextPage()
let pageDeadline = Date().addingTimeInterval(4)
while wall.paging && Date() < pageDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
precondition(wall.groups.count == 2 && !wall.paging)
wall.reload()
precondition(wall.groups.count == 2)
settle(wall)
precondition(wall.groups.first?.id == person.id && wall.total == 2)
print("PASS · 自动翻页合并重复请求、允许直接进入详情，刷新期间保留头像墙")

do {
    let source = Directory(person)
    let waiting = PeopleSession(view, managing: true) { _, _, _, _ in source }
    view.sharedSync = StopFlag()
    waiting.start()
    precondition(!waiting.progress.isEmpty && waiting.issue.isEmpty)
    view.sharedSync = nil
    waiting.resumeAfterSync()
    settle(waiting)
    precondition(waiting.groups.count == 1)
    view.sharedSync = StopFlag()
    waiting.nextPage()
    waiting.nextPage()
    precondition(!waiting.progress.isEmpty && waiting.groups.count == 1)
    waiting.open(person)
    precondition(waiting.detail?.id == person.id && !waiting.progress.isEmpty && waiting.issue.isEmpty)
    view.sharedSync = nil
    waiting.resumeAfterSync()
    settle(waiting)
    precondition(waiting.groups.count == 1 && waiting.members.count == 1 && waiting.progress.isEmpty)
    waiting.back()
    view.sharedSync = StopFlag()
    waiting.nextPage()
    view.sharedSync = nil
    waiting.resumeAfterSync()
    let deadline = Date().addingTimeInterval(4)
    while waiting.paging && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(waiting.groups.count == 2 && waiting.issue.isEmpty && source.writes == 0)
    print("PASS · 核对共享图库时提示等待，三点可取代待翻页请求，核对后继续加载")
}

do {
    let rows = (0..<130).map { PeopleGroup(id: "p\($0)", name: "", count: 1, cover: first) }
    let source = Directory(person, extra: rows)
    source.pageSize = 48
    let paged = PeopleSession(view, managing: true) { _, _, _, _ in source }
    paged.start()
    settle(paged)
    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 460),
                         styleMask: [.borderless], backing: .buffered, defer: false)
    let host = NSHostingView(rootView: PeopleManager(session: paged).frame(width: 900, height: 460))
    panel.contentView = host
    host.layoutSubtreeIfNeeded()
    func scroll(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, (scroll.documentView?.frame.height ?? 0) > 500 { return scroll }
        return view.subviews.lazy.compactMap { scroll(in: $0) }.first
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.35))
    guard let grid = scroll(in: host), let doc = grid.documentView, paged.groups.count == 48
    else { throw fault("首屏已有足够头像时不应继续翻页") }
    grid.contentView.scroll(to: NSPoint(x: 0, y: doc.frame.height - grid.contentView.bounds.height))
    grid.reflectScrolledClipView(grid.contentView)
    let before = grid.documentVisibleRect.origin.y
    RunLoop.main.run(until: Date().addingTimeInterval(0.65))
    guard paged.groups.count == 96 && !paged.paging else {
        throw fault("到达底部应自动追加一页，得到 \(paged.groups.count) 组")
    }
    guard before > 0, abs(grid.documentVisibleRect.origin.y - before) < 1 else {
        throw fault("追加头像后滚动偏移从 \(before) 变成 \(grid.documentVisibleRect.origin.y)")
    }
    grid.contentView.scroll(to: NSPoint(x: 0, y: doc.frame.height - grid.contentView.bounds.height - 23))
    grid.reflectScrolledClipView(grid.contentView)
    let nearEnd = grid.documentVisibleRect.origin.y
    RunLoop.main.run(until: Date().addingTimeInterval(0.65))
    guard paged.groups.count == 132, abs(grid.documentVisibleRect.origin.y - nearEnd) < 1 else {
        throw fault("末页追加或页脚移除改变了滚动位置")
    }
    guard doc is PeopleWallDocument, doc.subviews.count < 70 else { throw fault("只应维护可见行和相邻行") }
    grid.contentView.scroll(to: NSPoint(x: 0, y: doc.frame.height - grid.contentView.bounds.height))
    grid.reflectScrolledClipView(grid.contentView)
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    let bottom = grid.documentVisibleRect.minY
    let dots = doc.subviews.flatMap(\.subviews).compactMap { $0 as? NSButton }.filter { $0.toolTip == "整理人脸" }
    guard let last = dots.max(by: { lhs, rhs in
        let a = lhs.convert(lhs.bounds, to: doc), b = rhs.convert(rhs.bounds, to: doc)
        return a.minY == b.minY ? a.minX < b.minX : a.minY < b.minY
    }), last.image != nil else { throw fault("复用后的末组应有三点入口") }
    last.performClick(nil)
    settle(paged)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    guard paged.detail?.id == paged.groups.last?.id, paged.selection.groups.isEmpty else {
        throw fault("点击复用后的三点应打开对应的末组，不能选中头像")
    }
    paged.back()
    RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    guard scroll(in: host) === grid, abs(grid.documentVisibleRect.minY - bottom) < 1 else {
        throw fault("从人物详情返回应恢复人物墙末页原位")
    }
    print("PASS · 复用后的三点仍打开末组，返回保留滚动位置")
    let retained = Set(doc.subviews.map(ObjectIdentifier.init))
    grid.contentView.scroll(to: .zero)
    grid.reflectScrolledClipView(grid.contentView)
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    guard retained.intersection(doc.subviews.map(ObjectIdentifier.init)).count > 20 else { throw fault("跨屏滚动应复用已经创建的头像控件") }
    print("PASS · 人物墙首屏不连翻，追加中间页和末页均保持滚动偏移，跨屏复用控件")
}

let third = PeopleGroup(id: "third", name: "白", count: 1, cover: first)
let mergeDirectory = Directory(person, extra: [third])
let manager = PeopleSession(view) { _, _, _, _ in mergeDirectory }
manager.start()
settle(manager)
manager.toggle(manager.groups[0])
manager.more()
settle(manager)
manager.toggle(manager.groups[1])
manager.mode = .any
manager.open(person)
settle(manager)
manager.check(first)
manager.beginMerge(person)
settle(manager)
manager.cancelMerge()
precondition(manager.detail?.id == person.id && manager.checked == [first.id] && manager.members.count == 1)
manager.beginMerge(person)
settle(manager)
precondition(manager.mergeDraft?.groups.map(\.id) == ["third"] && manager.mergeDraft?.total == 2)
manager.toggleMerge(third)
manager.more()
settle(manager)
precondition(manager.mergeDraft?.groups.map(\.id) == ["third", "second"])
manager.mergeQuery = "  绿 "
settle(manager)
manager.toggleMerge(manager.mergeDraft!.groups[0])
precondition(manager.mergeDraft?.selected.map(\.id) == ["third", "second"])
manager.merge()
settle(manager)
precondition(mergeDirectory.writes == 1 && manager.mergeDraft?.selected.count == 2 && !manager.issue.isEmpty)
manager.merge()
settle(manager)
precondition(manager.mergeDraft == nil && manager.detail == nil && manager.total == 1 && manager.groups[0].count == 4)
precondition(manager.groups.first?.cover.id == first.id && manager.groups.first?.name == "蓝" && mergeDirectory.writes == 2)
precondition(manager.selection.groups.map(\.id) == ["first"] && manager.selection.groups.first?.count == 4 && manager.mode == .any)
print("PASS · 详情保留组、按相似度翻页、跨查询多选、冲突保留选择与成功后刷新")

// A merge may advance the NAS listing past newly indexed faces, including
// a member of an unrelated group used in the active photo filter.
for advanced in [false, true] {
    let nas = Directory(person, extra: [third])
    nas.current = "4.old"
    let merged = PeopleGroup(id: person.id, name: person.name, count: 3, cover: person.cover)
    let unchanged = PeopleGroup(id: third.id, name: third.name, count: advanced ? 2 : 1, cover: third.cover)
    nas.mergeResult = (advanced ? "5.new" : "4.new", [merged, unchanged])
    let previous = PeopleFilter(source: .nas, version: nas.current, selection: PeopleSelection(groups: [third]), matches: hits)
    view.applyPeople(previous, search: PhotoSearch())
    let review = PeopleSession(view) { source, _, _, _ in
        precondition(source == .nas)
        return nas
    }
    review.start()
    settle(review)
    review.beginMerge(person, including: [nas.groups[1]])
    settle(review)
    review.merge()
    settle(review)
    precondition(nas.writes == 1 && review.groups.first?.count == 3)
    if advanced {
        precondition(review.selection.groups.isEmpty && review.blocked && view.peopleFilter?.matches == nil && view.list.isEmpty,
                     "NAS 合并跨过新入库的人脸，旧选择与筛选不能沿用新版本")
    } else {
        precondition(review.selection.groups.map(\.id) == [third.id] && view.peopleFilter?.version == "4.new"
                     && view.peopleFilter?.matches?.cacheIDs == hits.cacheIDs)
    }
}
view.applySearch(PhotoSearch())
print("PASS · NAS 合并后只在同一批人脸内保留无关筛选")

let extras = (1...11).map { PeopleGroup(id: "extra\($0)", name: "", count: 1, cover: first) }
let many = Directory(person, extra: extras)
let limit = PeopleSession(view) { _, _, _, _ in many }
limit.start()
settle(limit)
limit.beginMerge(person)
settle(limit)
for _ in 1..<12 { limit.more(); settle(limit) }
for group in limit.mergeDraft!.groups { limit.toggleMerge(group) }
precondition(limit.mergeDraft?.selected.count == 11 && limit.issue.contains("12"))
limit.mergeQuery = "绿"
limit.cancelMerge()
precondition(limit.mergeDraft == nil && !limit.busy && many.writes == 0)
print("PASS · 含保留组最多合并 12 组，取消同时终止待搜索请求")

let bitmap = CGContext(data: nil, width: 200, height: 140, bitsPerComponent: 8, bytesPerRow: 0,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
bitmap.setFillColor(NSColor.red.cgColor)
bitmap.fill(CGRect(x: 0, y: 0, width: 200, height: 140))
bitmap.setFillColor(NSColor.blue.cgColor)
bitmap.fill(CGRect(x: 0, y: 70, width: 100, height: 70))
var shot = photos[0]
shot.evidence = PhotoEvidence(digest: "proof", stamp: nil, changeSeconds: 0, changeNanos: 0)
let topLeft = PeopleFace(id: "top", frame: "proof", box: [0,0,0.2,0.3], shot: shot)
let portraitCache = PeopleCache()
let reader = PeoplePortraits(access: AnalysisAccess(folders: []), cache: portraitCache.portraits)
let excluded = PeoplePortraits(access: AnalysisAccess(folders: [shot.folder]), cache: portraitCache.portraits)
final class PortraitPeer: LibraryDevice {
    let serviceID = "fixture"
    var calls = 0
    var jpeg = Data()
    var right = 0.21
    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        precondition(operation == "faces.portraits" && payload["members"] as? [String] == ["top"])
        calls += 1
        return ["state":"ok", "tiles":["top":["frame":"proof", "box":[0.0,0.0,right,0.3], "jpeg":jpeg.base64EncodedString()]]]
    }
}
var complete = false
Task {
    let preview = bitmap.makeImage()
    try! fm.createDirectory(at: OfflineThumbnails.directory, withIntermediateDirectories: true)
    let tileURL = OfflineThumbnails.file(topLeft.frame)
    try! NSBitmapImageRep(cgImage: preview!).representation(using: .jpeg, properties: [:])!.write(to: tileURL)
    let tiled = await reader.image(topLeft, preview: nil, file: nil)
    precondition(tiled == nil && reader.cached(topLeft) == nil)
    let picture = await reader.image(topLeft, preview: preview, file: nil)
    precondition(picture?.width == 384 && picture?.height == 384)
    try! fm.removeItem(at: tileURL)
    let reused = await reader.image(topLeft, preview: nil, file: nil)
    let forbidden = await excluded.image(topLeft, preview: preview, file: nil)
    precondition(forbidden == nil && picture != nil && picture === reused)
    portraitCache.clear()
    let reopened = PeoplePortraits(access: AnalysisAccess(folders: []), cache: portraitCache.portraits)
    precondition(reopened.cached(topLeft) === picture && excluded.cached(topLeft) == nil)
    // Drain writes, then lose the entire in-memory cache and all image
    // sources. A new group pointing to the same face should still render.
    try! PeoplePortraitCache.clearDisk(frames: [])
    let cold = PeoplePortraits(access: AnalysisAccess(folders: []))
    let afterMerge = PeopleFace(id: "new-group-cover", frame: topLeft.frame, box: topLeft.box, shot: shot)
    let restored = await cold.stored(afterMerge)
    let hidden = await excluded.stored(afterMerge)
    precondition(restored?.width == 384 && restored?.height == 384 && hidden == nil)
    precondition(try! fm.contentsOfDirectory(atPath: PreviewBudget.covers.path).count == 1)
    precondition(NSBitmapImageRep(cgImage: restored!).colorAt(x: 192, y: 192)!.blueComponent > 0.95)
    print("PASS · 无原图和离线缩略图，重建缓存后仍复用合并前的唯一 384px 封面，排除权限有效")
    let movedBox = PeopleFace(id: "top", frame: "proof", box: [0.5,0.6,0.8,0.8], shot: shot)
    let miss = await cold.stored(movedBox)
    precondition(reopened.cached(movedBox) == nil && miss == nil && movedBox.portraitURL != topLeft.portraitURL)
    let changed = await reopened.image(movedBox, preview: preview, file: nil)
    precondition(changed != nil && changed !== picture && reopened.cached(movedBox) === changed)
    let changedCrop = NSBitmapImageRep(cgImage: changed!)
    precondition(changedCrop.colorAt(x: 192, y: 192)!.redComponent > 0.95)
    print("PASS · 同帧改封面后独立缓存新的裁剪像素")
    try! PeoplePortraitCache.clearDisk(frames: [])
    try! Data("broken".utf8).write(to: movedBox.portraitURL, options: .atomic)
    let repair = PeoplePortraits(access: AnalysisAccess(folders: []))
    let broken = await repair.stored(movedBox)
    precondition(broken == nil)
    _ = await repair.image(movedBox, preview: preview, file: nil)
    try! PeoplePortraitCache.clearDisk(frames: ["another-frame"])
    let repaired = await PeoplePortraits(access: AnalysisAccess(folders: [])).stored(movedBox)
    precondition(repaired?.width == 384 && NSBitmapImageRep(cgImage: repaired!).colorAt(x: 192, y: 192)!.redComponent > 0.95)
    try! PeoplePortraitCache.clearDisk(frames: [topLeft.frame])
    precondition(!fm.fileExists(atPath: movedBox.portraitURL.path) && !fm.fileExists(atPath: topLeft.portraitURL.path))
    print("PASS · 损坏封面自动重建，按画面清理时删除所有旧框")
    let old = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    try! compressPreview(old.makeImage()!, 0.92)!.write(to: topLeft.portraitURL)
    let peer = PortraitPeer()
    peer.jpeg = compressPreview(picture!, 0.94)!
    let online = PeoplePortraits(access: AnalysisAccess(folders: []), remote: .init(device: peer, token: "t", inventory: "i"))
    let noSource = PeoplePortraits(access: AnalysisAccess(folders: []), remote: .init(device: peer, token: "t", inventory: "i"))
    let pendingCover = await noSource.image(topLeft, preview: preview, file: nil, fetchRemote: false)
    precondition(pendingCover == nil, "正在生成的 NAS 封面不能在 Mac 上现场裁图")
    let legacy = await online.stored(topLeft)
    precondition(legacy == nil)
    await online.fetch([topLeft])
    precondition(online.cached(topLeft) == nil, "不同人脸框不得写入同一个缓存")
    peer.right = 0.2.nextUp
    await online.fetch([topLeft])
    await online.fetch([topLeft])
    try! PeoplePortraitCache.clearDisk(frames: [])
    precondition(peer.calls == 2 && online.cached(topLeft)?.width == 384)
    precondition(try! Data(contentsOf: topLeft.portraitURL) == peer.jpeg)
    precondition(try! fm.contentsOfDirectory(atPath: PreviewBudget.covers.path).count == 1)
    try! PeoplePortraitCache.clearDisk(frames: [topLeft.frame])
    print("PASS · 旧封面原位更新，NAS 高清裁图不二次压缩，重复显示不再请求")
    portraitCache.clear(revoke: true)
    let revoked = await reader.image(topLeft, preview: preview, file: nil)
    precondition(revoked == nil)
    let freshReader = PeoplePortraits(access: AnalysisAccess(folders: []), cache: portraitCache.portraits)
    precondition(freshReader.cached(topLeft) == nil)
    let result = NSBitmapImageRep(cgImage: picture!)
    let center = result.colorAt(x: result.pixelsWide / 2, y: result.pixelsHigh / 2)!
    precondition(result.pixelsWide == result.pixelsHigh && center.blueComponent > 0.95)
    complete = true
}
let deadline = Date().addingTimeInterval(3)
while !complete && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
precondition(complete)
print("PASS · 边角头像裁剪方向、缓存命中与共享排除")

let window = NSWindow(contentRect: R(x: 0, y: 0, width: 1010, height: 640),
                      styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
window.contentView = view
view.search()
guard let search = view.searchSession else { throw fault("未打开主搜索") }
view.searchField.stringValue = "逆光"
view.showPeopleDirectory()
precondition(view.workspace?.tool === search.people && view.searchField.isHidden)
view.closeWorkspace()
precondition(view.searchSession === search && view.searchField.stringValue == "逆光")
view.closeInspector()
view.applyPeople(filter, search: PhotoSearch())
view.localAIExcluded = [photos[0].folder]
precondition(view.list.isEmpty && !view.query.isEmpty, "权限变化必须使人物筛选失效")
precondition(!window.isVisible && app.modalWindow == nil)
print("PASS · 全部人物沿用搜索草稿，退出恢复搜索与图库，授权变化中止旧筛选")

try testLocalPeople(in: dir(env["LUMA_PEOPLE_MEDIA"]!))
try runNASPeopleTests()
