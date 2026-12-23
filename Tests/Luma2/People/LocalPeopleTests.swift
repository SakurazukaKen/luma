import AppKit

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
    print("PASS · 合并后重开保留首组参照和封面")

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
    browser.closeWorkspace()
    precondition(browser.searchField.stringValue == "晨光" && draft.selection.groups.map(\.id) == [chosen.id])
    print("PASS · 管理页跨页多选、更换保留组、拒绝同框、按别名查找，退出保留选人草稿")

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
}
