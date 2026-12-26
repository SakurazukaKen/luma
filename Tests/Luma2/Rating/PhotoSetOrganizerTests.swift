import AppKit

func checkPhotoSetOrganizer(_ temporary: URL, jpeg: Data) throws {
    let root = temporary.path.hasPrefix("/private/tmp/") ? dir(String(temporary.path.dropFirst(8))) : temporary
    let base = root.appendingPathComponent("整理当天")
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let model = try db.saveProfile(ModelProfile(cn: "夏日"))
    func photo(_ name: String, _ minute: Int, _ outfit: String = "", stars: Int = 0, day: Int = 9) throws -> Shot {
        let file = name + ".jpg"
        try (jpeg + Data(name.utf8)).write(to: base.appendingPathComponent(file))
        var shot = assemble([["", file]], root: base.path)[0].identified(nil)
        shot.evidence?.capture = Capture(captured: String(format: "2025:03:%02d 09:%02d:00", day, minute))
        try db.index([shot], receipts: [:])
        if !outfit.isEmpty {
            _ = try db.savePerson(.init(frame: db.annotationFrame(shot)!, box: [0,0,1,1], role: .primary,
                                        model: model.id.uuidString, look: outfit), on: shot)
        }
        if stars > 0 { try db.set(shot, stars) }
        return shot
    }
    let red = try photo("红一", 0, "红裙", stars: 5), blue = try photo("蓝", 1, "蓝裙")
    let waiting = try photo("路人", 2), later = try photo("红二", 3, "红裙")
    let tomorrow = try photo("明天", 0, day: 10)
    var inventory = [later, tomorrow, waiting, blue, red]
    func open(_ search: PhotoSearch = PhotoSearch()) throws -> (Browser, PhotoSetSession) {
        let browser = try Browser(Ratings(db.url))
        browser.root = base.path
        browser.library = inventory
        browser.recount()
        browser.applySearch(search)
        waitForPhotos(browser)
        browser.showPhotoSets()
        guard let session = browser.workspace?.tool as? PhotoSetSession else { throw fault("套图未打开") }
        let deadline = Date().addingTimeInterval(3)
        while session.groups == nil && session.issue.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard !session.days.isEmpty else { throw fault("未显示日期线 · " + session.issue) }
        return (browser, session)
    }
    let (browser, session) = try open(PhotoSearch(include: [.filename("红一.jpg")]))
    expect(session.groups?.count == 1, "只展示搜索命中的卡片")
    session.organize(session.days[0])
    guard let day = session.organizer else { throw fault("日期线未打开当天整理") }
    expect(day.groups.map { $0.photos.map(\.stem) } == [["红一", "红二"], ["蓝"], ["路人"]] &&
           day.current.name == "套图 01", "整理按拍摄顺序展开全天可浏览成员，包含未命中的套图和待整理")
    session.openGroup(day.groups[1].id)
    session.activate(0)
    expect(session.organizer?.current.photos.map(\.stem) == ["蓝"] && browser.setPicker == nil,
           "整理时左栏切套不会进入标准选图")

    func key(_ code: UInt16, in target: Browser = browser) {
        target.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
    }
    session.openGroup(day.groups[0].id)
    session.preview(red)
    key(123)
    expect(session.organizer?.viewing?.id == later.id && session.organizer?.selected.isEmpty == true,
           "点图放大、方向键在当前套循环，不误勾选")
    key(53)
    session.toggle(red)
    session.toggle(later, extending: true)
    expect(session.organizer?.viewing == nil && session.organizer?.selected == [red.cacheID, later.cacheID],
           "关闭大图后 Shift 沿拍摄顺序连选，不包括穿插的另一套")
    session.openGroup(day.groups[2].id)
    expect(session.organizer?.selected.isEmpty == true, "切换待整理清空原套的勾选")
    browser.selectAll(nil)
    expect(session.organizer?.selected == [waiting.cacheID] && browser.batchSelection.isEmpty, "全选仅勾选当前组")
    key(53)
    expect(session.organizer?.selected.isEmpty == true, "Esc 先取消勾选")
    key(53)
    expect(session.organizer == nil && browser.workspace?.tool === session && session.groups?.first?.id == day.current.id,
           "Esc 回到原来的搜索命中卡片")
    session.leave()

    let third = try photo("红三", 4, "红裙", stars: 2)
    let fourth = try photo("红四", 5, "红裙", stars: 4)
    let fifth = try photo("红五", 6, "红裙", stars: 5)
    let night = try photo("夜", 7, "红裙", day: 11)
    inventory += [night, third, fourth, fifth]
    try db.mark(fifth, "album:备选", true)
    let (client, sets) = try open()
    let anchor = sets.groups![sets.coverIndex].id
    sets.organize(sets.days[2])
    guard let source = sets.organizer, let another = sets.groups?.first else { throw fault("缺少同日整理") }
    let redID = source.current.id, blueID = source.groups[1].id
    expect(source.current.cover.id == red.id, "原封面应为五星")
    sets.toggle(red)
    sets.toggle(fifth)
    sets.move(to: another.id)
    expect(sets.organizer?.selected.count == 2 && sets.groups?.first?.photos.count == 1, "不可移到其他拍摄日")
    sets.move(to: blueID)
    expect(sets.organizer?.groups.map { $0.photos.map(\.stem) } ==
           [["红一", "蓝", "红五"], ["红二", "红三", "红四"], ["路人"]] &&
           sets.organizer?.current.id == redID && sets.organizer?.selected.isEmpty == true,
           "批量移图后按首拍重排，原套仍有成员时留在原套，每张只出现一次")
    key(53, in: client)
    expect(sets.groups?.map(\.cover.stem) == ["夜", "蓝", "红四"] &&
           sets.groups?.map { $0.previews.map(\.stem) } == [[], ["红一", "红五"], ["红二", "红三"]] &&
           sets.days.last?.total == 7 && sets.groups?[sets.coverIndex].id == anchor, "返回列表保留目标封面并按星级补选源套封面，刷新两边预览和张数")
    let bytes = try Data(contentsOf: file(fifth.path(fifth.main)))
    let unchanged = try client.db.people(on: fifth).first?.person?.look == "红裙"
    expect(client.db.value(fifth) == 5 && client.db.collections(fifth) == ["album:备选"] && unchanged &&
           bytes == jpeg + Data("红五".utf8), "移图不改原片、评分、相册和人物标注")
    sets.organize(sets.days[2])
    sets.openGroup(redID)
    sets.toggle(third)
    sets.move(to: nil)
    expect(sets.organizer?.groups.last?.photos.map(\.stem) == ["路人", "红三"], "单张移回待整理")
    sets.leave()

    let added = try photo("红六", 8, "红裙"), fresh = try photo("绿一", 9, "绿裙")
    inventory += [added, fresh]
    let (newClient, reopened) = try open()
    reopened.organize(reopened.days[2])
    expect(reopened.organizer?.groups.map { $0.photos.map(\.stem) } ==
           [["红一", "蓝", "红五"], ["红二", "红四"], ["绿一"], ["路人", "红三", "红六"]] &&
           reopened.groups?.map(\.cover.stem) == ["夜", "蓝", "红四", "绿一"],
           "重开后已调整的两套保留成员与封面，新增仅待确认，其他造型照常自动归套")
    let pending = reopened.organizer!.groups.last!
    reopened.openGroup(pending.id)
    expect(pending.recommendations[added.cacheID] == redID && pending.recommendations[third.cacheID] == nil,
           "只为新候选提示目标套，手动移出的照片不再自动回流")
    reopened.toggle(added)
    expect(reopened.organizer?.recommendedTarget?.id == redID, "选中候选后可直接接受同一目标套")
    reopened.acceptRecommendation()
    key(53, in: newClient)
    expect(reopened.groups?[2].photos.map(\.stem) == ["红二", "红四", "红六"], "接受建议后才加入")
    reopened.organize(reopened.days[2])
    reopened.openGroup(redID)
    newClient.selectAll(nil)
    reopened.move(to: nil)
    expect(reopened.groups?.count == 3 && reopened.organizer?.current.isPending == true &&
           reopened.organizer?.current.photos.count == 5, "移空后隐藏原套并切至待整理")
    reopened.undo()
    expect(reopened.organizer?.current.id == redID && reopened.organizer?.current.cover.id == fourth.id &&
           reopened.organizer?.current.photos.map(\.stem) == ["红二", "红四", "红六"],
           "一次撤销还原整批选择、原封面和正在核对的套图")
    key(53, in: newClient)
    reopened.undo()
    expect(reopened.organizer == nil && reopened.groups?[2].photos.map(\.stem) == ["红二", "红四"] &&
           reopened.days.last?.pending == 3, "返回套图列表后可接续撤销前一个操作，保留界面位置")
    reopened.leave()

    let (verifier, restored) = try open()
    restored.organize(restored.days[2])
    expect(restored.organizer?.groups.last?.recommendations[added.cacheID] == redID &&
           restored.groups?[2].cover.id == fourth.id && verifier.setPicker == nil,
           "重开仍保留撤销后的归属、建议、保护和封面")
    restored.openGroup(redID)
    restored.toggle(fourth)
    restored.move(to: blueID)
    let (concurrent, edited) = try open()
    edited.organize(edited.days[2])
    edited.openGroup(blueID)
    edited.toggle(blue)
    edited.move(to: nil)
    restored.undo()
    expect(restored.notice.contains("无法撤销"), "另一会话调整过同一套的封面后，拒绝过期撤销")
    restored.leave()
    edited.leave()
    expect(concurrent.setPicker == nil, "整理冲突不应打开标准选片")
    let (reader, stale) = try open()
    stale.organize(stale.days[2])
    expect(stale.organizer?.groups.map { $0.photos.map(\.stem) } ==
           [["红一", "红四", "红五"], ["红二"], ["绿一"], ["蓝", "路人", "红三", "红六"]] &&
           stale.groups?.map(\.cover.stem) == ["夜", "红一", "红二", "绿一"] && reader.setPicker == nil,
           "即使另一会话只改了目标套，过期撤销也不能部分回滚源套或照片")
    stale.leave()

    // Refresh the evidence behind every red suggestion, including the cover
    // and previously rejected photos. The unedited green look can still grow.
    for shot in [red, later, third, fourth, fifth, added] {
        let saved = try db.people(on: shot).first!
        var updated = saved.person!
        updated.look = "绿裙"
        _ = try db.savePerson(updated, on: shot, replacing: saved)
    }
    let (freshClient, refreshed) = try open(PhotoSearch(include: [.filename("红二.jpg")]))
    refreshed.organize(refreshed.days[0])
    expect(refreshed.organizer?.groups.map { $0.photos.map(\.stem) } ==
           [["红一", "红四", "红五"], ["红二"], ["红六", "绿一"], ["蓝", "路人", "红三"]],
           "刷新标注后保护两套的成员，手动移出不回流，未整理的绿裙仍可自动改善")
    refreshed.openGroup(redID)
    refreshed.toggle(later)
    refreshed.move(to: blueID)
    key(53, in: freshClient)
    expect(refreshed.groups?.map(\.id) == [blueID] && refreshed.days[0].total == 4,
           "移空搜索命中的原套后，原入口转为命中新套并按整套计数")
    refreshed.activate(0)
    expect(freshClient.list.map(\.stem) == ["红一", "红二", "红四", "红五"],
           "整理后点击封面从新归属进入整套选片")
    freshClient.returnToPhotoSets()
    refreshed.leave()
    let (temporaryClient, onlyPending) = try open()
    onlyPending.organize(onlyPending.days[0])
    onlyPending.toggle(night)
    onlyPending.move(to: nil)
    expect(onlyPending.organizer?.groups.count == 1 && onlyPending.organizer?.current.isPending == true &&
           onlyPending.days[0].cards.isEmpty && onlyPending.days[0].pending == 1,
           "只有一套且没有待整理的日期可移空并保留日期线")
    onlyPending.undo()
    expect(onlyPending.organizer?.current.cover.id == night.id, "撤销恢复移空的套图")
    onlyPending.preview(night)
    let page = try BinEntry.deletion([night], expected: [:])
    try page.store(in: temporaryClient.db.directory.appendingPathComponent("Recycle"))
    onlyPending.checkAccess()
    expect(onlyPending.organizer == nil && onlyPending.groups == nil && !onlyPending.canUndo,
           "授权外的缓存不能通过大图、待整理或撤销再次展示")
    onlyPending.leave()
    // An earlier import can change the first photo used to identify the
    // suggestion. Reopen without the previous day's in-memory suggestions.
    let automatic = try (0..<4).map { try photo("秋\($0)", $0, day: 12) }
    var closeUp = try photo("特写", 0, day: 12)
    closeUp.evidence?.capture = Capture(captured: "2025:03:12 09:00:30")
    let index = try SemanticIndex(directory: base)
    var portrait = [Float](repeating: 0, count: 512)
    portrait[0] = 1
    let face = FaceDetection(box: [0.1,0.1,0.5,0.5], eyes: [[0.2,0.2],[0.4,0.2]], confidence: 0.95, vector: portrait)
    let october = try (0..<4).map { try photo("补拍\($0)", $0, day: 16) }
    let remain = try photo("仍待核对", 8, day: 12)
    inventory = automatic + [remain]
    let (activeReader, inProgress) = try open()
    inProgress.organize(inProgress.days[0])
    inProgress.toggle(remain)
    expect(inProgress.days.first?.pending == 5, "没有结果时同日照片仍待整理")
    for shot in automatic + october {
        try index.analyzeFaces(shot, access: AnalysisAccess(folders: []), detect: { _ in [face] }, authorized: { true })
    }
    try db.peopleSQL("ATTACH DATABASE ? AS features", [base.appendingPathComponent(SemanticIndex.namespace + ".sqlite").path])
    let featureBytes = "0000803f" + String(repeating: "00", count: SemanticEncoder.bytes - 4)
    try db.peopleSQL("INSERT INTO features.image_eg2_560 VALUES('view',X'\(featureBytes)')")
    for shot in automatic + october + [closeUp] {
        try db.peopleSQL("INSERT INTO features.frame_eg2_560 VALUES(?,'view',X'00')", [shot.frameVersion])
    }
    try db.peopleSQL("DETACH DATABASE features")
    inProgress.refreshCovers()
    let analyzedBy = Date().addingTimeInterval(2)
    while inProgress.groups?.isEmpty == true && Date() < analyzedBy {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(inProgress.groups?.first?.photos.count == 4 && inProgress.days.first?.pending == 1 &&
           inProgress.organizer?.selected == [remain.cacheID] && activeReader.semanticTask == nil,
           "停留在当天整理时补齐已授权索引，自动更新建议并保留仍可见勾选，不启动模型")
    inProgress.leave()
    inventory = Array(october.dropFirst())
    let (maker, hand) = try open()
    hand.organize(hand.days[0])
    hand.preview(october[2])
    hand.setCover()
    let pinned = hand.groups!.first!.id
    hand.leave()
    inventory = [try photo("空段", 6, day: 16)]
    let (emptyClient, empty) = try open()
    empty.leave()
    inventory = october
    let (receiver, received) = try open()
    expect(received.groups?.map(\.id) == [pinned] && received.groups?.first?.photos.count == 4 &&
           received.groups?.first?.cover.id == october[2].id && maker.workspace == nil &&
           emptyClient.workspace == nil && receiver.setPicker == nil,
           "手选主图后重新打开并加入拍得更早的成员，整套沿用标识且不孤立手选封面")
    received.leave()
    inventory = [automatic[0], closeUp, automatic[1]]
    let (zoomClient, zoom) = try open()
    zoom.organize(zoom.days[0])
    zoom.preview(closeUp)
    expect(zoom.previewReferences.map(\.stem) == ["秋0", "秋1"] && zoomClient.setPicker == nil,
           "整理时放大特写，可核对作为建议依据的前后两张照片")
    zoom.leave()
    inventory = Array(automatic.suffix(2))
    let (firstClient, first) = try open()
    first.organize(first.days[0])
    guard let original = first.groups?.first?.id else { throw fault("缺少直接命中的自动套") }
    first.toggle(automatic[2])
    first.move(to: nil)
    first.leave()
    inventory = [try photo("缺线索", 5, day: 12)]
    let (blankClient, blank) = try open()
    blank.leave()
    inventory = automatic
    let (nextClient, second) = try open()
    second.organize(second.days[0])
    expect(second.groups?.map(\.id) == [original] && second.groups?.first?.cover.id == automatic[3].id &&
           second.organizer?.groups.last?.recommendations[automatic[0].cacheID] == original &&
           second.organizer?.groups.last?.photos.count == 3,
           "重新分析时新增更早的照片不能另起一套或自动并入，按原来保留的成员给出推荐")
    second.leave()
    expect([firstClient, blankClient, nextClient].allSatisfy { $0.workspace == nil }, "独立重开整理会话")
    print("PASS · 日期线整理、选区、移图、重开和建议、封面补选、连续撤销、冲突与回收")

    let morning = try photo("清晨", 0, stars: 2, day: 13)
    let noon = try photo("正午", 1, stars: 5, day: 13)
    inventory = [noon, morning]
    let (creator, firstSet) = try open()
    firstSet.organize(firstSet.days[0])
    expect(firstSet.groups?.isEmpty == true && firstSet.organizer?.current.isPending == true,
           "只有待整理照片的日期可以直接进入整理")
    creator.selectAll(nil)
    firstSet.split()
    expect(firstSet.organizer?.current.photos.map(\.stem) == ["清晨", "正午"] &&
           firstSet.organizer?.current.isPending == false && firstSet.organizer?.selected.isEmpty == true,
           "待整理可以全选建立第一套，移空后直接核对新套")
    firstSet.backToWall()
    expect(firstSet.days[0].pending == 0 && firstSet.days[0].total == 2 && firstSet.days[0].cards.count == 1 &&
           firstSet.groups?.first?.cover.id == noon.id, "首次建套更新日期线，自动选用最高星主图")
    firstSet.activate(0)
    expect(creator.setPicker != nil && creator.list.map(\.stem) == ["清晨", "正午"], "点新套封面进入标准选图")
    creator.returnToPhotoSets()
    firstSet.undo()
    expect(firstSet.groups?.isEmpty == true && firstSet.days[0].pending == 2,
           "整批撤销建套后只保留原日期和待整理照片")
    firstSet.leave()

    let start = try photo("晨光", 0, "白裙", stars: 2, day: 14)
    let coat = try photo("外套", 1, "西装", stars: 3, day: 14)
    let front = try photo("正面", 2, "白裙", stars: 5, day: 14)
    let back = try photo("背面", 3, "白裙", day: 14)
    let profile = try photo("侧面", 4, "白裙", stars: 4, day: 14)
    let hat = try photo("帽子", 5, "衬衫", day: 14)
    let prior = try photo("前日", 1, "白裙", day: 13)
    inventory = [hat, start, front, coat, back, profile, prior]
    let (splitClient, split) = try open()
    let oldIDs = split.groups!.map(\.id)
    let originalID = oldIDs[0]
    split.organize(split.days[0])
    split.selectAll()
    split.split()
    expect(!split.canUndo && split.organizer?.selected.count == 4, "不能将原套全选后拆为新套")
    split.clearSelection()
    split.toggle(start)
    split.toggle(front)
    split.split()
    expect(split.organizer?.current.id == originalID && split.organizer?.selected.isEmpty == true &&
           split.organizer?.groups.map { $0.photos.map(\.stem) } == [["晨光", "正面"], ["外套"], ["背面", "侧面"], ["帽子"]],
           "拆出部分照片后留在原套，按首拍时间重排，穿插的套图保持原归属")
    split.backToWall()
    expect(split.days.map(\.total) == [6, 1] && split.days.map { $0.cards.count } == [4, 1] &&
           split.groups?.map(\.cover.stem) == ["正面", "外套", "侧面", "帽子", "前日"] &&
           split.groups?[2].previews.map(\.stem) == ["背面"], "移出封面后两套独立选择最高星主图并刷新预览")
    let splitID = split.groups![0].id
    expect(!oldIDs.contains(splitID), "拆出的新套有独立标识")
    split.activate(0)
    expect(splitClient.list.map(\.stem) == ["晨光", "正面"], "点拆出套的封面只选新成员")
    splitClient.returnToPhotoSets()
    split.undo()
    expect(split.groups?.map(\.id) == oldIDs && split.groups?.first?.cover.id == front.id &&
           split.groups?.first?.photos.count == 4, "一次撤销拆分后同时恢复成员、顺序和原封面")
    split.leave()

    let (mergeClient, merged) = try open()
    merged.organize(merged.days[0])
    let coatID = oldIDs[1]
    merged.merge(into: oldIDs[3])
    merged.merge(into: originalID)
    expect(!merged.canUndo && merged.groups?.map(\.id) == oldIDs, "整套合并拒绝跨日和当前套")
    merged.merge(into: coatID)
    expect(merged.organizer?.current.id == coatID && merged.organizer?.current.cover.id == coat.id &&
           merged.organizer?.current.photos.map(\.stem) == ["晨光", "外套", "正面", "背面", "侧面"] &&
           merged.organizer?.groups.count == 2, "整套合并后直接核对目标套，时间穿插的成员只出现一次，保留目标主图")
    merged.backToWall()
    expect(merged.days.map { $0.cards.count } == [2, 1] && merged.groups?.map(\.cover.stem) == ["外套", "帽子", "前日"] &&
           merged.groups?.first?.previews.map(\.stem) == ["晨光", "正面", "背面", "侧面"],
           "隐藏移空的原套并更新日期线、主图及预览")
    merged.activate(0)
    expect(mergeClient.list.map(\.stem) == ["晨光", "外套", "正面", "背面", "侧面"], "合并后目标封面进入完整选片范围")
    mergeClient.returnToPhotoSets()
    merged.organize(merged.days[0])
    merged.undo()
    expect(merged.organizer?.current.id == originalID && merged.groups?.map(\.id) == oldIDs &&
           merged.groups?.map(\.cover.stem) == ["正面", "外套", "帽子", "前日"] &&
           merged.groups?.map { $0.photos.count } == [4, 1, 1, 1], "撤销合并恢复两套的成员、顺序、封面和当前整理位置")
    merged.leave()

    let (editor, revised) = try open()
    revised.organize(revised.days[0])
    revised.toggle(start)
    revised.toggle(front)
    revised.split()
    let keptID = revised.groups![0].id
    revised.openGroup(coatID)
    revised.merge(into: originalID)
    let sourceBytes = try Data(contentsOf: file(front.path(front.main)))
    let targetBytes = try Data(contentsOf: file(coat.path(coat.main)))
    expect(editor.db.value(front) == 5 && editor.db.value(coat) == 3 &&
           sourceBytes == jpeg + Data("正面".utf8) && targetBytes == jpeg + Data("外套".utf8),
           "拆分和合并均不改动原片与评分")

    let newSuit = try photo("西服", 7, "西装", day: 14)
    let newShirt = try photo("短袖", 8, "衬衫", day: 14)
    inventory += [newSuit, newShirt]
    let (otherEditor, reopening) = try open()
    reopening.organize(reopening.days[0])
    expect(reopening.groups?.map(\.id) == [keptID, originalID, oldIDs[2], oldIDs[3]] &&
           reopening.groups?.map(\.cover.stem) == ["正面", "侧面", "帽子", "前日"] &&
           reopening.organizer?.groups.map { $0.photos.map(\.stem) } ==
           [["晨光", "正面"], ["外套", "背面", "侧面"], ["帽子", "短袖"], ["西服"]],
           "重开与重评后保留拆合结果，未整理的套仍能自动接收新成员")
    reopening.openGroup(reopening.organizer!.groups.last!.id)
    reopening.toggle(newSuit)
    expect(reopening.organizer?.recommendedTarget?.id == originalID,
           "原套被合并后，同造型新片只推荐到合并后的目标套")
    reopening.openGroup(originalID)
    reopening.toggle(back)
    reopening.setCover()
    revised.undo()
    expect(revised.notice.contains("无法撤销") && otherEditor.setPicker == nil,
           "其他会话已更换合并目标的封面，整批拒绝过期撤销")
    reopening.leave()
    revised.leave()
    let (lastReader, checked) = try open()
    expect(checked.groups?.map(\.cover.stem) == ["正面", "背面", "帽子", "前日"] &&
           checked.groups?[1].photos.map(\.stem) == ["外套", "背面", "侧面"] && lastReader.setPicker == nil,
           "过期撤销不恢复空套，也不会回滚任何成员或覆盖后选的封面")
    checked.leave()

    let available = try photo("可见", 0, "晚装", stars: 5, day: 15)
    let missing = try photo("离线", 1, "晚装", stars: 3, day: 15)
    try fm.moveItem(at: file(missing.path(missing.main)), to: base.appendingPathComponent("暂时离线"))
    inventory = [available, missing]
    let (offlineClient, offline) = try open()
    offline.organize(offline.days[0])
    offline.toggle(available)
    offline.split()
    expect(offline.groups?.map(\.cover.id) == [available.id, missing.id] &&
           offline.groups?.last?.previews.isEmpty == true && offlineClient.setPicker == nil,
           "拆出唯一可展示的照片后，剩余成员暂时离线，原套不再显示已拆出的封面或预览")
    offline.leave()
    inventory = try [
        photo("甲一", 0, "红裙，淡妆", day: 17), photo("甲二", 1, "红裙、盘发", day: 17),
        photo("甲三", 2, "白裙，淡妆", day: 17), photo("甲四", 3, "淡妆", day: 17),
        photo("甲五", 4, "淡妆", day: 17), photo("甲六", 5, "红色", day: 17)
    ]
    let (outfitClient, outfits) = try open()
    expect(outfits.groups?.map { $0.photos.map(\.stem) } == [["甲一", "甲二"], ["甲三"]] &&
           outfits.days.first?.pending == 3 && outfitClient.setPicker == nil,
           "只改妆发而主衣物相同仍同套，相同妆容换裙另成一套，仅妆发或颜色待整理")
    outfits.leave()

    let freshURL = base.appendingPathComponent("新文件.jpg")
    try jpeg.write(to: freshURL)
    let unverified = assemble([["", freshURL.lastPathComponent]], root: base.path)[0].browsed(nil)
    inventory = [unverified]
    let (firstTime, unsorted) = try open()
    unsorted.organize(unsorted.days[0])
    firstTime.selectAll(nil)
    unsorted.split()
    let until = Date().addingTimeInterval(3)
    while unsorted.groups?.isEmpty == true && Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard let made = unsorted.groups?.first else { throw fault("首次浏览建套失败 · " + unsorted.notice) }
    unsorted.leave()
    let confirmed = try unverified.identifiedForAction()
    try db.index([confirmed], receipts: [:])
    inventory = [confirmed]
    let (afterCheck, confirmedSets) = try open()
    expect(confirmedSets.groups?.first?.id == made.id && confirmedSets.groups?.first?.cover.id == confirmed.id &&
           afterCheck.db.value(confirmed) == 0, "首次浏览建套，核验身份并重开后保留归属和封面")
    confirmedSets.leave()
    try (jpeg + Data("替换".utf8)).write(to: freshURL)
    inventory = [try unverified.browsed(nil).identifiedForAction()]
    let (nextTime, replacedFile) = try open()
    expect(replacedFile.groups?.isEmpty == true && replacedFile.days.first?.pending == 1 &&
           nextTime.setPicker == nil, "原路径换图不能继承未核验时建立的套图")
    replacedFile.leave()
    print("PASS · 待整理建套、拆分、合并、选片范围、整批撤销、重开重评及离线占位")
}
