import Foundation

func checkPeople(_ base: URL, jpg: Data) throws {
    let file = base.appendingPathComponent("people.sqlite")
    let db = try Ratings(file)
    let person = base.appendingPathComponent("person.jpg")
    try jpg.write(to: person)
    try Data("RAW".utf8).write(to: base.appendingPathComponent("person.arw"))
    let photo = assemble([["", "person.jpg", "person.arw"]], root: base.path)[0].identified(nil)
    let frame = db.annotationFrame(photo)!
    precondition(photo.personPreview() != nil)
    let model = try db.saveProfile(ModelProfile(cn: "蓝", aliases: "天空、兰", homepage: "", notes: "冬季"))
    try db.cosLibrary.importJSON(Data("""
    [{"type":"作品","id":"w","name":"海"},
     {"type":"角色","id":"c","name":"鱼","links":["w"]},
     {"type":"角色","id":"b","name":"鸟"},
     {"type":"服装","id":"s","name":"银","links":["c"],"style":"私设"}]
    """.utf8))
    let outfit = CosSelection(work: "w", character: "c", costume: "s")
    let principal = Occurrence(frame: frame, box: [0, 0, 0.5, 1], role: .primary,
                               model: model.id.uuidString, look: "银发", session: "冬季", representative: true, cos: outfit)
    let first = try db.savePerson(principal, on: photo)
    let byRole = try db.appearances(for: db.cosLibrary.entries().indexed["c"]!)
    precondition(byRole.map(\.id) == [first.id])
    var unknown = Occurrence(frame: frame, box: [0.5, 0, 1, 1], role: .background)
    let second = try db.savePerson(unknown, on: photo)
    unknown.role = .ignored
    let ignored = try db.savePerson(unknown, on: photo, replacing: second)
    do {
        _ = try db.savePerson(unknown, on: photo, replacing: second)
        preconditionFailure("过期编辑不能覆盖新标注")
    } catch {}
    let saved = try Ratings(file)
    let people = try saved.people(on: photo)
    precondition(Set(people.map(\.version)) == [first.version, ignored.version])
    precondition(people.first { $0.id == second.id }?.person?.model == "")
    let record = try saved.records(for: model.id)
    precondition(record.first?.person == principal && record.first?.source == "Mac")
    let other = try saved.saveProfile(ModelProfile(cn: "白"))
    unknown.model = other.id.uuidString
    unknown.cos = outfit
    let twin = try saved.savePerson(unknown, on: photo, replacing: ignored)
    var next = principal
    next.cos = CosSelection(character: "b")
    let updated = try saved.savePerson(next, on: photo, replacing: first)
    let reopened = try Ratings(file)
    let group = try reopened.people(on: photo)
    precondition(group.first { $0.id == first.id }?.person == next)
    precondition(group.first { $0.id == twin.id }?.person == unknown)
    let subjects = try reopened.personIndex()
    let bound = subjects.matchingSubjects(on: photo, rules: [.model("天空"), .character("鸟")])
    precondition(bound.map(\.id) == [first.id])
    precondition(subjects.matchingSubjects(on: photo, rules: [.costume("银")]).isEmpty)
    let profiles = try reopened.profiles()
    precondition(profiles.filter { $0.profile?.matchesName("天空") == true }.map(\.id) == [model.id])
    precondition(Set(profiles.map(\.id)) == [model.id, other.id])
    for bad in [CosSelection(work: "missing"), CosSelection(character: "w"),
                CosSelection(character: "b", costume: "s")] {
        unknown.cos = bad
        do {
            _ = try reopened.savePerson(unknown, on: photo, replacing: twin)
            preconditionFailure("角色与服装关联错误")
        } catch {}
    }
    var older = next
    older.cos = nil
    older.role = .secondary
    let retained = try reopened.savePerson(older, on: photo, replacing: updated)
    precondition(retained.person?.cos == next.cos, "只改人物不能清除角色")
    try (jpg + Data([123])).write(to: person)
    precondition(photo.personPreview() == nil, "旧索引不能在重配后的 JPG 上画框")
    var shared = photo
    shared.sharedDigests = ["person.jpg": photo.pairedDigest!, "person.arw": photo.evidence!.digest]
    precondition(shared.personPreview() == nil, "共享索引须核对实际配对 JPG")
    let replaced = photo.identified(nil)
    let current = try saved.people(on: replaced)
    precondition(current.isEmpty)
    do {
        _ = try saved.savePerson(principal, on: replaced, replacing: first)
        preconditionFailure("配对 JPG 已变化")
    } catch {}
    let reviewed = Occurrence(frame: db.annotationFrame(replaced)!, box: [0.1, 0.2, 0.3, 0.4],
                          role: .primary, model: model.id.uuidString, cos: outfit)
    _ = try reopened.savePerson(reviewed, on: replaced)
    let history = try reopened.records(for: model.id)
    precondition(history.map(\.person) == [reviewed, retained.person])
    print("PASS · 逐人标注、模特档案、角色服装、离线重开和画面版本")
}

