import AppKit

// Compile with Sources/*.swift except the application entry point. Run only
// with a private, disposable HOME, CFFIXED_USER_HOME and TMPDIR.
let environment = ProcessInfo.processInfo.environment
guard let path = environment["CFFIXED_USER_HOME"], environment["HOME"] == path,
      path.hasPrefix("/private/tmp/"), [support, cacheBase].allSatisfy({ url in
          url.path.hasPrefix(path + "/") || url.path.hasPrefix(String(path.dropFirst(8)) + "/")
      }), let tmp = environment["TMPDIR"],
      tmp.hasPrefix("/private/tmp/") else { throw fault("请使用独立临时目录") }

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
app.appearance = NSAppearance(named: .darkAqua)
// macOS canonicalizes /private/tmp to the /tmp symlink. Analysis correctly
// rejects both the alias and links. A separate scratch folder under the
// OS temporary directory allows a real two-frame photography check.
let scratch = environment["LUMA_MAC_QA_FIXTURES"] ?? tmp
guard scratch == tmp || (scratch.hasPrefix("/private/var/folders/") && scratch.hasSuffix("/T/luma26-macstudio-qa"))
else { throw fault("请使用隔离的测试样片目录") }
let location = dir(scratch).appendingPathComponent(UUID().uuidString).appendingPathComponent("秋日外景")
try fm.createDirectory(at: location.appendingPathComponent("260507"), withIntermediateDirectories: true)
let base = scratch == tmp ? location : location.standardizedFileURL
let day = base.appendingPathComponent("260507")
for (i, file) in ["A.JPG", "B.JPG"].enumerated() {
    let test = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 180, pixelsHigh: 120, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: test)
    box(R(x: 0, y: 0, width: 180, height: 120), NSColor(rgb: i == 0 ? 0x425f71 : 0x813544))
    box(R(x: 0, y: 0, width: 180, height: 40), NSColor(rgb: 0x213640))
    box(R(x: 107, y: 53, width: 38, height: 38), NSColor(rgb: 0xffdfac), 19)
    NSGraphicsContext.restoreGraphicsState()
    let jpeg = CGImageDestinationCreateWithURL(day.appendingPathComponent(file) as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(jpeg, test.cgImage!, [kCGImagePropertyExifDictionary: [
        kCGImagePropertyExifDateTimeOriginal: "2026:05:07 09:10:0\(i)"
    ]] as CFDictionary)
    precondition(CGImageDestinationFinalize(jpeg))
}
let db = try Ratings(dir(tmp).appendingPathComponent(UUID().uuidString).appendingPathComponent("ratings.sqlite"))
let shots = assemble([["260507", "A.JPG", "B.JPG"]], root: base.path).map { $0.identified(nil) }
try db.index(shots, receipts: [:])
let browser = Browser(db)
browser.root = base.path
browser.pipe.source = base.path
browser.library = shots
browser.byDate = ["260507": shots]
browser.dates = ["260507"]
browser.online = true
browser.status = "测试图片"
browser.auto = false
browser.infoOpen = false
browser.recount()
browser.rebuild()
let window = NSWindow(contentRect: R(x: 0, y: 0, width: 1010, height: 640),
                      styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
window.contentView = browser
window.makeFirstResponder(browser)

func key(_ code: UInt16, _ text: String) {
    browser.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
        isARepeat: false, keyCode: code)!)
}

func render(_ name: String) throws {
    RunLoop.main.run(until: Date().addingTimeInterval(0.18))
    browser.layoutSubtreeIfNeeded()
    let image = browser.bitmapImageRepForCachingDisplay(in: browser.bounds)!
    browser.cacheDisplay(in: browser.bounds, to: image)
    precondition(!window.isVisible && app.modalWindow == nil)
    try image.representation(using: .png, properties: [:])!.write(to: dir(tmp).appendingPathComponent(name + ".png"))
}

