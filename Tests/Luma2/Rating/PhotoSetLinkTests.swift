import AppKit

func checkPhotoSetLinks(_ temporary: URL, jpeg: Data) throws {
    let root = temporary.path.hasPrefix("/private/tmp/") ? dir(String(temporary.path.dropFirst(8))) : temporary
    let base = root.appendingPathComponent("成片归套")
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let model = try db.saveProfile(ModelProfile(cn: "月"))
    func photo(_ name: String, _ outfit: String? = nil, time: String? = "2025:09:01 12:00:00",
               folder: String = "") throws -> Shot {
        let directory = base.appendingPathComponent(folder)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = name + ".jpg"
        try (jpeg + Data((folder + name).utf8)).write(to: directory.appendingPathComponent(file))
        var shot = assemble([["", file]], root: directory.path)[0].identified(nil)
        shot.evidence?.capture = Capture(captured: time)
        try db.index([shot], receipts: [:])
        if let outfit {
            _ = try db.savePerson(.init(frame: db.annotationFrame(shot)!, box: [0,0,1,1], role: .primary,
                                        model: model.id.uuidString, look: outfit), on: shot)
        }
        return shot
    }
    let original = try photo("原片", "白裙"), other = try photo("乙", "蓝裙")
    let companion = try photo("同套", "白裙"), edit = try photo("精修", time: nil)
    var photos = [original, companion, other, edit]
    func open() throws -> (Browser, PhotoSetSession) {
        let browser = try Browser(Ratings(db.url))
        browser.root = base.path
        browser.library = photos
        browser.recount()
        browser.applySearch(PhotoSearch())
        waitForPhotos(browser)
        browser.showPhotoSets()
        guard let sets = browser.workspace?.tool as? PhotoSetSession else { throw fault("未打开套图") }
        let deadline = Date().addingTimeInterval(3)
        while sets.groups == nil && sets.issue.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard !sets.days.isEmpty else { throw fault("套图未加载 · " + sets.issue) }
        return (browser, sets)
    }
    let (client, first) = try open()
    let white = first.groups!.first { $0.photos.count == 2 }!.id
    let blue = first.groups!.first { $0.photos.count == 1 }!.id
    first.organize(first.days[0])
    first.openGroup(white)
    first.toggle(companion)
    first.move(to: blue)
    first.leave()
    try client.linkEdit(edit, to: original)
    let (linked, sets) = try open()
    expect(sets.days.map(\.date) == ["2025-09-01"] &&
           sets.groups?.first(where: { $0.id == white })?.photos.map(\.stem) == ["原片", "精修"] &&
           sets.groups?.first(where: { $0.id == white })?.photos.last?.indexedCaptureDay == nil &&
           linked.editSource(edit)?.id == original.id, "明确关联的成片重开后随原片进入已保护套，沿用原片拍摄日且不写回")
    sets.activate(sets.groups!.firstIndex { $0.id == white }!)
    linked.select(linked.list.firstIndex { $0.id == edit.id }!)
    linked.rate(5)
    expect(linked.db.value(edit) == 5 && linked.db.value(original) == 0, "套内单独打星不串改原片")
    linked.returnToPhotoSets()
    waitForPhotos(linked)
    sets.organize(sets.days[0])
    sets.openGroup(white)
    sets.toggle(edit)
    sets.setCover()
    sets.toggle(original)
    sets.move(to: blue)
    expect(sets.groups?.count == 1 && sets.organizer?.current.id == blue &&
           Set(sets.organizer!.current.photos.map(\.stem)) == ["原片", "精修", "乙", "同套"],
           "只勾选原片移套，关联成片一起移入，清空并隐藏原套")
    sets.undo()
    expect(sets.organizer?.current.cover.id == edit.id && sets.organizer?.current.photos.count == 2,
           "撤销一次同时恢复原片、成片及手选封面")
    sets.toggle(original)
    sets.move(to: blue)
    sets.leave()
    let (restarted, moved) = try open()
    expect(moved.groups?.count == 1 && moved.groups?.first?.photos.count == 4 &&
           restarted.db.value(edit) == 5 && restarted.db.value(original) == 0,
           "重开后跟随移套和两张的独立评分均保留")
    moved.leave()
    let extra = try photo("另套", "绿裙"), crop = try photo("裁切", time: nil)
    let pinned = try photo("先手动归套")
    photos += [extra, crop, pinned]
    let (editor, before) = try open()
    let green = before.groups!.first { $0.photos.count == 1 }!.id
    before.organize(before.days[0])
    before.openGroup(before.organizer!.groups.first(where: \.isPending)!.id)
    before.toggle(pinned)
    before.move(to: green)
    before.leave()
    try editor.linkEdit(pinned, to: original)
    try editor.linkEdit(crop, to: original)
    let (reviewer, manual) = try open()
    manual.organize(manual.days[0])
    manual.openGroup(blue)
    manual.toggle(crop)
    manual.move(to: nil)
    manual.toggle(edit)
    manual.move(to: green)
    manual.leave()
    let (reader, checked) = try open()
    checked.organize(checked.days[0])
    expect(reviewer.editSource(crop)?.id == original.id && checked.days.count == 1 &&
           Set(checked.groups!.first { $0.id == green }!.photos.map(\.stem)) == ["另套", "先手动归套", "精修"] &&
           checked.organizer?.groups.first(where: \.isPending)?.photos.map(\.stem) == ["裁切"] &&
           [edit, pinned, crop].allSatisfy { reader.editSource($0)?.id == original.id },
           "既有手动归属、独立移套和移回待整理均停止跟随，重开后仍保留关联")
    checked.openGroup(blue)
    checked.toggle(original)
    checked.move(to: nil)
    expect(checked.groups?.first { $0.id == green }?.photos.count == 3 &&
           checked.organizer?.groups.first(where: \.isPending)?.photos.count == 2,
           "再次移走原片不会带走人工调整的成片")
    checked.leave()
    let conflict = try photo("跨天成片", time: "2025:09:02 11:00:00")
    photos += [conflict]
    let (linker, ready) = try open()
    ready.leave()
    try linker.linkEdit(conflict, to: other)
    let (review, disputed) = try open()
    expect(disputed.days.first?.date == "2025-09-02" && disputed.days.first?.pending == 1,
           "已关联但原始拍摄日明确矛盾，成片留在其拍摄日待整理")
    disputed.organize(disputed.days[0])
    disputed.preview(conflict)
    expect(review.editSource(conflict)?.id == other.id &&
           disputed.previewReferences.map(\.id) == [other.id],
           "跨日保留关联，放大时提供原片以供核对")
    disputed.closePreview()
    disputed.toggle(conflict)
    disputed.split()
    disputed.leave()
    let (keeper, resolved) = try open()
    resolved.organize(resolved.days[0])
    resolved.preview(conflict)
    expect(resolved.organizer?.current.isPending == false && resolved.previewReferences.map(\.id) == [other.id] &&
           keeper.editSource(conflict)?.id == other.id, "跨日疑点可再次核对，保留手动为成片新建的套图")
    resolved.leave()
    let north = try photo("IMG_1234", "北", folder: "北")
    let south = try photo("IMG_1234", "南", folder: "南")
    let same = try photo("IMG_1234", time: nil, folder: "导出")
    let similar = try photo("IMG_1234-Edit", time: nil)
    let single = try photo("乙-精修", time: nil)
    photos += [north, south, same, similar, single]
    let (unlinked, hints) = try open()
    expect(hints.days.last?.date == nil && hints.days.last?.pending == 3,
           "同名和近似文件名均不能代替明确关联")
    hints.organize(hints.days.last!)
    for shot in [same, similar] {
        hints.preview(shot)
        expect(unlinked.editSource(shot) == nil && Set(hints.previewReferences.map(\.id)) == [north.id, south.id],
               "存在多个可能原片时提供可核对的参考图，不自动指定")
        hints.closePreview()
    }
    hints.preview(single)
    expect(unlinked.editSource(single) == nil && hints.previewReferences.map(\.id) == [other.id],
           "单个近似原片也只推荐")
    hints.leave()
    try unlinked.linkEdit(similar, to: north)
    try unlinked.db.set(similar, 4)
    photos = [similar, south]
    let (offline, temporaryLoss) = try open()
    expect(temporaryLoss.visible == 2 && offline.editSource(similar) == nil && offline.db.value(similar) == 4 &&
           temporaryLoss.days.last?.pending == 1, "原片离线不会改用同名原片，仍可浏览成片并保留评分")
    temporaryLoss.leave()
    let archive = base.appendingPathComponent("归档")
    try fm.createDirectory(at: archive, withIntermediateDirectories: true)
    try fm.moveItem(at: file(north.path(north.main)), to: archive.appendingPathComponent(north.main))
    var relocated = assemble([["", north.main]], root: archive.path)[0].identified(nil)
    relocated.evidence?.capture = north.capture
    try db.index([relocated], receipts: [:])
    let replaced = try photo("IMG_1234", "新", folder: "北/替换")
    let oldPath = file(north.path(north.main))
    try fm.copyItem(at: file(replaced.path(replaced.main)), to: oldPath)
    var swapped = assemble([["", north.main]], root: north.folder)[0].identified(nil)
    swapped.evidence?.capture = north.capture
    try db.index([swapped], receipts: [:])
    photos += [swapped, relocated]
    let (found, restored) = try open()
    expect(found.editSource(similar)?.id == relocated.id && restored.groups?.contains {
        Set($0.photos.map(\.id)) == [relocated.id, similar.id]
    } == true, "原片迁移后按已核验身份找回，旧路径上换图不能继承")
    restored.activate(restored.groups!.firstIndex { $0.photos.count == 2 }!)
    try found.unlinkEdit(similar)
    found.returnToPhotoSets()
    waitForPhotos(found)
    let deadline = Date().addingTimeInterval(3)
    while restored.days.last?.pending != 1 && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(found.db.value(similar) == 4 && restored.visible == 4 && restored.days.last?.pending == 1 &&
           found.editSource(similar) == nil, "套内解除关联后返回列表即更新，成片与评分保留")
    restored.leave()
    let view = try photo("特写")
    photos = [relocated, view]
    try db.peopleSQL("ATTACH DATABASE ? AS features", [base.appendingPathComponent(SemanticIndex.namespace + ".sqlite").path])
    let feature = "0000803f" + String(repeating: "00", count: SemanticEncoder.bytes - 4)
    try db.peopleSQL("INSERT INTO features.image_eg2_560 VALUES('similar',X'\(feature)')")
    for photo in photos {
        try db.peopleSQL("INSERT INTO features.frame_eg2_560 VALUES(?,'similar',X'00')", [photo.frameVersion])
    }
    try db.peopleSQL("DETACH DATABASE features")
    let (viewer, visual) = try open()
    visual.organize(visual.days[0])
    visual.openGroup(visual.organizer!.groups.first(where: \.isPending)!.id)
    visual.preview(view)
    expect(visual.previewReferences.map(\.id) == [relocated.id] && viewer.editSource(view) == nil,
           "只有画面相似时在待整理提示核对，不能自动建立成片关联")
    visual.leave()
    let detail = try photo("二次裁切", time: nil)
    photos += [detail, other]
    let (retoucher, start) = try open()
    start.leave()
    try retoucher.linkEdit(view, to: relocated)
    try retoucher.linkEdit(detail, to: view)
    let (chained, chain) = try open()
    expect(chain.groups?.contains { Set($0.photos.map(\.id)) == [relocated.id, view.id, detail.id] } == true,
           "精修图再裁切仍跟随原片归套")
    chain.organize(chain.days[0])
    chain.openGroup(chain.groups!.first { $0.photos.count == 3 }!.id)
    chain.toggle(relocated)
    chain.move(to: blue)
    expect(chained.editSource(detail)?.id == view.id && chain.groups?.count == 1 &&
           chain.groups?.first?.photos.count == 4, "移动原片连带二次裁切，保留直接关联")
    let undated = try photo("未记录时间", time: nil)
    let dated = try photo("有日期成片", time: "2025:09:05 11:00:00")
    let child = try photo("再裁切", time: nil)
    photos = [undated, dated, child]
    let (datedLinker, beforeLink) = try open()
    beforeLink.leave()
    try datedLinker.linkEdit(dated, to: undated)
    try datedLinker.linkEdit(child, to: dated)
    let (observer, datedSets) = try open()
    expect(datedSets.days.map(\.date) == ["2025-09-05", nil] && datedSets.days.map(\.pending) == [2, 1] &&
           observer.editSource(dated)?.id == undated.id && observer.editSource(child)?.id == dated.id,
           "无日期原片不抹去成片拍摄日，二次裁切沿用中间成片日期等待整理")
    datedSets.leave()
    let export = try photo("封面成片", "新衣"), best = try photo("高星", "新衣")
    let fallback = try photo("候选", "新衣")
    try db.set(best, 4)
    photos = [export, best, fallback, other]
    let (artist, beforeCoverLink) = try open()
    let prior = beforeCoverLink.groups!.first { $0.photos.count == 3 }!.id
    beforeCoverLink.organize(beforeCoverLink.days[0])
    beforeCoverLink.openGroup(prior)
    beforeCoverLink.preview(export)
    beforeCoverLink.setCover()
    beforeCoverLink.leave()
    try artist.linkEdit(export, to: other)
    let (connected, switched) = try open()
    expect(switched.groups?.first { $0.id == prior }?.cover.id == best.id && connected.editSource(export)?.id == other.id,
           "手选封面因明确关联转套后，在原套优先补选高星成员")
    switched.leave()
    try db.set(fallback, 5)
    let (reopenAfterRating, steady) = try open()
    expect(steady.groups?.first { $0.id == prior }?.cover.id == best.id && reopenAfterRating.db.value(fallback) == 5,
           "已关联转套的手选封面应正式补选，重开改分不能改变新封面")
    steady.leave()
    // An old local journal has paths and explicit digests but no library field.
    // It must remain usable in the upgrade library, even after switching away.
    let oldURL = base.appendingPathComponent("old.sqlite")
    let library = UUID()
    do {
        let old = try Ratings(oldURL)
        try old.index([original, edit], receipts: [:])
        try old.identities.prepareSharing([], legacy: [:])
        try old.identities.selectRatingService("first")
        try old.identities.calibrate(library, offset: 0)
        try old.identities.record(PhotoCorrection(date: Date(), copy: PhotoCopy(edit)!,
            action: .link(edit: old.identity(edit), source: old.identity(original), path: original.path(original.main))))
    }
    func reopen(_ service: String, _ id: UUID) throws -> Browser {
        let db = try Ratings(oldURL)
        try db.identities.selectRatingService(service)
        try db.identities.calibrate(id, offset: 0)
        let browser = Browser(db)
        browser.root = base.path
        browser.sharedCheckpoint = LibraryCheckpoint(root: base.path, cursor: "index", total: 2,
            complete: true, lastSync: nil, excluded: [], aiExcluded: [], ratingService: service)
        browser.library = [original, edit]
        browser.recount()
        return browser
    }
    let firstLibrary = try reopen("first", library)
    expect(firstLibrary.editSource(edit)?.id == original.id, "升级后保留原配对图库的本机关联")
    let secondLibrary = try reopen("second", UUID())
    expect(secondLibrary.editSource(edit) == nil, "另一配对图库即使两张照片完全相同也不继承关联")
    let restoredLibrary = try reopen("first", library)
    expect(restoredLibrary.editSource(edit)?.id == original.id, "切回图库保留旧关联")
    try restoredLibrary.unlinkEdit(edit)
    let detached = try reopen("first", library)
    expect(detached.editSource(edit) == nil, "解除记录不能被旧版关联覆盖")
    let legacy = base.appendingPathComponent("local-legacy.sqlite")
    let configured = LibrarySettings()
    defer { configured.save() }
    var settings = configured
    settings.source = base.path
    settings.save()
    do {
        let local = try Ratings(legacy)
        try local.index([original, edit], receipts: [:])
        try local.identities.record(PhotoCorrection(date: Date(), copy: PhotoCopy(edit)!,
            action: .link(edit: local.identity(edit), source: local.identity(original), path: original.path(original.main))))
    }
    func localLibrary(_ path: String) throws -> Browser {
        let reader = try Browser(Ratings(legacy))
        reader.root = path
        reader.library = [original, edit]
        reader.recount()
        return reader
    }
    let matching = try localLibrary(base.path)
    expect(matching.editSource(edit)?.id == original.id, "旧本机关联保留在核实过来源的图库")
    settings.source = base.appendingPathComponent("另一来源").path
    settings.save()
    let switchedLocal = try localLibrary(settings.source)
    expect(switchedLocal.editSource(edit) == nil, "旧本机关联不能跨来源根套用，即使两张照片身份都相同")
    print("PASS · 关联成片归套")
}