func checkPoseSearch(_ base: URL, jpg: Data) throws {
    let db = try Ratings(base.appendingPathComponent("poses.sqlite"))
    let file = base.appendingPathComponent("双人.jpg")
    try jpg.write(to: file)
    let shot = assemble([["", "双人.jpg"]], root: base.path)[0].identified(nil)
    let frame = db.annotationFrame(shot)!
    let left = try db.savePerson(Occurrence(frame: frame, box: [0,0,0.5,1], role: .primary), on: shot)
    let right = try db.savePerson(Occurrence(frame: frame, box: [0.5,0,1,1], role: .secondary), on: shot)
    func hits(_ include: [PhotoRule], excluding exclude: [PhotoRule] = []) throws -> Bool {
        let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: true,
                                connected: false, filter: .all, search: PhotoSearch(include: include, exclude: exclude))
        return try scope.withPeople(from: db.url).run([shot], keep: nil, flag: StopFlag())?.photos.count == 1
    }
    let shared = try db.confirmPoseTags(["坐姿"], for: left, on: shot, sharing: true)
    try db.confirmPoseTags(["持剑", "举左手"], for: shared, on: shot)
    let privateQuery = PhotoSearch(include: [.pose("持剑")], exclude: [.pose("举右手")])
    for view in [SavedView(name: "本机", search: privateQuery),
                 SavedView(search: PhotoSearch(exclude: [.pose("举左手")]), photo: db.identity(shot))] {
        guard (try? db.saveView(view)) == nil else { throw fault("共享姿势筛选词前需要明确确认") }
    }
    precondition(try! db.savedViews().isEmpty)
    guard try hits([.pose("持剑"), .pose("举左手")]), try !hits([.pose("坐姿")]),
          try !hits([], excluding: [.pose("坐姿")]) else {
        throw fault("仅本机姿势须覆盖共享决定，另一人未知时不能排除坐姿")
    }
    try db.confirmPoseTags([], for: right, on: shot)
    guard try hits([], excluding: [.pose("坐姿")]) else { throw fault("主动否决全部是已知决定") }
    try db.confirmPoseTags(nil, for: shared, on: shot)
    guard try !hits([.pose("持剑")]), try hits([.pose("坐姿")]) else { throw fault("撤回本机恢复共享决定") }
    try db.confirmPoseTags([], for: shared, on: shot)
    guard try !hits([.pose("坐姿")]), try hits([], excluding: [.pose("坐姿")]) else {
        throw fault("本机否决全部须覆盖共享决定")
    }
    try db.confirmPoseTags(nil, for: shared, on: shot)
    let withdrawn = try db.confirmPoseTags(nil, for: shared, on: shot, sharing: true)
    guard try !hits([.pose("坐姿")]), try !hits([], excluding: [.pose("坐姿")]) else {
        throw fault("共享撤回后未知，不能以推算标签补足")
    }
    try db.confirmPoseTags(["举手"], for: withdrawn, on: shot)
    var person = withdrawn.person!
    person.role = .background
    let hidden = try db.savePerson(person, on: shot, replacing: withdrawn)
    guard try !hits([.pose("举手")]) else { throw fault("背景人物不参与筛选") }
    let visible = try db.savePerson(withdrawn.person!, on: shot, replacing: hidden)
    guard try hits([.pose("举手")]) else { throw fault("同一人物恢复为主体时保留决定") }
    person.role = .secondary
    person.box = [0.1,0,0.4,1]
    let moved = try db.savePerson(person, on: shot, replacing: visible)
    guard try !hits([.pose("举手")]) else { throw fault("换框后应重新确认") }
    let back = try db.savePerson(withdrawn.person!, on: shot, replacing: moved)
    guard try !hits([.pose("举手")]), try db.localPoseTags(for: back) == nil else {
        throw fault("重新画回原位置不能复活旧人物框的本机覆盖")
    }
    try db.confirmPoseTags(["扶帽"], for: back, on: shot)
    guard try hits([.pose("扶帽")]) else { throw fault("重新确认后须按新框匹配") }
    try (jpg + Data([31])).write(to: file)
    let newFrame = shot.identified(nil)
    let index = try db.personIndex()
    precondition(index.matchingSubjects(on: newFrame, rules: [.pose("扶帽")]).isEmpty)
    print("PASS · 逐人姿势、仅本机覆盖、否决、撤回、改框与换图")
}