try render("pick")
browser.search()
browser.searchField.stringValue = "四星以上，背景枫叶"
window.makeFirstResponder(browser)
key(124, "")
try render("search")
precondition(browser.current?.main == "B.JPG" && browser.inspectorMode == .search)
precondition(browser.searchField.stringValue == "四星以上，背景枫叶")
precondition(browser.media.width >= browser.bounds.width * 0.5)
precondition(browser.searchFrame.width >= 192, "窄窗口展开搜索时应保留可输入的查询宽度")
let searchDraft = browser.searchSession
do {
    guard let searchDraft else { throw fault("搜索栏应保留检索草稿") }
    let edited = PhotoSearch(include: [.stars(4, nil)], exclude: [.filename("副本")])
    searchDraft.draft = SearchDraft(edited)
    precondition(!searchDraft.enabled)
    searchDraft.openSemanticSettings()
    precondition(browser.workspace?.title == "离线语义搜索" && browser.searchField.isHidden)
    try render("studio-search-settings")
    // This disposable configuration is paused and has no model or runtime.
    try browser.semantic.configure(SemanticSettings(runtime: dir(tmp), paused: true))
    key(53, "")
    precondition(browser.searchSession === searchDraft && browser.workspace == nil && !browser.searchField.isHidden)
    guard searchDraft.enabled else { throw fault("返回搜索栏后应能使用语义选项") }
    searchDraft.useCurrent()
    precondition(searchDraft.reference != nil)
    try render("studio-search-options")
    browser.semanticPanel()
    try browser.semantic.configure(nil)
    key(53, "")
    precondition(!searchDraft.enabled && searchDraft.reference == nil && !searchDraft.pending)
    precondition((try? searchDraft.draft.search()) == edited && browser.searchField.stringValue == "四星以上，背景枫叶")
    searchDraft.draft = SearchDraft(PhotoSearch())
    print("PASS · 语义设置变化后原位刷新搜索选项，保留已编辑条件和查询原文")
}

func awaitWorkspace(_ ready: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(3)
    while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    guard ready() else { throw fault("工作区未能及时完成操作") }
}

func loadedPreferences() throws -> PreferenceSession {
    browser.showPreferencesReport()
    guard let preferences = browser.workspace?.tool as? PreferenceSession else { throw fault("应在主窗口查看摄影偏好统计") }
    try awaitWorkspace { preferences.report != nil }
    return preferences
}
let preferences = try loadedPreferences()
try render("studio-preferences")
guard let group = preferences.report?.groups.first, group.representative != nil else {
    throw fault("统计结果应包含一组可查看的照片")
}
preferences.show(group)
try render("studio-preference-originals")
key(53, "")
precondition(preferences.detail == nil && browser.workspace?.tool === preferences)
key(53, "")
precondition(browser.workspace == nil && browser.current?.main == "B.JPG")
precondition(browser.searchSession === searchDraft && browser.searchField.stringValue == "四星以上，背景枫叶")
let jumping = try loadedPreferences()
guard let selectedGroup = jumping.report?.groups.first, let firstPhoto = selectedGroup.representative else {
    throw fault("无法跳转至代表图")
}
jumping.show(selectedGroup)
jumping.open(firstPhoto)
precondition(browser.workspace == nil && browser.current?.main == "A.JPG" && !browser.grid)
precondition(browser.searchSession === searchDraft && browser.searchField.stringValue == "四星以上，背景枫叶")
key(124, "")
print("PASS · 摄影偏好统计可查看代表图，Esc 逐层返回并保留搜索草稿")

func loadedReferences() throws -> PoseReferenceSession {
    browser.showPoseReferences()
    guard let references = browser.workspace?.tool as? PoseReferenceSession else { throw fault("应在主窗口查看姿势参考库") }
    try awaitWorkspace { !references.busy }
    return references
}
let references = try loadedReferences()
try render("studio-references-empty")
precondition(references.rows?.isEmpty == true && browser.searchField.isHidden && browser.current?.main == "B.JPG")
key(36, "")
precondition(references.busy, "回车应按当前条件重新检索")
key(53, "")
precondition(browser.workspace == nil && !browser.searchField.isHidden && browser.current?.main == "B.JPG")
precondition(browser.searchSession === searchDraft && browser.searchField.stringValue == "四星以上，背景枫叶")
precondition(!references.busy && references.rows == nil, "退出参考库须停止未完成的检索")
print("PASS · 姿势参考库从主窗口返回并停止旧检索")

