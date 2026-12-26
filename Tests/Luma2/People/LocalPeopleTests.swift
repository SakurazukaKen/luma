import AppKit
import Combine

#if !LUMA_TESTING
#error("Use Tests/build-isolated.sh with isolated preferences and credentials")
#endif

func testLocalPeople(in folder: URL) throws {
    let root = folder.appendingPathComponent("LocalPeople")
    let db = try Ratings(root.appendingPathComponent("ratings.sqlite"))
    let index = try SemanticIndex(directory: root)
    let flag = StopFlag(), access = AnalysisAccess(folders: [root.appendingPathComponent("excluded").path])
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let jpeg = image.representation(using: .jpeg, properties: [:])!
    func photo(_ label: String, _ subfolder: String = "local") throws -> Shot {
        let shot = assemble([[subfolder, label + ".jpg"]], root: root.path)[0]
        try fm.createDirectory(at: dir(shot.folder), withIntermediateDirectories: true)
        try (jpeg + Data(label.utf8)).write(to: file(shot.path(shot.main)))
        return shot.identified(nil)
    }
    func face(_ coordinate: Int, right: Bool = false) -> FaceDetection {
        var v = [Float](repeating: 0, count: 512)
        v[coordinate] = 1
        return FaceDetection(box: right ? [0.6,0.1,0.8,0.4] : [0.1,0.1,0.3,0.4],
                             eyes: [], confidence: 0.63, vector: v)
    }
    func detect(_ shot: Shot, _ faces: [FaceDetection]) throws {
        try index.analyzeFaces(shot, access: access, detect: { _ in faces }, authorized: { true })
    }
    let pair = try photo("pair"), one = try photo("one"), other = try photo("other")
    let copy = try photo("pair", "copy"), hidden = try photo("pair", "excluded")
    try detect(pair, [face(0), face(1, right: true)])
    try detect(one, [face(0)])
    try detect(other, [face(2)])
    var photos = [hidden, one, pair, copy, other]
    func open() throws -> PeopleDirectory {
        try LocalPeople(library: PeopleLibrary(url: db.url, root: root.path, checkpoint: nil, photos: photos,
            corrections: db.identities.corrections, access: access, exclusions: []), flag: flag)
    }
    let directory = try open()
    let first = try directory.list(q: "", offset: 0, limit: 1, version: nil, flag: flag)
    let rest = try directory.list(q: "", offset: 1, limit: 80, version: first.version, flag: flag)
    precondition(first.total == 3 && first.rows.map(\.count) == [2] && rest.rows.map(\.count) == [1, 1])
    let group = first.rows[0].id, partner = rest.rows.first { $0.cover.frame == pair.frameVersion }!.id
    let both = try directory.search(groups: [group, partner], mode: .all, version: first.version, flag: flag)
    let any = try directory.search(groups: [group, partner], mode: .any, version: first.version, flag: flag)
    precondition(both.total == 1 && both.represented == 1 && both.cacheIDs == [pair.cacheID, copy.cacheID])
    precondition(any.total == 2 && any.cacheIDs == [pair.cacheID, copy.cacheID, one.cacheID])
    print("PASS · 本机全库低置信度人脸、单例、分页、同框或任一与逐副本排除")

    let second = try open()
    let all = try directory.members(group: group, offset: 0, limit: 80, version: first.version, flag: flag)
    let star = all.rows.first { $0.frame == one.frameVersion }!
    let rename = try directory.change(.rename(group: group, name: "  Ava  "), version: first.version, flag: flag)
    precondition(rename.group == group && rename.version != first.version)
    do {
        _ = try second.change(.rename(group: group, name: "stale"), version: first.version, flag: flag)
        preconditionFailure("不能重放旧写入")
    } catch PeopleDirectoryError.changed {}
    let cover = try directory.change(.cover(group: group, member: star.id), version: rename.version, flag: flag)
    do {
        _ = try directory.change(.merge(groups: [group, partner]), version: cover.version, flag: flag)
        preconditionFailure("不能将同框两人合并")
    } catch {}
    let pairMember = all.rows.first { $0.id != star.id }!
    let split = try directory.change(.split(group: group, members: [pairMember.id]), version: cover.version, flag: flag)
    let extra = try photo("extra")
    try detect(extra, [face(3)])
    photos = [extra] + photos.reversed()
    let again = try open()
    let names = try again.list(q: "av", offset: 0, limit: 80, version: nil, flag: flag)
    precondition(names.total == 1 && names.rows.first?.name == "Ava" && names.rows.first?.id == group)
    precondition(names.rows.first?.cover.id == star.id && names.rows.first?.count == 1)
    let splitMembers = try again.members(group: split.group, offset: 0, limit: 1, version: names.version, flag: flag)
    precondition(splitMembers.rows.map(\.id) == [pairMember.id])
    let named = try again.change(.rename(group: split.group, name: "小蓝"), version: names.version, flag: flag)
    let merged = try again.change(.merge(groups: [group, split.group]), version: named.version, flag: flag)
    let restoredDirectory = try open()
    let alias = try restoredDirectory.list(q: "小蓝", offset: 0, limit: 80, version: nil, flag: flag)
    guard alias.rows.map(\.name) == ["Ava"] else { throw fault("重开后旧名应找到保留组") }
    let redirected = try restoredDirectory.search(groups: [split.group], mode: .all, version: alias.version, flag: flag)
    precondition(redirected.total == 2)
    do {
        _ = try restoredDirectory.search(groups: [split.group, group], mode: .all, version: alias.version, flag: flag)
        preconditionFailure("同框条件折叠时不得放宽查询")
    } catch PeopleDirectoryError.changed {}
    let final = try open().list(q: "Ava", offset: 0, limit: 1, version: merged.version, flag: flag)
    precondition(final.rows.first?.count == 2 && final.rows.first?.cover.id == star.id)
    print("PASS · 封面、改名、拆分及合并可恢复，保留同框约束并拒绝跨窗口过期写入")

    let searchClient = Browser(db)
    searchClient.root = root.path
    searchClient.online = true
    searchClient.library = [pair, copy, one, other]
    searchClient.unified = true
    searchClient.recount()
    searchClient.folderPath = copy.folder
    searchClient.rebuild()
    searchClient.search()
    let editor = searchClient.searchSession!
    let picker = editor.people
    picker.start()
    settle(picker)
    let ava = picker.groups.first { $0.id == group }!
    let companion = picker.groups.first { $0.id == partner }!
    picker.toggle(ava)
    picker.toggle(companion)
    guard searchClient.list.map(\.stem) == ["pair"], searchClient.query.isEmpty else { throw fault("编辑头像不得提交搜索") }
    func submitPeople(_ names: Set<String>) throws {
        editor.parse(applyNow: true)
        settle(picker)
        guard !searchClient.searching, Set(searchClient.list.map(\.stem)) == names,
              searchClient.list.count == names.count, searchClient.folderPath.isEmpty else {
            throw fault("人物组合搜索应命中 \(names)，实际 \(searchClient.list.map(\.stem))，\(picker.issue)")
        }
        searchClient.search()
    }
    try submitPeople(["pair"])
    picker.mode = .any
    try submitPeople(["pair", "one"])
    picker.toggle(companion)
    guard editor.tags.contains(where: { $0.title.hasPrefix("排除") }) else { throw fault("第二次点击头像应排除") }
    try submitPeople(["one"])
    picker.toggle(ava)
    try submitPeople(["other"])
    picker.toggle(ava)
    try submitPeople(["one", "other"])
    picker.toggle(companion)
    try submitPeople(["one", "other", "pair"])
    guard !editor.changed, picker.mode == .all else { throw fault("移除全部头像后再次选人应默认同框且无待提交条件") }
    print("PASS · 头像包含、排除和取消，草稿不提交，跨目录同框、任意与纯排除")

    let duo = try photo("duo"), againTogether = try photo("duo2", "trip")
    let a = try photo("portrait-a"), b = try photo("portrait-b"), c = try photo("portrait-c")
    for shot in [duo, againTogether] { try detect(shot, [face(422), face(423, right: true)]) }
    try detect(a, [face(422)])
    try detect(b, [face(423)])
    try detect(c, [face(424)])
    func client() throws -> Browser {
        let app = Browser(try Ratings(db.url))
        app.root = root.path
        app.online = true
        app.unified = true
        app.library = [a, b, c, duo, againTogether]
        app.recount()
        app.rebuild()
        return app
    }
    var viewer = try client()
    func manageFaces() -> PeopleSession {
        viewer.showFaceManagement()
        let manage = viewer.workspace!.tool as! PeopleSession
        settle(manage)
        return manage
    }
    var manage = manageFaces()
    func name(_ shot: Shot, _ value: String) {
        manage.rename(manage.groups.first { $0.frames.contains(shot.frameVersion!) }!, value)
        settle(manage)
    }
    name(a, "云")
    name(b, "风")
    name(c, "雨")
    do {
        viewer.closeWorkspace()
        viewer.search()
        let picker = viewer.searchSession!.people
        picker.start()
        settle(picker)
        picker.toggle(picker.groups.first { $0.name == "云" }!)
        var counts = [Int]()
        let rows = picker.$groups.dropFirst().sink { counts.append($0.count) }
        defer { rows.cancel() }
        manage = manageFaces()
        name(a, "青云")
        let limit = Date().addingTimeInterval(3)
        while picker.selection.groups.first?.name != "青云" && Date() < limit {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard counts == [3], picker.selection.groups.first?.name == "青云", viewer.peopleFilter == nil else {
            throw fault("人脸管理改名不应清空另一个找人草稿或保留原名 · \(counts)")
        }
        picker.clearSelection()
        name(a, "云")
        while !picker.groups.contains(where: { $0.name == "云" }) && Date() < limit {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        print("PASS · 人脸管理改名原地更新找人草稿")
    }
    do {
        let searching = try client()
        searching.search()
        let draft = searching.searchSession!.people
        draft.start()
        settle(draft)
        draft.toggle(draft.groups.first { $0.name == "风" }!)
        searching.searchSession!.parse(applyNow: true)
        settle(draft)
        searching.search()
        draft.toggle(draft.groups.first { $0.name == "雨" }!)
        draft.mode = .any
        var changes = [Int]()
        let rows = draft.$groups.dropFirst().sink { changes.append($0.count) }
        defer { rows.cancel() }
        name(b, "东风")
        searching.localFacesChanged()
        func waitFor(_ condition: () -> Bool) {
            let limit = Date().addingTimeInterval(3)
            while !condition() && Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        waitFor { searching.query.contains("东风") }
        guard searching.query.contains("东风"), changes == [3], draft.selection.groups.map(\.name) == ["东风", "雨"],
              draft.mode == .any, searching.list.count == 3 else {
            throw fault("离线索引更新应保留命中和未提交人物 · \(changes) · " + draft.issue)
        }
        name(b, "风")
        draft.query = "风"
        searching.localFacesChanged()
        waitFor { draft.selection.groups.first?.name == "风" }
        guard draft.issue.isEmpty, draft.groups.map(\.name) == ["风"], draft.selection.groups.map(\.name) == ["风", "雨"],
              searching.list.count == 3, !searching.query.contains("东风") else {
            throw fault("本机一次性通知与找人输入重叠，须接续最新名称和已提交命中 · " + draft.issue)
        }
        print("PASS · 本机改名保留未提交条件，已提交命中与名称同步更新")
    }
    viewer.closeWorkspace()
    viewer.search()
    let selection = viewer.searchSession!.people
    selection.start()
    settle(selection)
    for who in ["云","风"] { selection.toggle(selection.groups.first { $0.name == who }!) }
    viewer.searchSession!.parse(applyNow: true)
    settle(selection)
    viewer.showSavedViews()
    guard let albums = viewer.albums, var value = albums.current else { throw fault("无法保存同框条件") }
    value.name = "同行"
    value.photo = nil
    try albums.store(value, sharePoseTerms: false)
    func reopenAlbum(_ names: Set<String>, _ title: String) throws {
        viewer = try client()
        viewer.showSavedViews()
        guard let read = viewer.albums, let saved = read.saved.first(where: { $0.name == "同行" }) else {
            throw fault("人物相册丢失")
        }
        read.choose(saved)
        let deadline = Date().addingTimeInterval(5)
        while viewer.searching && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        guard !viewer.searching, Set(viewer.list.map(\.stem)) == names, viewer.query.contains(title) else {
            throw fault("重开同框相册应显示 \(title) 和 \(names)，实际 \(viewer.query) 和 \(viewer.list.map(\.stem))")
        }
    }
    try reopenAlbum(["duo", "duo2"], "风")
    manage = manageFaces()
    guard manage.selection.groups.isEmpty else { throw fault("管理页不能沿用相册选人") }
    name(b, "晚风")
    try reopenAlbum(["duo", "duo2"], "晚风")
    manage = manageFaces()
    manage.ignore(manage.groups.first { $0.name == "云" }!)
    settle(manage)
    try reopenAlbum([], "云")
    manage = manageFaces()
    manage.showIgnored(true)
    settle(manage)
    manage.restore(manage.groups.first { $0.name == "云" }!)
    settle(manage)
    manage.showIgnored(false)
    settle(manage)
    manage.open(manage.groups.first { $0.name == "晚风" }!)
    settle(manage)
    manage.check(manage.members.first { $0.frame == duo.frameVersion }!)
    manage.split(name: "新风")
    settle(manage)
    try reopenAlbum(["duo2"], "晚风")
    manage = manageFaces()
    for who in ["雨", "晚风"] { manage.toggle(manage.groups.first { $0.name == who }!) }
    manage.mergeSelected()
    settle(manage)
    try reopenAlbum(["duo2"], "雨")
    viewer.search()
    let renamePicker = viewer.searchSession!.people
    renamePicker.start()
    settle(renamePicker)
    renamePicker.query = "风"
    settle(renamePicker)
    guard renamePicker.groups.contains(where: { $0.name == "雨" }) else { throw fault("应能用别名找到合并后的组") }
    manage = manageFaces()
    manage.open(manage.groups.first { $0.name == "雨" }!)
    settle(manage)
    manage.check(manage.members.first { $0.frame == againTogether.frameVersion }!)
    manage.split(name: "北风")
    settle(manage)
    manage.back()
    settle(manage)
    for who in ["云", "雨"] { manage.toggle(manage.groups.first { $0.name == who }!) }
    manage.mergeSelected()
    settle(manage)
    let limitForRefresh = Date().addingTimeInterval(5)
    while viewer.searching && Date() < limitForRefresh { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    guard viewer.list.isEmpty, viewer.searchSummary.contains("同框"), viewer.searchSummary.contains("修正") else {
        throw fault("已提交搜索在管理页合并后应提示修正 · " + viewer.searchSummary)
    }
    try reopenAlbum([], "同框")
    guard viewer.searchSummary.contains("修正") else { throw fault("同框折叠后应提示修正") }
    print("PASS · 同框相册重开跟随改名、忽略恢复、拆分与合并，按别名查找，折叠明确提示修正")

    func neighbor(_ score: Float, axis: Int, right: Bool = false) -> FaceDetection {
        var v = [Float](repeating: 0, count: 512)
        v[0] = score
        v[axis] = sqrt(1 - score * score)
        return FaceDetection(box: face(0, right: right).box, eyes: [], confidence: 0.95, vector: v)
    }
    let weak = try photo("weak"), strong = try photo("strong")
    try detect(weak, [neighbor(0.54, axis: 5)])
    try detect(strong, [neighbor(0.8, axis: 6)])
    photos += [weak, strong]
    let protected = try open()
    let managed = try protected.list(q: "Ava", offset: 0, limit: 80, version: nil, flag: flag)
    let kept = try protected.members(group: group, offset: 0, limit: 80, version: managed.version, flag: flag)
    guard managed.rows.first?.cover.id == star.id,
          Set(kept.rows.map(\.frame)) == Set([pair, one, strong].compactMap(\.frameVersion)) else {
        throw fault("人工分组仍用原门槛接收新成员，封面和组名保留")
    }
    print("PASS · 人工分组不会吸收只符合匿名门槛的新成员")
    let ranked = try protected.similar(group: group, q: "", offset: 0, limit: 1, version: managed.version, flag: flag)
    let tail = try protected.similar(group: group, q: "", offset: 1, limit: 48, version: managed.version, flag: flag)
    guard ranked.total == 3, tail.total == 3, ranked.rows.first?.cover.frame == weak.frameVersion,
          Set(tail.rows.map(\.cover.frame)) == Set([other, extra].compactMap(\.frameVersion)) else {
        throw fault("相似优先需排除保留组与同框组，远似组仍可翻页")
    }
    let weakID = ranked.rows[0].id
    let filtered = try protected.similar(group: weakID, q: "  av  ", offset: 0, limit: 48,
                                         version: managed.version, flag: flag)
    precondition(filtered.total == 1 && filtered.rows.first?.id == group && filtered.rows.first?.cover.id == star.id)
    print("PASS · 本机相似组排序、过滤、封面、分页与同框冲突")

    let lookalikes = try photo("lookalikes")
    try detect(lookalikes, [face(4), face(4, right: true)])
    photos.append(lookalikes)
    let before = try open()
    let current = try before.list(q: "", offset: 0, limit: 80, version: nil, flag: flag)
    precondition(current.rows.filter { $0.cover.frame == lookalikes.frameVersion }.count == 2)
    let legacy = try db.faceReview([extra], access: access)
    try db.correctFaces([legacy.groups[0].anchor], action: .ignore, access: access)
    do {
        _ = try before.search(groups: [group], mode: .any, version: current.version, flag: flag)
        preconditionFailure("已有人工纠正后不能沿用旧分组")
    } catch PeopleDirectoryError.changed {}
    let after = try open()
    let updated = try after.list(q: "", offset: 0, limit: 80, version: nil, flag: flag)
    precondition(updated.total == current.total - 1 && !updated.rows.contains { $0.cover.frame == extra.frameVersion })
    try index.remove(.face, sources: [one.frameVersion!])
    do {
        _ = try after.members(group: group, offset: 0, limit: 1, version: updated.version, flag: flag)
        preconditionFailure("清理人脸后不能再预览旧封面")
    } catch PeopleDirectoryError.changed {}
    let remaining = try open().list(q: "Ava", offset: 0, limit: 1, version: nil, flag: flag)
    precondition(remaining.rows.first?.cover.frame == pair.frameVersion)
    let stopped = StopFlag()
    stopped.stop()
    do {
        _ = try after.list(q: "", offset: 0, limit: 1, version: nil, flag: stopped)
        preconditionFailure("取消后不应继续读取")
    } catch {}
    print("PASS · 同框相似脸不折叠，尊重旧人工忽略、失效封面及取消")

    // The kept group sorts last on disk. A restart must not silently swap
    // its exemplar for the first member of the group that was absorbed.
    photos = try [photo("new-a"), photo("new-b")].sorted { $0.frameVersion! < $1.frameVersion! }
    try detect(photos[0], [face(10)])
    try detect(photos[1], [face(11)])
    let manual = try open()
    let page = try manual.list(q: "", offset: 0, limit: 2, version: nil, flag: flag)
    let target = page.rows.first { $0.cover.frame == photos[1].frameVersion }!
    let source = page.rows.first { $0.cover.frame == photos[0].frameVersion }!
    _ = try manual.change(.merge(groups: [target.id, source.id]), version: page.version, flag: flag)
    let incoming = try photo("new-c")
    try detect(incoming, [face(11)])
    photos.append(incoming)
    let reopened = try open().list(q: "", offset: 0, limit: 2, version: nil, flag: flag)
    guard reopened.total == 1, reopened.rows.first?.cover.id == target.cover.id, reopened.rows.first?.count == 3
    else { throw fault("合并后重开并加入新画面，仍以保留组为固定参照") }
    let side = try photo("new-side")
    try detect(side, [face(10)])
    photos.append(side)
    let either = try open().list(q: "", offset: 0, limit: 3, version: nil, flag: flag)
    guard either.total == 1, either.rows.first?.cover.id == target.cover.id, either.rows.first?.count == 4
    else { throw fault("只像被并入组的新脸也应归入原组") }
    print("PASS · 合并后重开保留封面，两个来源都能吸收新脸")

    photos = try [photo("reference"), photo("rivals")].sorted { $0.frameVersion! < $1.frameVersion! }
    let stronger = neighbor(0.80, axis: 20), weaker = neighbor(0.76, axis: 21, right: true)
    try detect(photos[0], [face(0)])
    try detect(photos[1], [weaker, stronger])
    let rivals = try open()
    let separate = try rivals.list(q: "", offset: 0, limit: 80, version: nil, flag: flag)
    guard separate.rows.map(\.count) == [1, 1, 1],
          let fixed = separate.rows.first(where: { $0.cover.frame == photos[1].frameVersion && $0.cover.box == stronger.box })
    else { throw fault("同框两张脸都接近同一参照时应各自独立") }
    _ = try rivals.change(.rename(group: fixed.id, name: "保留"), version: separate.version, flag: flag)
    let restored = try open().list(q: "", offset: 0, limit: 80, version: nil, flag: flag)
    guard restored.rows.map(\.count) == [1, 1, 1],
          restored.rows.first(where: { $0.name == "保留" })?.cover.id == fixed.cover.id
    else { throw fault("重开后已改名的同框人脸仍须参与反向比较") }
    print("PASS · 同框人脸改名后重开不触发另一张脸的误归组")

    // Open the real management workspace over an unfinished search.
    photos = [pair]
    for i in 30..<236 {
        let shot = try photo("wall-\(i)")
        try detect(shot, [face(i)])
        photos.append(shot)
    }
    for (index, name) in [(1, "明确甲"), (2, "明确乙")] {
        let profile = try db.saveProfile(ModelProfile(cn: name))
        let candidate = try db.faceReview([photos[index]], access: access).groups[0].anchor
        try db.confirmFace(candidate, model: profile.id, access: access)
    }
    let browser = Browser(db)
    browser.root = root.path
    browser.library = photos
    browser.recount()
    browser.rebuild()
    let window = NSWindow(contentRect: R(x: 0, y: 0, width: 1040, height: 680),
                          styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    window.contentView = browser
    browser.search()
    browser.searchField.stringValue = "晨光"
    let draft = browser.searchSession!.people
    draft.start()
    settle(draft)
    guard let chosen = draft.groups.first else { throw fault("应能预选搜索人物 " + draft.issue) }
    draft.toggle(chosen)
    browser.showFaceManagement()
    guard let wall = browser.workspace?.tool as? PeopleSession else { throw fault("缺少管理页") }
    settle(wall)
    guard wall.wallSize == 72, wall.selection.groups.isEmpty, wall.total == 208 else { throw fault("全部人脸管理应独立加载") }
    wall.wallSize = 56
    let firstGroup = wall.groups[0]
    wall.toggle(firstGroup)
    // Scroll the real AppKit workspace. Observe the next choices exposed
    // by the client, never the shape or count of SwiftUI child views.
    let limit = Date().addingTimeInterval(8)
    while wall.groups.count < wall.total && Date() < limit {
        window.contentView?.layoutSubtreeIfNeeded()
        if let document = browser.hitTest(NSPoint(x: 500, y: 350))?.enclosingScrollView?.documentView {
            document.scrollToVisible(NSRect(x: 2, y: document.bounds.maxY - 2, width: 1, height: 1))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        settle(wall)
    }
    guard wall.groups.count == 208 else { throw fault("连续滚动后应可选择末组，当前 \(wall.groups.count)") }
    let secondGroup = wall.groups.last!
    wall.toggle(secondGroup)
    precondition(wall.keeper?.id == firstGroup.id)
    wall.keep(secondGroup)
    precondition(wall.keeper?.id == secondGroup.id)
    wall.clearSelection()
    let pairGroups = wall.groups.filter { $0.cover.frame == pair.frameVersion }
    precondition(pairGroups.count == 2)
    pairGroups.forEach(wall.toggle)
    precondition(wall.mergeBlock?.contains("同框") == true)
    wall.clearSelection()
    let confirmed = wall.groups.filter { $0.cover.frame == photos[1].frameVersion || $0.cover.frame == photos[2].frameVersion }
    confirmed.forEach(wall.toggle)
    precondition(wall.mergeBlock?.contains("不同模特") == true)
    wall.clearSelection()
    let eligible = wall.groups.filter { $0.cover.frame != pair.frameVersion && $0.models.isEmpty }
    let old = eligible.first!, keptGroup = eligible.last!
    wall.rename(old, "暖阳")
    settle(wall)
    wall.toggle(wall.groups.first { $0.id == old.id }!)
    wall.toggle(keptGroup)
    wall.keep(keptGroup)
    wall.mergeSelected()
    settle(wall)
    wall.query = "暖阳"
    settle(wall)
    guard wall.groups.map(\.id) == [keptGroup.id], wall.groups[0].count == 2,
          wall.groups[0].cover.id == keptGroup.cover.id else { throw fault("管理页应保留更换后的目标和别名 " + wall.issue) }
    wall.query = ""
    settle(wall)
    let denied = Array(wall.groups.filter { $0.cover.frame != pair.frameVersion && $0.models.isEmpty }.prefix(2))
    denied.forEach(wall.toggle)
    wall.denySelected()
    settle(wall)
    let ids = Set(denied.map(\.id))
    wall.groups.filter { ids.contains($0.id) }.forEach(wall.toggle)
    precondition(wall.mergeBlock?.contains("否决") == true)
    wall.clearSelection()
    let remainingGroups = wall.groups.filter { !ids.contains($0.id) && $0.models.isEmpty }
    wall.beginMerge(remainingGroups[0])
    settle(wall)
    let notSame = wall.mergeDraft!.groups[0]
    wall.denySuggestion(notSame)
    settle(wall)
    guard let candidates = wall.mergeDraft, !candidates.groups.contains(where: { $0.id == notSame.id }) else {
        throw fault("否决后不应再推荐")
    }
    let otherGroup = candidates.groups[0]
    let expected = remainingGroups[0].count + otherGroup.count
    wall.mergeSuggestion(otherGroup)
    settle(wall)
    precondition(wall.groups.first { $0.id == remainingGroups[0].id }?.count == expected)
    print("PASS · 推荐中直接否决或快捷合并，保留目标身份")
    browser.closeWorkspace()
    // The first choice can itself have been absorbed in either manual merge.
    let afterFirst = chosen.id == old.id ? keptGroup.id : chosen.id
    let owner = afterFirst == otherGroup.id ? remainingGroups[0].id : afterFirst
    let deadline = Date().addingTimeInterval(4)
    while draft.selection.groups.first?.id != owner && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(browser.searchField.stringValue == "晨光" && draft.selection.groups.map(\.id) == [owner])
    print("PASS · 管理页跨页多选、更换保留组、拒绝同框、按别名查找，退出保留选人草稿")

    photos = [pair, other]
    for i in 1..<240 {
        let shot = try photo("portrait-\(i)")
        try detect(shot, [face(0)])
        photos.append(shot)
    }
    browser.library = photos
    browser.recount()
    browser.rebuild()
    browser.showFaceManagement()
    let organizer = browser.workspace!.tool as! PeopleSession
    organizer.reload()
    settle(organizer)
    guard let original = organizer.groups.first, original.count == 240 else { throw fault("应有 240 张人脸") }
    let destination = organizer.groups.first { $0.cover.frame == other.frameVersion }!
    organizer.rename(destination, "迁移旧名")
    settle(organizer)
    organizer.rename(organizer.groups.first { $0.id == destination.id }!, "迁移目标")
    settle(organizer)
    organizer.open(original)
    settle(organizer)
    organizer.check(organizer.members[0])
    let timeout = Date().addingTimeInterval(5)
    while organizer.members.count < 240 && Date() < timeout {
        window.contentView?.layoutSubtreeIfNeeded()
        if let viewer = browser.memberViewer {
            viewer.gridY = viewer.gridMax
            // The test window is offscreen. Paint the actual viewport so the
            // same near-end check as a trackpad scroll requests the next page.
            if let bitmap = viewer.bitmapImageRepForCachingDisplay(in: viewer.bounds) {
                viewer.cacheDisplay(in: viewer.bounds, to: bitmap)
            }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        settle(organizer)
    }
    guard organizer.members.count == 240, organizer.checked == [organizer.members[0].id] else {
        throw fault("组内连续滚动应保留首张选择并显示全部成员，实际 \(organizer.members.count)")
    }
    guard let gallery = browser.memberViewer else { throw fault("人脸详情应使用选片视图") }
    precondition(gallery.grid && gallery.pipe === browser.pipe && gallery.list.count == 240)
    let initial = browser.current?.cacheID
    let tile = gallery.thumbnailFrame(238)
    let menu = gallery.memberMenu(at: NSPoint(x: tile.midX, y: tile.midY))
    precondition(menu?.items.map(\.title) == ["设为封面", "在原图中标注此人", "忽略这张人脸"])
    precondition(menu?.items.allSatisfy { $0.representedObject as? String == organizer.members[238].id } == true)
    gallery.select(238)
    gallery.switchMode(false)
    precondition(!organizer.photoGrid && organizer.focusedFace == organizer.members[238].id)
    precondition(gallery.current?.cacheID == organizer.members[238].shot?.cacheID)
    gallery.toggleZoom()
    precondition(gallery.zoom && browser.current?.cacheID == initial)
    let testFace = PeopleFace(id: "box", frame: "", box: [0.25, 0.25, 0.75, 0.5], shot: nil)
    precondition(testFace.outline(in: R(x: -100, y: 20, width: 800, height: 400)) == R(x: 100, y: 120, width: 400, height: 100))
    gallery.switchMode(true)
    precondition(!gallery.zoom && organizer.photoGrid)
    precondition(organizer.wallSize == 72)
    organizer.check(organizer.members[238], extending: true)
    precondition(organizer.checked.count == 239)
    organizer.invertFaces()
    precondition(organizer.checked == [organizer.members[239].id])
    organizer.clearFaces()
    organizer.invertFaces()
    precondition(organizer.remaining == 0 && !organizer.canSeparate)
    organizer.clearFaces()
    precondition(organizer.checked.isEmpty && organizer.remaining == 240)
    print("PASS · 240 张完整照片连续滚动、共用预览、大图框定位、Shift 连选、反选及清空")
    func scrollOffset() -> CGFloat {
        window.contentView?.layoutSubtreeIfNeeded()
        return browser.memberViewer?.gridY ?? 0
    }
    precondition(scrollOffset() > 0)
    let groupFaces = organizer.members
    let moved = [groupFaces[0], groupFaces[150], groupFaces[239]]
    for face in moved { organizer.check(face) }
    precondition(organizer.movingCover && organizer.remaining == 237)
    organizer.findTargets("")
    settle(organizer)
    let conflict = organizer.targets.first { $0.cover.frame == pair.frameVersion }!
    precondition(organizer.moveBlock(conflict)?.contains("同框") == true)
    organizer.move(to: conflict)
    precondition(!organizer.busy && organizer.checked.count == 3)
    organizer.findTargets("迁移旧名")
    settle(organizer)
    precondition(organizer.targets.map(\.id) == [destination.id])
    organizer.move(to: organizer.targets[0])
    settle(organizer)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    guard organizer.detail?.id == original.id, organizer.detail?.name == "Ava",
          organizer.detail?.cover.id == groupFaces[1].id, organizer.checked.isEmpty,
          organizer.memberTotal == 237, scrollOffset() > 0 else { throw fault("迁移后应留在本组，保留名称和滚动位置 " + organizer.issue) }
    let reopenedPeople = try open()
    let movedGroup = try reopenedPeople.list(q: "迁移旧名", offset: 0, limit: 1, version: nil, flag: flag)
    let movedFaces = try reopenedPeople.members(group: destination.id, offset: 0, limit: 80, version: movedGroup.version, flag: flag)
    precondition(movedGroup.rows[0].cover.id == destination.cover.id)
    precondition(Set(movedFaces.rows.map(\.id)) == Set(moved.map(\.id) + [destination.cover.id]))
    print("PASS · 同框禁迁、按别名迁移三张、保留目标封面与原组定位")
    let detached = Array(organizer.members.suffix(2))
    for face in detached { organizer.check(face) }
    organizer.split(name: "晴天")
    settle(organizer)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    guard organizer.detail?.id == original.id, organizer.memberTotal == 235, scrollOffset() > 0 else {
        throw fault("拆分后应保留原组身份与滚动位置")
    }
    organizer.back()
    settle(organizer)
    organizer.query = "晴天"
    settle(organizer)
    guard let newGroup = organizer.groups.first, newGroup.count == 2, newGroup.id != original.id else {
        throw fault("新组应能独立查找 " + organizer.issue)
    }
    organizer.query = "Ava"
    settle(organizer)
    organizer.open(organizer.groups[0])
    settle(organizer)
    let visiblePage = organizer.members
    precondition(visiblePage.count < 100 && visiblePage[0].id == organizer.detail?.cover.id)
    organizer.check(visiblePage[0])
    organizer.check(visiblePage.last!, extending: true)
    organizer.split()
    settle(organizer)
    guard organizer.detail?.cover.id == organizer.members.first?.id else {
        throw fault("移出已加载的全部人脸后应立即显示下一页首张为封面")
    }
    print("PASS · 可不命名直接拆出已加载的全部人脸，原组下一页首张显示为封面")
    browser.closeWorkspace()
    precondition(browser.searchField.stringValue == "晨光" && draft.selection.groups.map(\.id) == [owner])
    let recomputed = try open()
    let refreshed = try recomputed.list(q: "Ava", offset: 0, limit: 1, version: nil, flag: flag)
    precondition(refreshed.rows.first?.id == original.id && refreshed.rows.first?.count == 235 - visiblePage.count)
    let found = try recomputed.search(groups: [newGroup.id], mode: .all, version: refreshed.version, flag: flag)
    precondition(found.cacheIDs == Set(detached.compactMap { $0.shot?.cacheID }))
    print("PASS · 继续拆出两张，重开后同向量成员保持分离，新组独立搜索，搜索草稿不变")


    let street = try photo("street"), solo = try photo("solo"), arrival = try photo("arrival")
    try detect(street, [face(310), face(311, right: true)])
    try detect(solo, [face(310)])
    photos = [street, solo]
    browser.library = photos
    browser.recount()
    browser.rebuild()
    browser.showFaceManagement()
    let management = browser.workspace!.tool as! PeopleSession
    management.reload()
    settle(management)
    let people = management.groups
    guard let passerby = people.first, passerby.count == 2, people.count == 2 else { throw fault("合成街拍分组") }
    management.open(passerby)
    settle(management)
    let hiddenFace = management.members.first { $0.frame == street.frameVersion }!
    management.ignore(hiddenFace)
    settle(management)
    func matches(_ group: String) throws -> Set<String> {
        let client = try open()
        let version = try client.list(q: "", offset: 0, limit: 1, version: nil, flag: flag).version
        return try client.search(groups: [group], mode: .all, version: version, flag: flag).cacheIDs
    }
    guard try matches(passerby.id) == [solo.cacheID], try matches(people[1].id) == [street.cacheID] else {
        throw fault("单脸忽略只能隐藏所选成员")
    }
    management.showIgnored(true)
    settle(management)
    guard management.groups.first?.cover.id == hiddenFace.id else { throw fault("应能查看被忽略的单脸") }
    management.restore(management.groups[0])
    settle(management)
    management.showIgnored(false)
    settle(management)
    management.ignore(management.groups[0])
    settle(management)
    try detect(arrival, [face(310)])
    photos.append(arrival)
    browser.library = photos
    browser.recount()
    browser.rebuild()
    management.reload()
    settle(management)
    guard management.groups.map(\.id) == [people[1].id], try matches(passerby.id).isEmpty else {
        throw fault("被忽略组应吸纳高置信新成员且隐藏")
    }
    management.showIgnored(true)
    settle(management)
    guard management.groups.first?.count == 3 else { throw fault("新成员应随组隐藏") }
    management.restore(management.groups[0])
    settle(management)
    guard try matches(passerby.id) == Set(photos.map(\.cacheID)), try Data(contentsOf: file(street.path(street.main))) == jpeg + Data("street".utf8)
    else { throw fault("恢复后应保留全部成员和原图") }
    management.showIgnored(false)
    settle(management)
    management.link(management.groups[0], to: .new("街角"))
    settle(management)
    guard let model = try db.profiles().first(where: { $0.profile?.cn == "街角" }),
          management.groups.first?.profile == model.id else { throw fault("应能新建并关联模特档案") }
    let finalShot = try photo("linked")
    try detect(finalShot, [face(310)])
    photos.append(finalShot)
    let linked = try open()
    let linkedGroup = try linked.list(q: "", offset: 0, limit: 1, version: nil, flag: flag)
    let linkedMembers = try linked.members(group: passerby.id, offset: 0, limit: 48, version: linkedGroup.version, flag: flag)
    let unconfirmed = try db.faceReview([finalShot], access: access)
    guard linkedMembers.rows.count == 4, linkedMembers.rows.allSatisfy({ $0.candidate == model.id }),
          try db.people(on: finalShot).isEmpty, unconfirmed.confirmed.isEmpty, unconfirmed.samples.isEmpty else {
        throw fault("加入关联组的成员只能获得候选身份")
    }
    let previous = try db.profiles().first { $0.id != model.id }!
    try db.confirmFace(unconfirmed.groups[0].anchor, model: previous.id, access: access)
    let reviewed = try open()
    let reviewedPage = try reviewed.list(q: "", offset: 0, limit: 48, version: nil, flag: flag)
    let confirmedMember = reviewedPage.rows.first { $0.models.contains(previous.id) }
    guard confirmedMember != nil, try db.people(on: finalShot).first?.person?.model == previous.id.uuidString else {
        throw fault("逐人确认应优先于组关联")
    }
    browser.library = photos
    browser.recount()
    browser.rebuild()
    management.reload()
    settle(management)
    management.link(management.groups.first { $0.id == passerby.id }!, to: .existing(previous.id))
    settle(management)
    guard management.groups.first(where: { $0.id == passerby.id })?.profile == previous.id else { throw fault("关联已有档案") }
    management.ignore(management.groups.first { $0.id == passerby.id }!)
    settle(management)
    try index.remove(.face, sources: [solo.frameVersion!])
    try detect(solo, [face(412), face(413, right: true)])
    // One box is an exact match, only a changed location must be withheld.
    management.reload()
    settle(management)
    guard !management.groups.contains(where: { $0.cover.frame == solo.frameVersion && $0.cover.box == face(412).box }) else {
        throw fault("新模型向量不应改变唯一定位的人工忽略")
    }
    try index.remove(.face, sources: [solo.frameVersion!])
    try detect(solo, [face(412, right: true)])
    management.reload()
    settle(management)
    guard management.localChecks[solo.frameVersion!] != nil,
          try FaceCheck.pending(db, service: nil, local: management.localChecks).contains(where: { $0.frame == solo.frameVersion }),
          !management.groups.contains(where: { $0.cover.frame == solo.frameVersion }) else {
        throw fault("检测框变化无法对应时应提示待核对，不猜测绑定")
    }
    try index.remove(.face, sources: [solo.frameVersion!])
    try detect(solo, [face(413)])
    management.reload()
    settle(management)
    management.showIgnored(true)
    settle(management)
    guard management.groups.first?.id == passerby.id, management.groups.first?.profile == previous.id else {
        throw fault("唯一重新定位后恢复原组与关联")
    }
    print("PASS · 特征重算保留人工修改，检测框无法对应时等待核对")
    print("PASS · 新建或选择已有档案，仅派生候选，逐人标注和样本独立")
    browser.closeWorkspace()
    print("PASS · 单脸忽略保留同框人物，整组忽略接纳新成员，恢复后保留原片与身份")

    let last = try photo("last"), sibling = try photo("last", "duplicate")
    try detect(last, [face(6)])
    let lifecycle = AnalysisLifecycle(directory: root)
    try lifecycle.reconcile([last, sibling], access: access)
    let bin = root.appendingPathComponent("Recycle")
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    for shot in [last, sibling] {
        let record = try BinEntry.deletion([shot], expected: [:])
        try JSONEncoder().encode(record).write(to: record.manifest(bin))
        try lifecycle.reconcile([last, sibling], access: access)
        let checked = try photo("last", "reverified")
        let remains = try index.faceFrame(on: checked, access: access) != nil
        guard remains == (shot.id == last.id) else { throw fault("最后一份允许的副本被删除后，旧特征不能自动恢复") }
    }
    print("PASS · 逐副本删除，最后一份可用副本消失后清除人脸特征")
    // A placement warning is independent of NAS action history. Reviewing
    // one rendering must not discard its assignments or silence a newer one.
    let checks = try Ratings(folder.appendingPathComponent("Review/ratings.sqlite"))
    try checks.peopleSQL("CREATE TABLE local_people(id INTEGER PRIMARY KEY, payload TEXT NOT NULL)")
    let frame = one.frameVersion!
    var journal = FaceExchange(service: "fixture")
    journal.review = [frame]
    journal.stamps = [frame: "original"]
    journal.published[frame] = "prior"
    func putJournal() throws {
        let data = try JSONEncoder().encode(["exchange": journal])
        try checks.peopleSQL("INSERT OR REPLACE INTO local_people VALUES(1,?)", [String(decoding: data, as: UTF8.self)])
    }
    try putJournal()
    let tickets = try FaceCheck.pending(checks, service: "fixture")
    guard tickets.count == 1, let ticket = tickets.first, ticket.frame == frame,
          try FaceCheck.pending(checks, service: "another").isEmpty else { throw fault("待核对项目跨服务") }
    try ticket.acknowledge(checks, service: "fixture")
    guard try FaceCheck.pending(checks, service: "fixture").isEmpty,
          try checks.payloads(FaceExchange.self, "SELECT json_extract(payload,'$.exchange') FROM local_people").first?.review == [frame]
    else { throw fault("核对只确认本机提醒，原始记录应保留") }
    journal.stamps?[frame] = "changed"
    try putJournal()
    guard try FaceCheck.pending(checks, service: "fixture").count == 1 else { throw fault("新版本应重新核对") }
    do {
        try ticket.acknowledge(checks, service: "fixture")
        preconditionFailure("旧确认不得应用到新版本")
    } catch PeopleDirectoryError.changed {}
    print("PASS · 人脸待核对按设备与画面版本确认，保留旧归属且拒绝过期确认")

}
