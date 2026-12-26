import AppKit

func checkSetPicker(in temporary: URL) throws {
    let base = temporary.appendingPathComponent("套图选片")
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let model = try db.saveProfile(ModelProfile(cn: "青禾"))
    func photo(_ name: String, _ second: Int, stars: Int) throws -> Shot {
        let evidence = PhotoEvidence(digest: name, stamp: nil, changeSeconds: -1, changeNanos: -1,
                                     capture: Capture(day: "2026-05-07", captured: "2026:05:07 09:10:0\(second)"))
        let shot = Shot(folder: base.path, stem: name, files: [name + ".jpg"], raw: nil, jpg: name + ".jpg",
                        id: base.path + "/" + name, format: "JPG", date: "20260507", evidence: evidence,
                        sharedRevision: 1)
        try db.index([shot], receipts: [:])
        _ = try db.savePerson(.init(frame: db.annotationFrame(shot)!, box: [0,0,1,1], role: .primary,
                                    model: model.id.uuidString, look: second == 4 ? "白裙" : "红裙", session: "棚拍"), on: shot)
        if stars > 0 { try db.set(shot, stars) }
        return shot
    }
    let a = try photo("A", 1, stars: 4), b = try photo("B", 2, stars: 0)
    let c = try photo("C", 3, stars: 4), d = try photo("D", 4, stars: 5)
    let browser = Browser(db)
    browser.root = base.path
    browser.library = [a, b, c, d]
    browser.recount()
    browser.unified = true
    let query = PhotoSearch(include: [.stars(0, nil)])
    browser.applySearch(query)
    func key(_ code: UInt16, _ text: String = "") {
        browser.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: code)!)
    }
    browser.select(1)
    browser.checkedPhotos = [d.cacheID]
    let original = browser.list.map(\.stem), selected = browser.current?.id
    func covers() throws -> PhotoSetSession {
        browser.showPhotoSets()
        guard let sets = browser.workspace?.tool as? PhotoSetSession else { throw TestError("套图入口未打开") }
        let deadline = Date().addingTimeInterval(3)
        while sets.groups == nil && sets.issue.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return sets
    }
    let sets = try covers()
    guard let groups = sets.groups, groups.count == 2,
          let red = groups.firstIndex(where: { $0.photos.contains(where: { $0.id == a.id }) }) else {
        throw TestError("未加载两套样片 · " + sets.issue)
    }
    sets.activate(red)
    expect(browser.workspace == nil && browser.grid && browser.filter == .all &&
           Set(browser.list.map(\.stem)) == ["A", "B", "C"],
           "点击封面直接在标准网格显示本套全部成员 · \(sets.issue) \(browser.list.map(\.stem))")

    let all = browser.list.map(\.stem)
    let menu = browser.filterOptions()
    for option in [Filter.all, .unrated, .rated, .three, .four, .five] {
        expect(menu.item(withTitle: option.title) != nil, "套内星级菜单缺少" + option.title)
    }
    browser.applyFilter(menu.item(withTitle: Filter.five.title)!)
    browser.selectAll(nil)
    expect(browser.current == nil && browser.list.isEmpty && browser.batchSelection.isEmpty,
           "本套无五星，其他套的五星不能出现在空结果或全选中")
    browser.setFilter(.all)
    expect(browser.list.map(\.stem) == all, "清除筛选恢复本套的原有顺序")
    browser.selectAll(nil)
    browser.setFilter(.four)
    browser.rebuild()
    key(14, "e")
    key(124)
    key(124)
    expect(!browser.grid && browser.current?.stem == all.filter { $0 != "B" }.last &&
           Set(browser.batchSelection.map(\.stem)) == ["A", "C"], "刷新、翻到末张与已勾选范围均保留本套四星结果")
    browser.batchEdit()
    guard let batch = browser.workspace?.tool as? BatchSession else { throw TestError("未进入标准批量修改") }
    batch.stars = 2
    batch.preview()
    try batch.apply()
    expect(browser.list.isEmpty && [a,b,c,d].map(db.value) == [2,0,2,5], "批量改分只修改本套已选中的当前结果")
    expect(browser.searchField.isHidden, "批量修改后仍在套内选片，保留隐藏的外层搜索草稿")
    browser.undo()
    expect(Set(browser.list.map(\.stem)) == ["A", "C"] && [a,b,c,d].map(db.value) == [4,0,4,5],
           "整批撤销后在原筛选中重新显示这两张")

    browser.select(0)
    let first = browser.list[0], second = browser.list[1]
    browser.auto = true
    key(23, "5")
    expect(browser.current?.id == second.id && db.value(first) == 5, "快捷键打星后只在套内四星结果中前进")
    key(29, "0")
    expect(browser.current?.id == first.id && browser.list.count == 1 && db.value(d) == 5,
           "末张清分后回到剩余成员，不进入其他套")
    browser.undo()
    expect(browser.current?.id == second.id && browser.list.count == 2 && browser.filter == .four,
           "撤销清分后定位到原来照片，仍使用套内星级条件")
    browser.undo()
    browser.rate(5)
    key(53)
    expect(browser.grid && browser.workspace == nil, "套内单张按 Esc 返回网格")
    key(53)
    expect(browser.workspace?.tool === sets && sets.coverIndex == red, "再按 Esc 回到原封面")
    key(red == 0 ? 124 : 123)
    key(36)
    expect(browser.workspace == nil && browser.grid && browser.list.map(\.stem) == ["D"] &&
           browser.filter == .all && browser.batchSelection.isEmpty, "键盘确认另一套不继承筛选与勾选")
    browser.undo()
    expect(db.value(first) == 5, "进入另一套后不能撤销上一套未撤销的改分")
    browser.setFilter(.unrated)
    browser.showPhotoSets()
    expect(browser.workspace?.tool === sets && sets.coverIndex != red, "从无命中结果返回另一套封面")
    key(53)
    expect(browser.workspace == nil && !browser.grid && browser.list.map(\.stem) == original &&
           browser.photoSearch == query && browser.current?.id == selected && browser.batchSelection.map(\.stem) == ["D"],
           "退出套图恢复普通选片范围、当前照片、视图与原先勾选")

    let refreshed = try covers()
    refreshed.activate(red)
    browser.selectAll(nil)
    browser.library = [a, c, d]
    browser.recount()
    browser.rebuild(browser.current?.id, preserveView: true)
    browser.setFilter(.all)
    expect(Set(browser.list.map(\.stem)) == ["A", "C"] && Set(browser.batchSelection.map(\.stem)) == ["A", "C"],
           "图库刷新后移出的成员不再可见或可批量修改，清除筛选不会让它重新出现")
    key(53)
    key(53)
    browser.library = [a, b, c, d]
    browser.recount()
    browser.applySearch(PhotoSearch())
    let active = try covers()
    active.activate(red)
    browser.selectAll(nil)
    browser.batchEdit()
    guard let oldBatch = browser.workspace?.tool as? BatchSession else { throw TestError("未打开套内预览") }
    oldBatch.stars = 2
    oldBatch.preview()
    let peer = try Browser(Ratings(db.url))
    peer.root = browser.root
    peer.library = browser.library
    peer.recount()
    peer.rebuild()
    peer.showPhotoSets()
    guard let other = peer.workspace?.tool as? PhotoSetSession else { throw TestError("第二窗口未打开") }
    let deadline = Date().addingTimeInterval(3)
    while other.groups == nil && other.issue.isEmpty && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    other.organize(other.days[0])
    other.toggle(b)
    other.move(to: other.groups![1].id)
    try active.refreshSharedSets(active.libraryID)
    expect((try? oldBatch.apply()) == nil && db.value(b) == 0, "同步移套后旧批量预览不可写入")
    oldBatch.cancel()
    while browser.list.count != 2 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    browser.rebuild()
    browser.selectAll(nil)
    expect(Set(browser.batchSelection.map(\.stem)) == ["A", "C"], "刷新后仅能全选本套当前成员")
    browser.batchEdit()
    guard let fresh = browser.workspace?.tool as? BatchSession else { throw TestError("未重新打开批量预览") }
    fresh.stars = 3
    fresh.preview()
    try fresh.apply()
    expect(db.value(a) == 3 && db.value(c) == 3 && db.value(b) == 0, "同步后重新批量改分不影响离套成员")
    browser.returnToPhotoSets()
    active.leave()
    other.leave()
    browser.applySearch(PhotoSearch(include: [.filename("A.jpg")]))
    let interrupted = try covers()
    interrupted.activate(0)
    expect(browser.list.count == 2, "进入搜索命中套图显示整套")
    browser.localAIExcluded.insert(base.path)
    interrupted.checkAccess()
    interrupted.leave()
    waitForPhotos(browser)
    browser.selectAll(nil)
    expect(browser.batchSelection.map(\.stem) == ["A"], "授权变化打断套内选片后普通全选仍仅含原搜索命中")
    print("PASS · 封面直达标准选片，筛选、换片、批量、撤销与返回保留各自范围")
}