browser.compareDetails()
guard let comparison = browser.workspace?.tool as? DetailSession else { throw fault("应在主窗口锁图对比") }
precondition(comparison.locked == 1 && comparison.index == 0 && browser.searchField.isHidden)
key(124, "")
precondition(comparison.index == 0 && browser.current?.main == "B.JPG", "应跳过锁定图")
key(6, "z")
precondition(comparison.pair.zoom == 1)
key(6, "z")
try render("studio-compare")
key(53, "")
precondition(browser.workspace == nil && browser.current?.main == "B.JPG" && !browser.searchField.isHidden)
browser.compareDetails()
key(36, "")
precondition(browser.workspace == nil && browser.current?.main == "A.JPG")
comparison.open()
precondition(browser.searchSession === searchDraft && browser.searchField.stringValue == "四星以上，背景枫叶")
key(124, "")
print("PASS · 双图对比不替换搜索草稿，锁图、原大与返回快捷键生效")

let frame = db.annotationFrame(shots[0])!
let subject = try db.saveProfile(ModelProfile(cn: "青禾"))
func record(_ shot: Shot) throws -> PeopleEdit {
    try db.savePerson(Occurrence(frame: db.annotationFrame(shot)!, box: [0.55,0.2,0.9,0.9], role: .primary,
                                 model: subject.id.uuidString, look: "秋日", session: "公园"), on: shot)
}
let right = try record(shots[0])
_ = try record(shots[1])

