import AppKit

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
        return PeopleDirectoryPage(version: current, total: choices.count, rows: Array(choices.dropFirst(offset).prefix(1)))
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
let reader = PeoplePortraits(access: AnalysisAccess(folders: []))
let excluded = PeoplePortraits(access: AnalysisAccess(folders: [shot.folder]))
var complete = false
Task {
    let preview = bitmap.makeImage()
    let picture = await reader.image(topLeft, preview: preview, file: nil)
    let reused = await reader.image(topLeft, preview: nil, file: nil)
    let forbidden = await excluded.image(topLeft, preview: preview, file: nil)
    precondition(forbidden == nil && picture != nil && picture === reused)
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
