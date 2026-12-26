import AppKit

func checkPhotoSetCovers(_ temporary: URL, jpeg: Data) throws {
    let root = temporary.path.hasPrefix("/private/tmp/") ? dir(String(temporary.path.dropFirst(8))) : temporary
    let base = root.appendingPathComponent("套图封面")
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let model = try db.saveProfile(ModelProfile(cn: "晴天"))
    func photo(_ name: String, _ minute: Int, stars: Int = 0, paired: Bool = false) throws -> Shot {
        let file = name + ".jpg"
        try (jpeg + Data(name.utf8)).write(to: base.appendingPathComponent(file))
        let raw = name + ".arw"
        if paired { try (jpeg + Data(raw.utf8)).write(to: base.appendingPathComponent(raw)) }
        var shot = assemble([["", file] + (paired ? [raw] : [])], root: base.path)[0].identified(nil)
        shot.evidence?.capture = Capture(captured: String(format: "2025:10:19 09:%02d:00", minute))
        try db.index([shot], receipts: [:])
        _ = try db.savePerson(.init(frame: db.annotationFrame(shot)!, box: [0,0,1,1], role: .primary,
                                    model: model.id.uuidString, look: "晴"), on: shot)
        if stars > 0 { try db.set(shot, stars) }
        return shot
    }
    let first = try photo("第一", 0, stars: 5), second = try photo("第二", 1), last = try photo("最后", 2, paired: true)
    var inventory = [first, second, last]
    var browser = Browser(db)
    func open() throws -> PhotoSetSession {
        browser = try Browser(Ratings(db.url))
        browser.root = base.path
        browser.library = inventory
        browser.recount()
        browser.rebuild()
        waitForPhotos(browser)
        browser.showPhotoSets()
        guard let session = browser.workspace?.tool as? PhotoSetSession else { throw fault("套图未打开") }
        let deadline = Date().addingTimeInterval(3)
        while session.groups == nil && session.issue.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard session.groups != nil else { throw fault("未显示套图 · " + session.issue) }
        return session
    }
    let wall = try open()
    wall.organize(wall.days[0])
    wall.toggle(second)
    wall.setCover()
    expect(wall.organizer?.current.cover.id == second.id && wall.organizer?.selected.isEmpty == true &&
           wall.groups?.first?.previews.map(\.stem) == ["第一", "最后"], "单选设为封面同步更新主图与预览，清空选择")
    wall.undo()
    expect(wall.organizer?.current.cover.id == first.id && !wall.canUndo, "撤销换封面恢复原先的主图")
    wall.toggle(first)
    wall.preview(last)
    wall.setCover()
    expect(wall.organizer?.viewing == nil && wall.organizer?.selected.isEmpty == true &&
           wall.groups?.first?.cover.id == last.id, "放大图设为封面使用当前大图并关闭预览")
    wall.leave()
    let reopened = try open()
    expect(reopened.groups?.first?.cover.id == last.id, "重开图库保留手选封面")
    let setID = reopened.groups!.first!.id
    reopened.activate(0)
    browser.select(2)
    browser.rate(3)
    browser.rate(0)
    browser.setFilter(.five)
    browser.returnToPhotoSets()
    expect(reopened.groups?.first?.cover.id == last.id, "打星、清分和筛选不替换手选封面")
    reopened.leave()
    let saved = try db.people(on: first).first!
    var updated = saved.person!
    updated.look = "雨"
    _ = try db.savePerson(updated, on: first, replacing: saved)
    try (jpeg + Data("重新配对".utf8)).write(to: file(last.path(last.jpg!)))
    var paired = last.identified(nil)
    paired.evidence?.capture = last.capture
    try db.index([paired], receipts: [:])
    let third = try photo("第三", 3, stars: 4)
    inventory = [first, second, paired, third]
    let changed = try open()
    expect(changed.groups?.map { $0.photos.map(\.stem) } == [["第一"], ["第二", "最后", "第三"]] &&
           changed.groups?.last?.id == setID && changed.groups?.last?.cover.frameVersion == paired.frameVersion &&
           paired.frameVersion != last.frameVersion, "更换配对 JPG 后保留封面身份，重新分析允许其他成员转套和加入")
    changed.leave()

    let detached = base.appendingPathComponent("暂时断开")
    try fm.createDirectory(at: detached, withIntermediateDirectories: true)
    func reconnect(_ connected: Bool) throws {
        for name in paired.files {
            let source = base.appendingPathComponent(name), stored = detached.appendingPathComponent(name)
            try fm.moveItem(at: connected ? stored : source, to: connected ? source : stored)
        }
    }
    let live = try open()
    try reconnect(false)
    live.refreshCovers()
    func waitForCover(_ session: PhotoSetSession, _ expected: Shot) {
        let until = Date().addingTimeInterval(1)
        while session.groups?.last?.cover.id != expected.id && Date() < until {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        expect(session.groups?.last?.cover.id == expected.id, "打开列表期间单张失效或恢复，应显示 " + expected.stem)
    }
    waitForCover(live, third)
    live.leave()
    inventory[2].sharedRevision = 1
    let shared = try open()
    browser.online = true
    shared.refreshCovers()
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    expect(shared.groups?.last?.cover.id == third.id, "共享根在线不能证明单张主图可读")
    try reconnect(true)
    shared.refreshCovers()
    waitForCover(shared, paired)
    shared.leave()
    inventory[2] = paired
    try reconnect(false)
    let cache = OfflineThumbnails.file(paired.frameVersion!)
    try Data("损坏的缩略图".utf8).write(to: cache)
    let offline = try open()
    expect(offline.groups?.last?.cover.id == third.id, "主图暂不可读且预览已损坏时只在本机显示可用成员中最高星的照片")
    try jpeg.write(to: cache)
    offline.refreshCovers()
    let deadline = Date().addingTimeInterval(2)
    while offline.groups?.last?.cover.id != paired.id && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(offline.groups?.last?.cover.id == paired.id, "当前列表不必重开就能恢复已有缓存的正式主图")
    offline.leave()
    let cached = try open()
    expect(cached.groups?.last?.cover.id == paired.id, "离线缩略图到达后恢复当前画面版本的主图")
    cached.leave()
    try fm.removeItem(at: cache)
    let adjusting = try open()
    adjusting.organize(adjusting.days[0])
    adjusting.openGroup(setID)
    adjusting.toggle(second)
    adjusting.move(to: nil)
    expect(adjusting.groups?.last?.cover.id == third.id, "断线时仍可整理其他成员")
    adjusting.leave()
    try reconnect(true)
    let online = try open()
    expect(online.groups?.last?.cover.id == paired.id && online.days.first?.pending == 1,
           "断线移图不能将临时替代写回为图库封面，重连显示原手选")
    online.organize(online.days[0])
    online.openGroup(setID)
    online.preview(third)
    online.setCover()
    online.preview(paired)
    online.setCover()
    online.leave()
    inventory.append(try photo("新增", 5, stars: 5))

    let backup = base.appendingPathComponent("副本")
    try fm.createDirectory(at: backup, withIntermediateDirectories: true)
    for file in paired.files {
        try fm.copyItem(at: base.appendingPathComponent(file), to: backup.appendingPathComponent(file))
    }
    var copy = assemble([[""] + paired.files], root: backup.path)[0].identified(nil)
    copy.evidence?.capture = paired.capture
    try db.index([copy], receipts: [:])
    inventory.append(copy)
    try reconnect(false)
    let duplicate = try open()
    expect(duplicate.groups?.last?.cover.id == copy.id && duplicate.groups?.last?.photos.count == 2 &&
           duplicate.days[0].pending == 2, "换封面不解除整套已有的保护，同身份另有可读副本时沿用原主图且不重复计数")
    duplicate.leave()
    try reconnect(true)
    let bin = db.directory.appendingPathComponent("Recycle")
    let local = try BinEntry.deletion([paired], expected: [:])
    let remote = try BinEntry.deletion([copy], expected: [:])
    let archive = BinEntry(members: local.members, retained: remote.members)
    try archive.store(in: bin)
    let archived = try open()
    expect(archived.groups?.last?.cover.id == copy.id, "归档后以保留的副本展示封面")
    archived.leave()
    try remote.store(in: bin)
    let replaced = try open()
    expect(replaced.groups?.last?.cover.id == third.id && replaced.groups?.last?.photos.count == 1,
           "最后一份可见副本回收后自动补选")
    replaced.leave()
    try remote.restore(in: bin)
    try archive.restore(in: bin)
    let restored = try open()
    expect(restored.groups?.last?.cover.id == third.id && restored.groups?.last?.photos.count == 2,
           "双副本恢复后仍保留正式补选的主图")
    restored.leave()

    let both = try BinEntry.deletion([paired, copy], expected: [:])
    var only = try BinEntry.deletion([third], expected: [:])
    only.date = Date().addingTimeInterval(-45 * 86400)
    try both.store(in: bin)
    try only.store(in: bin)
    let hidden = try open()
    expect(hidden.groups?.map(\.cover.id) == [first.id], "全套暂不可见时隐藏卡片")
    hidden.leave()
    try only.restore(in: bin)
    try both.restore(in: bin)
    let recovered = try open()
    expect(recovered.groups?.last?.cover.id == third.id && recovered.groups?.last?.id == setID &&
           recovered.groups?.last?.photos.count == 2, "全套恢复后仍保留原有封面和受保护的归属")
    recovered.leave()

    var removed = try BinEntry.deletion([third], expected: [:])
    removed.date = only.date
    try removed.store(in: bin)
    try removed.purge(allowLastCopy: true, in: bin)
    inventory.removeAll { $0.id == third.id }
    let cleanup = try open()
    expect(cleanup.groups?.last?.cover.id == paired.id, "永久删除最后副本后正式补选")
    cleanup.leave()
    let newURL = file(third.path(third.main))
    try (jpeg + Data("新内容".utf8)).write(to: newURL)
    var sameName = third.identified(nil)
    sameName.evidence?.capture = third.capture
    try (jpeg + Data("第三".utf8)).write(to: base.appendingPathComponent("重新导入.jpg"))
    var reimported = assemble([["", "重新导入.jpg"]], root: base.path)[0].identified(nil)
    reimported.evidence?.capture = third.capture
    try db.index([sameName, reimported], receipts: [:])
    inventory += [sameName, reimported]
    let final = try open()
    expect(final.groups?.last?.photos.map(\.id) == [paired.id] && final.groups?.last?.cover.id == paired.id &&
           final.days[0].pending == 4, "确认永久删除后解除归属，同名新文件和重新导入的旧照片均不继承原封面")
    final.leave()
    print("PASS · 手选封面、画面更新、离线替代、同身份副本、正式补选和恢复")
}