func loadedSets() throws -> PhotoSetSession {
    guard let sets = browser.workspace?.tool as? PhotoSetSession else { throw fault("套图应在主窗口打开") }
    let ready = Date().addingTimeInterval(2)
    while sets.groups == nil && sets.issue.isEmpty && Date() < ready { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    guard sets.groups != nil else { throw fault("套图未加载 " + sets.issue) }
    return sets
}
let order = browser.list.map(\.cacheID)
browser.switchMode(true)
let initialScroll = (browser.gridY, browser.stripX)
browser.showPhotoSets()
let sets = try loadedSets()
precondition(sets.groups?.count == 1 && sets.groups?.first?.photos.map(\.cacheID) == order)
precondition(sets.groups?.first?.cover.main == "A.JPG" && sets.groups?.first?.isFaceSuggestion == false)
try render("studio-sets")
key(36, "")
precondition(browser.grid && browser.workspace == nil && browser.list.map(\.cacheID) == order)
try render("studio-members")
key(53, "")
precondition(browser.workspace?.tool === sets && sets.coverIndex == 0)
key(53, "")
precondition(browser.grid && browser.workspace == nil && browser.current?.main == "B.JPG")
precondition(initialScroll == (browser.gridY, browser.stripX) && browser.list.map(\.cacheID) == order)
precondition(browser.searchSession === searchDraft && browser.searchField.stringValue == "四星以上，背景枫叶")
browser.showPhotoSets()
let blocked = try loadedSets()
browser.localAIExcluded = [shots[0].folder]
blocked.activate(0)
precondition(blocked.groups == nil && !blocked.issue.isEmpty && browser.current?.main == "B.JPG")
key(53, "")
browser.showPhotoSets()
let denied = try loadedSets()
precondition(denied.groups?.first?.photos.map(\.cacheID) == order && browser.list.count == 2)
key(53, "")
browser.localAIExcluded = []
browser.showPhotoSets()
let folded = try loadedSets()
browser.batchEdit()
guard let allRows = browser.workspace?.tool as? BatchSession else { throw fault("套图切换批量修改失败") }
precondition(allRows.rows.count == 2, "只读封面不能成为批量修改目标")
folded.activate(0)
precondition(browser.workspace?.tool === allRows)
key(53, "")
browser.showPhotoSets()
let choosing = try loadedSets()
choosing.activate(0)
key(36, "")
precondition(!browser.grid && browser.workspace == nil && browser.current?.main == "A.JPG" && browser.list.count == 2)
try render("studio-set-single")
key(53, "")
key(53, "")
key(53, "")
browser.searchField.stringValue = ""
searchDraft?.draft = SearchDraft(PhotoSearch(include: [.filename("B.JPG")]))
searchDraft?.parse(applyNow: true, grouped: true)
let filtered = try loadedSets()
precondition(filtered.groups?.first?.photos.map(\.cacheID) == order && browser.list.count == 1)
filtered.activate(0)
precondition(browser.workspace == nil && browser.grid && browser.list.map(\.cacheID) == order)
browser.setFilter(.five)
precondition(browser.list.isEmpty)
try render("studio-set-empty")
browser.setFilter(.all)
precondition(browser.list.map(\.cacheID) == order)
key(53, "")
key(53, "")
precondition(browser.list.map(\.main) == ["B.JPG"])
browser.searchField.stringValue = "四星以上，背景枫叶"
searchDraft?.draft = SearchDraft(PhotoSearch())
browser.applySearch(PhotoSearch())
key(124, "")
print("PASS · 从搜索与 AI 排除下的人工套图直达标准选片，Esc 逐层返回并恢复普通范围与搜索草稿")
let left = try db.savePerson(Occurrence(frame: frame, box: [0.05,0.2,0.4,0.9], role: .secondary), on: shots[0])
let photoIndex = try SemanticIndex(directory: db.directory)
for shot in shots where scratch != tmp {
    try photoIndex.analyzePoses(shot, access: browser.currentAnalysisAccess(), photography: false,
                                detect: { _ in [] }, authorized: { true })
}
if scratch != tmp {
    // A synthetic standing subject inside the right-hand box on A.JPG.
    var pose = PoseDetection(joints: ["nose": PosePoint(x: 0.725, y: 0.26, confidence: 1)], aspect: 1.5)
    for (side, sign) in [("left", 1.0), ("right", -1.0)] {
        for (joint, offset, y) in [("Shoulder", 0.07, 0.34), ("Elbow", 0.09, 0.45), ("Wrist", 0.10, 0.55),
                                   ("Hip", 0.04, 0.56), ("Knee", 0.04, 0.70), ("Ankle", 0.04, 0.84)] {
            pose.joints[side + joint] = PosePoint(x: 0.725 + sign * offset, y: y, confidence: 1)
        }
    }
    try photoIndex.analyzePoses(shots[0], access: browser.currentAnalysisAccess(),
                                detect: { _ in [pose] }, authorized: { true })
    try db.set(shots[0], 5)
    let library = try loadedReferences()
    library.query.tag = "站姿"
    key(36, "")
    try awaitWorkspace { !library.busy }
    guard let row = library.rows?.first, row.id == right.id else { throw fault("未检索到右侧主体 " + library.notice) }
    try render("studio-references")
    if let page = Bundle.main.url(forResource: "pose", withExtension: "html", subdirectory: "Pose") {
        var demo: PosePhotoBridge?
        library.prepareDemo(row.id) { demo = $0 }
        try awaitWorkspace { !library.busy }
        guard let demo, demo.handlerName == "poseDemo" else { throw fault("未能独立演示 " + library.notice) }
        demo.install(page: page) {}
        var allowed: Bool?
        demo.checkOutput { allowed = $0 }
        try awaitWorkspace { allowed != nil }
        precondition(allowed == true && browser.current?.main == "B.JPG" && browser.workspace?.tool === library)
        browser.localAIExcluded = [shots[0].folder]
        demo.checkOutput { allowed = $0 }
        precondition(allowed == false)
        demo.stop()
        browser.localAIExcluded = []
        print("PASS · 独立演示不切换图库照片，导出前核验授权，排除后拒绝输出")
    }
    library.open(row.id)
    precondition(browser.workspace == nil && browser.current?.main == "A.JPG" && browser.searchSession === searchDraft)
    try db.set(shots[0], 0)
    key(124, "")
    print("PASS · 姿势参考库按主体过滤，查看原片保留搜索草稿")
}
searchDraft?.openPhotography()
guard let study = browser.workspace?.tool as? PhotographySession else { throw fault("摄影搜索应在主窗口打开") }
let oldSearch = study.flag
study.query.mode = .light
study.query.mode = .composition
precondition(oldSearch.value && !study.flag.value)
let ranked = Date().addingTimeInterval(2)
while study.result == nil && study.issue.isEmpty && Date() < ranked { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
if scratch == tmp {
    precondition(!study.issue.isEmpty && study.result == nil)
    try render("studio-photography-empty")
    key(53, "")
    key(123, "")
} else {
    guard study.result?.hits.first?.shot.main == "A.JPG" else { throw fault("两张照片应可比较构图 " + study.issue) }
    try render("studio-photography")
    key(36, "")
    print("PASS · 构图检索返回另一张合成图，回车查看原片")
}
precondition(study.flag.value && browser.workspace == nil && browser.current?.main == "A.JPG")
precondition(browser.searchSession === searchDraft && browser.searchField.stringValue == "四星以上，背景枫叶")
browser.showPhotographySearch()
guard let leaving = browser.workspace?.tool as? PhotographySession else { throw fault("无法再次进入摄影搜索") }
browser.localAIExcluded = [shots[0].folder]
leaving.checkAccess()
precondition(leaving.flag.value && leaving.result == nil && !leaving.issue.isEmpty)
browser.localAIExcluded = []
key(53, "")
precondition(leaving.flag.value && browser.workspace == nil)
key(124, "")
print("PASS · 摄影搜索仅比较当前结果，换条件和退出会停止旧检索")
key(53, "")
precondition(browser.inspectorMode == nil && window.firstResponder === browser)
print("PASS · 搜索与翻片共用主窗口，Esc 回到选片")
let poseTask = StopFlag()
browser.photoPoseTask = poseTask
key(123, "")
precondition(poseTask.value && browser.photoPoseTask == nil && browser.current?.main == "A.JPG")
try render("pick")
print("PASS · 切换照片时停止上一张的白模识别")

browser.showCollections()
guard let organizer = browser.organizer else { throw fault("应在右栏整理当前照片") }
try organizer.change("favorite", present: true)
try organizer.change("tag:试选", present: true)
try render("organize")
precondition(organizer.selected == ["favorite", "tag:试选"])
key(124, "")
precondition(organizer.selected.isEmpty)
try organizer.change("album:样片", present: true)
precondition(db.collections(shots[0]) == ["favorite", "tag:试选"] && db.collections(shots[1]) == ["album:样片"])
key(123, "")
precondition(organizer.selected == ["favorite", "tag:试选"])
organizer.name = "暂存标签"
organizer.editBatch()
guard let batch = browser.workspace?.tool as? BatchSession else { throw fault("应在当前工作区批量修改") }
batch.stars = 4
batch.mode = .append
batch.tags = "外景"
batch.preview()
precondition(batch.selected.count == 2)
batch.skipped.insert(shots[1].id)
batch.tags = "秋季, 外景"
precondition(batch.selected.isEmpty && (try? batch.apply()) == nil, "修改输入后必须重新预览")
batch.preview()
precondition(batch.selected.count == 1)
try render("studio-batch")
try batch.apply()
precondition(browser.workspace == nil && browser.organizer === organizer && organizer.name == "暂存标签")
precondition(db.value(shots[0]) == 4 && db.value(shots[1]) == 0)
precondition(organizer.selected == ["favorite", "tag:试选", "tag:秋季", "tag:外景"])
browser.undo()
precondition(db.value(shots[0]) == 0 && organizer.selected == ["favorite", "tag:试选"])
precondition((try? batch.apply()) == nil, "关闭旧工作区后不得写入")
browser.batchEdit()
guard let staleBatch = browser.workspace?.tool as? BatchSession else { throw fault("无法再次批量编辑") }
staleBatch.stars = 3
staleBatch.preview()
browser.list = [shots[0]]
precondition((try? staleBatch.apply()) == nil && db.value(shots[0]) == 0)
browser.list = shots
key(53, "")
print("PASS · 批量预览后可排除单张，改条件或范围后拒绝写入，保留草稿并整批撤销")
key(53, "")
precondition((try? organizer.change("tag:过期操作", present: true)) == nil)
print("PASS · 收藏、标签与相册仅更新当前照片，关闭后拒绝过期操作")

browser.showPeople(shots[0])
guard let first = browser.peopleEditor else { throw fault("请在选片画面标注") }
precondition(first.prior == right && first.people.map(\.id) == [left.id, right.id])
first.colors.iris = "蓝"
first.choose(left)
precondition(first.colors.iris == "")
first.colors.hair = "银"
first.pendingPose = "持剑"
key(124, "")
precondition(browser.peopleEditor?.shot.main == "B.JPG" && browser.peopleEditor?.colors.hair == "")
precondition((try? first.savePerson()) == nil)
key(123, "")
guard let returned = browser.peopleEditor else { throw fault("应恢复草稿") }
precondition(returned.prior == left && returned.colors.hair == "银" && returned.pendingPose == "持剑")
try returned.savePerson()
returned.choose(right)
precondition(returned.colors.iris == "蓝" && returned.colors.hair == "")
let edits = try db.people(on: shots[0])
precondition(edits.first { $0.id == left.id }?.person?.colors?.hair == ["银"])
precondition(edits.first { $0.id == right.id }?.person?.colors == nil)
try render("people")
print("PASS · 换片后恢复逐人颜色与姿势草稿，过期操作不能写入")

#if LUMA_PREVIEW
browser.closeInspector()
browser.root = shots[0].path(shots[0].main)
browser.load(true, checkShared: false)
let end = Date().addingTimeInterval(3)
while browser.scanning != nil && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
precondition(browser.list.count == 1 && browser.current?.cacheID == shots[0].cacheID)
browser.localAIExcluded = [shots[0].folder]
try render("single")
let event = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 932, y: 611), modifierFlags: [],
                               timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                               clickCount: 1, pressure: 1)!