func checkSubjectColors(_ base: URL, jpg: Data) throws {
    let file = base.appendingPathComponent("colors.sqlite")
    let db = try Ratings(file)
    let image = base.appendingPathComponent("pair.jpg")
    try jpg.write(to: image)
    let shot = assemble([["", "pair.jpg"]], root: base.path)[0].identified(nil)
    let frame = db.annotationFrame(shot)!
    let left = try db.savePerson(Occurrence(frame: frame, box: [0, 0, 0.4, 1], role: .primary), on: shot)
    let right = try db.savePerson(Occurrence(frame: frame, box: [0.6, 0, 1, 1], role: .secondary), on: shot)
    var draft = left.person!
    let colors = ManualColors(subject: left.id, hair: ["银", "蓝"], clothing: ["黑", "白"], iris: ["金", "红"])
    draft.colors = colors
    let saved = try db.savePerson(draft, on: shot, replacing: left)
    let pair = try Ratings(file).people(on: shot)
    precondition(saved.base == left.version && saved.version != left.version)
    precondition(pair.first { $0.id == left.id }?.person?.colors == colors)
    precondition(pair.contains(right))
    precondition(saved.person?.cos == nil && saved.person?.model == "")
    var fields = SubjectColorDraft()
    precondition(try! fields.decision(for: left) == nil)
    fields.hair = " 银，蓝 "
    fields.clothing = "黑、白"
    fields.iris = "金, 红"
    precondition(try! fields.decision(for: left) == colors)
    fields = SubjectColorDraft(saved.person?.colors)
    precondition(!fields.hasChanges(from: saved))
    precondition(fields.iris == "金、红")
    fields.hair = "银、银色"
    precondition(fields.hasChanges(from: saved), "即使色名无效，切人前也要保护草稿")
    precondition(SubjectColorDraft().hasChanges(from: saved), "清空未提交时必须保留草稿")
    precondition((try? fields.decision(for: saved)) == nil)
    let withdrawn = try SubjectColorDraft().decision(for: saved)
    precondition(withdrawn == ManualColors(subject: left.id))
    precondition(colors.summary.contains("瞳色 金、红"))
    precondition(withdrawn?.summary == "已撤回")
    // A color in a catalog description belongs to the character. Only a
    // separately authorized occurrence contributes observed reference colors.
    let entry = CosEntry(id: "test", type: .character, name: "鱼", traits: ["绿发"])
    try db.cosLibrary.add(entry)
    try (jpg + Data([1])).write(to: base.appendingPathComponent("ref.jpg"))
    let reference = assemble([["", "ref.jpg"]], root: base.path)[0].identified(nil)
    let baseEdit = try db.savePerson(Occurrence(frame: db.annotationFrame(reference)!, box: [0,0,1,1],
                                              role: .primary, cos: CosSelection(character: entry.id)), on: reference)
    var sample = baseEdit.person!
    sample.colors = ManualColors(subject: baseEdit.id, hair: ["银色"], clothing: ["红"], iris: [])
    let labeled = try db.savePerson(sample, on: reference, replacing: baseEdit)
    try db.authorizeReference(labeled, on: reference, source: "合成测试", access: AnalysisAccess(folders: []))
    let grant = try db.cosLibrary.references().first!
    let comparison = grant.colorEvidence(for: saved)
    precondition(comparison.contains("发色 银色") && comparison.contains("瞳色 未知"))
    precondition(comparison.contains("同色 发色银") && !comparison.contains("绿发"))
    precondition(!grant.colorEvidence(for: right).contains("同色"))
    let unconfirmed = try db.people(on: shot)
    precondition(unconfirmed.contains(saved) && unconfirmed.contains(right))
    _ = try db.savePerson(baseEdit.person!, on: reference, replacing: labeled)
    precondition(try! !db.referenceIsCurrent(grant.subject!))
    var foreign = right.person!
    foreign.colors = colors
    precondition((try? db.savePerson(foreign, on: shot, replacing: right)) == nil, "不能挪用另一人的颜色")
    precondition((try? db.savePerson(draft, on: shot)) == nil, "需要先保存人物框")
    precondition((try? db.savePerson(draft, on: shot, replacing: left)) == nil, "人物版本已过期")
    for bad in [["未知"], ["金", "金色"], ["Blue", "blue"], ["银、灰"], ["/tmp"], ["a1"], Array(repeating: "灰", count: 9)] {
        var invalid = draft
        invalid.colors?.hair = bad
        precondition((try? db.savePerson(invalid, on: shot, replacing: saved)) == nil)
    }
    var older = left.person!
    older.role = .secondary
    let kept = try db.savePerson(older, on: shot, replacing: saved)
    precondition(kept.person?.colors == colors, "只改主次不能抹掉颜色")
    older.role = .ignored
    let hidden = try db.savePerson(older, on: shot, replacing: kept)
    var revised = hidden.person!
    revised.colors?.iris = []
    precondition((try? db.savePerson(revised, on: shot, replacing: hidden)) == nil)
    let visible = try db.savePerson(left.person!, on: shot, replacing: hidden)
    precondition(visible.person?.colors == colors)
    draft.colors?.iris = []
    let changed = try db.savePerson(draft, on: shot, replacing: visible)
    precondition(changed.person?.colors?.iris == [])
    var shifted = changed.person!
    shifted.box = [0.1, 0.1, 0.5, 1]
    let moved = try db.savePerson(shifted, on: shot, replacing: changed)
    precondition(moved.person?.colors == ManualColors(subject: left.id))
    let restored = try db.savePerson(left.person!, on: shot, replacing: moved)
    precondition(restored.person?.colors?.hair == nil, "重新画回旧框也不能恢复旧颜色")
    let reconfirmed = try db.savePerson(draft, on: shot, replacing: restored)
    try (jpg + Data([3])).write(to: image)
    let replacement = shot.identified(nil)
    precondition((try! db.people(on: replacement)).isEmpty)
    precondition((try? db.savePerson(draft, on: replacement, replacing: reconfirmed)) == nil)
    print("PASS · 逐人发色、服装颜色、瞳色与离线重开")
}
