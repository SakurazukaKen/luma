import AppKit

func checkOfflineRatings(_ base: URL, jpg: Data) throws {
    let folder = base.appendingPathComponent("source/260101")
    let library = base.appendingPathComponent("ratings.sqlite")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    for name in ["A.JPG", "B.JPG"] { try jpg.write(to: folder.appendingPathComponent(name)) }
    func browse() throws -> Browser {
        let browser = try Browser(Ratings(library))
        browser.auto = false
        browser.root = folder.path
        browser.load(false)
        waitFor { browser.scanning == nil }
        browser.setDay(nil)
        return browser
    }

    _ = try browse()
    try fm.moveItem(at: folder, to: base.appendingPathComponent("removed"))
    let mac = try browse()
    mac.setFilter(.unrated)
    precondition(!mac.online && mac.list.count == 2)
    let original = mac.current!
    try checkRatingReset(base, original)
    mac.rate(4)
    precondition(mac.list.isEmpty, "离线打分后，所有同身份副本都应退出未评分列表")
    mac.undo()
    precondition(mac.current?.id == original.id && mac.list.count == 2)
    let web = try mac.db.change(original, to: 3, source: "Web")
    try mac.db.apply(web)
    mac.setFilter(.three)
    let zero = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: 0, context: nil, characters: "0", charactersIgnoringModifiers: "0",
        isARepeat: false, keyCode: 29)!
    mac.keyDown(with: zero)
    precondition(mac.list.isEmpty)
    let cleared = try browse()
    precondition(cleared.list.allSatisfy { cleared.db.unrated($0) })
    let clearLog = try cleared.db.history(original)
    precondition(clearLog.last?.after.choices == ["Mac": 0])
    mac.undo()
    let restored = try browse()
    try restored.db.apply(web)
    precondition(restored.list.allSatisfy { restored.db.value($0) == 3 })
    let log = try restored.db.history(original)
    precondition(log.count == 5 && log.last?.base == [clearLog.last!.id])
    precondition(log.last?.undoOf == clearLog.last?.id && log.last?.after.choices == ["Web": 3])

    let delayed = try restored.db.change(original, to: 5, source: "Web")
    restored.rate(2)
    try restored.db.apply(delayed)
    restored.undo()
    let conflict = try browse()
    conflict.showUnifiedLibrary()
    conflict.setFilter(.ratingConflict)
    precondition(conflict.list.count == 1, "离线并发改分和过期撤销都不能覆盖双方的选择")
    precondition(conflict.db.conflict(original) == ["Mac": 2, "Web": 5])
    precondition(!conflict.db.unrated(original) && !Filter.rated.accepts(original, conflict.db))
    conflict.rate(0)
    precondition(conflict.list.isEmpty && conflict.db.unrated(original))
    conflict.undo()
    precondition(conflict.db.conflict(original) == ["Mac": 2, "Web": 5])
    conflict.rate(1)
    try conflict.db.apply(delayed)
    let accepted = try browse()
    precondition(accepted.db.value(original) == 1 && accepted.db.conflict(original) == nil)

    let peer = try browse()
    let fromWeb = try accepted.db.change(original, to: 4, source: "Web")
    accepted.rate(4)
    try peer.db.apply(fromWeb)
    precondition(peer.db.value(original) == 4 && peer.db.conflict(original) == nil)
    peer.rate(2)
    accepted.undo()
    precondition(accepted.db.value(original) == 2, "撤销必须检查磁盘上的当前版本")

    let initial = try Ratings(base.appendingPathComponent("first.sqlite"))
    try initial.set(original.id, 0, export: true)
    try initial.index(mac.library, receipts: [:])
    let selection = Browser(initial)
    selection.library = mac.library
    selection.recount()
    selection.rebuild()
    selection.keyDown(with: zero)
    initial.catalogStars[original.id] = 5
    try initial.index(mac.library, receipts: [:])
    precondition(initial.unrated(original), "主动清除必须与仅因复制产生的旧零值区分")
    let edits = try initial.history(original)
    precondition(edits.count == 1 && edits[0].after.choices == ["Mac": 0])

    let invalid = RatingChange(id: UUID(), photo: edits[0].photo, base: [edits[0].id],
        source: "Web", before: edits[0].after, after: RatingState(choices: ["Web": 6]), undoOf: nil)
    do {
        try initial.apply(invalid)
        preconditionFailure("无效星级不能写入图库")
    } catch {}
    precondition(initial.unrated(original))

    let late = try accepted.db.change(original, to: 5, source: "Web")
    do {
        try initial.apply(late)
        preconditionFailure("缺少共同版本的修改应该等待补齐历史")
    } catch {}
    let unchanged = try initial.history(original)
    precondition(unchanged == edits)
    let otherURL = base.appendingPathComponent("second.jpg")
    try (jpg + Data([1])).write(to: otherURL)
    let other = assemble([["", "second.jpg"]], root: base.path)[0].identified(nil)
    try initial.index([other], receipts: [:])
    let renamed = try [original, other].map { shot in
        BatchRow(shot: shot, detail: "", edits: [try initial.change(shot, to: 4, source: "Mac · 多选")])
    }
    selection.history.append(contentsOf: try initial.applyBatch(renamed))
    selection.undo()
    guard initial.unrated(original), initial.unrated(other) else { throw fault("来源文案变化后未整批撤销") }
    print("PASS · offline rating, explicit clear, versioned undo, replay and conflict recovery")
}

private func checkRatingReset(_ base: URL, _ photo: Shot) throws {
    let db = try Ratings(base.appendingPathComponent("rollback.sqlite"))
    try db.index([photo], receipts: [:])
    let ids = Set([db.identity(photo)])
    let journal = db.identities!
    try journal.prepareSharing(ids, legacy: [:])
    try journal.selectRatingService("one")
    let web = try db.change(photo, to: 4, source: "Web")
    var row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(web)) as! [String: Any]
    row["field"] = "rating"
    row["initial"] = false
    let event: [String: Any] = ["actor": "Web", "edit": row, "accepted": true]
    func pull(_ empty: Bool) throws {
        var payload: [String: Any] = ["events": empty ? [] : [event], "reset": true, "receipts": [], "complete": true]
        if !empty { payload["cursor"] = web.id.uuidString }
        let page = try JSONDecoder().decode(RatingPage.self, from: JSONSerialization.data(withJSONObject: payload))
        try journal.receiveRatings(page, after: journal.ratingCursor())
    }
    try pull(false)
    try db.set(photo, 5)
    try db.mark(photo, "favorite", true)
    try pull(true)
    let pending = try journal.pendingRatings(ids)
    guard pending.map({ $0.0.field }) == ["favorite"] else {
        throw fault("服务回滚后重投了其他设备的评分或缺少父版本的本机修改")
    }
    try pull(false)
    let ready = try journal.pendingRatings(ids)
    precondition(ready.count == 2 && ready.allSatisfy { $0.0.source == "Mac" })
    let history = try db.history(photo)
    precondition(history.first == web && db.value(photo) == 5)
    try journal.selectRatingService("two")
    let foreign = try journal.pendingRatings(ids)
    let cursor = try journal.ratingCursor()
    precondition(foreign.isEmpty && cursor == nil)
    try journal.selectRatingService("one")
    try pull(false)
    let restored = try journal.pendingRatings(ids)
    precondition(restored.map { $0.0.id } == ready.map { $0.0.id })
}