browser.mouseDown(with: event)
precondition(!browser.convertingPose && browser.notice.contains("排除"))
print("PASS · 试用版只读取选定文件，照片转白模遵守 AI 排除")
#endif

browser.notice = ""
browser.showPeople(shots[0])
guard let drawing = browser.peopleEditor else { throw fault("缺少人物栏") }
drawing.choose(nil)
try render("draw-ready")
let ready = Date().addingTimeInterval(2)
while drawing.verifiedImage == nil && Date() < ready { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
guard let verified = drawing.verifiedImage else { throw fault("已核验样图应能直接框选") }
let photograph = pictureFrame(verified, browser.media.insetBy(dx: 14, dy: 12))
func pointer(_ kind: NSEvent.EventType, x: CGFloat, y: CGFloat) -> NSEvent {
    let point = NSPoint(x: photograph.minX + photograph.width * x, y: photograph.minY + photograph.height * y)
    return NSEvent.mouseEvent(with: kind, location: browser.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                              windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
}
browser.mouseDown(with: pointer(.leftMouseDown, x: 0.8, y: 0.9))
browser.mouseDragged(with: pointer(.leftMouseDragged, x: 0.2, y: 0.1))
browser.mouseUp(with: pointer(.leftMouseUp, x: 0.2, y: 0.1))
precondition(drawing.draft.box.count == 4)
for (actual, expected) in zip(drawing.draft.box, [0.2,0.1,0.8,0.9]) { precondition(abs(actual - expected) < 0.003) }
drawing.toggleSwatch("粉", for: \.clothing)
precondition(drawing.colors.clothing == "粉", "新人物要能在第一次保存前选色")
drawing.colors.iris = "蓝、蓝"
precondition((try? drawing.savePerson()) == nil && (try? db.people(on: shots[0]).count) == 2,
             "颜色无效不能留下半条人物记录")
drawing.colors.iris = ""
try render("draw-subject")
try drawing.savePerson()
let created = drawing.prior!
let events = try db.peopleSQL("SELECT payload FROM people_event WHERE entity=? AND pending=1 ORDER BY seq", [created.id.uuidString])
precondition(events.count == 2 && events.first?.person?.colors == nil && created.base == events.first?.version)
precondition(created.person?.colors?.subject == created.id && created.person?.colors?.clothing == ["粉"])
drawing.toggleSwatch(nil, for: \.clothing)
print("PASS · 首次框选配色一次保存，出错整笔回滚，同步按框、颜色顺序提交")
precondition((try? db.people(on: shots[0]).count) == 3)
print("PASS · 主图反向拖框会按核验后的画面归一化并保存")

drawing.toggleSwatch("银", for: \.hair)
drawing.toggleSwatch("白", for: \.hair)
drawing.toggleSwatch("蓝", for: \.iris)
precondition(drawing.colors.hair == "银、白" && drawing.colors.iris == "蓝")
drawing.toggleSwatch("银", for: \.hair)
drawing.toggleSwatch(nil, for: \.iris)
precondition(drawing.colors.hair == "白" && drawing.colors.iris.isEmpty)
drawing.toggleSwatch("金", for: \.iris)
drawing.toggleSwatch("黑", for: \.clothing)
try drawing.savePerson()
precondition((try? db.people(on: shots[0]).first { $0.id == drawing.prior?.id }?.person?.colors?.iris) == ["金"])
print("PASS · 三项色板独立多选、取消与清空，人工色名写到指定主体")

window.setContentSize(NSSize(width: 1280, height: 820))
try render("studio-people")
try drawing.editScene(.pitch(.level))
try drawing.editScene(.background("枫叶", true))
try drawing.editScene(.background(" 竹林 ", true))
precondition(browser.peopleEditor === drawing && drawing.scene.backgrounds == ["枫叶", "竹林"])
precondition(drawing.scene.pitch == .level && SceneMarks(db, on: shots[1]).backgrounds.isEmpty)
try render("studio-background")
try drawing.editScene(.background("竹林", false))
precondition(drawing.scene.backgrounds == ["枫叶"])
browser.undo()
precondition(browser.peopleEditor === drawing && drawing.scene.backgrounds == ["枫叶", "竹林"])
browser.notice = ""

browser.infoScroll = 0
key(34, "i")
try render("studio-info")
precondition(browser.showInfo)
precondition((try? drawing.editScene(.clearBackgrounds)) == nil)
precondition(SceneMarks(db, on: shots[0]).backgrounds == ["枫叶", "竹林"])
print("PASS · 人物栏直接修改机位、背景，支持撤销且拒绝过期操作")
key(34, "i")
precondition(!browser.showInfo)
key(46, "m")
precondition(browser.inspectorMode == .people && browser.current?.main == "A.JPG")
browser.toggleTasks()
try render("studio-tasks")
precondition(browser.inspectorMode == .tasks && browser.current?.main == "A.JPG")
key(53, "")
precondition(browser.peopleEditor?.shot.main == "A.JPG" && window.firstResponder === browser)
print("PASS · 主窗口快捷切换信息、人物和任务，Esc 返回原人物栏")

browser.closeInspector()
browser.library = shots
browser.byDate = ["260507": shots]
browser.dates = ["260507"]
browser.recount()
browser.rebuild()
browser.showSavedViews()
guard let albums = browser.albums else { throw fault("应在右侧打开智能相册") }
key(124, "")
guard let bookmark = albums.current else { throw fault("续选位置应跟随翻片") }
precondition(bookmark.photo == db.identity(shots[1]))
try render("studio-albums")
try albums.store(bookmark, sharePoseTerms: false)
let records = try db.savedViews()
precondition(records.first?.photo == db.identity(shots[1]))
precondition(browser.inspectorMode == nil && browser.current?.main == "B.JPG")
print("PASS · 智能相册与续选在主界面操作，保存的是当前照片身份")

browser.applySearch(PhotoSearch(include: [.filename("B.JPG")]))
browser.showSessions()
precondition(browser.workspace != nil && app.modalWindow == nil)
try render("studio-sessions")
browser.showPeople(shots[0], selected: right.id)
precondition(browser.workspace == nil && browser.peopleEditor?.prior?.id == right.id)
precondition(browser.current?.cacheID == shots[0].cacheID)
browser.showFaces()
key(53, "")
precondition(browser.workspace == nil && browser.inspectorMode == .people)
browser.showReviewQueue()
key(53, "")
precondition(browser.workspace == nil && browser.inspectorMode == .people)
print("PASS · 从工作区进入筛选范围外的指定人物，返回后仍有选片位置")

browser.showCharacters()
try render("studio-catalog")
precondition(browser.workspace?.title == "角色资料库" && app.modalWindow == nil)
key(53, "")
precondition(browser.peopleEditor?.prior?.id == right.id)
print("PASS · 角色资料库使用原窗口，返回后保留人物")
