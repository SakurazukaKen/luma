import Foundation

// Exercise the browser's production search boundary without a window, service,
// encoder or mounted library. Each call represents a new submitted search.
func checkColorSearch(_ base: URL) throws {
    let url = base.appendingPathComponent("active/ratings.sqlite")
    let db = try Ratings(url)
    try db.index([], receipts: [:])
    let folder = base.appendingPathComponent("offline").path
    let shot = Shot(folder: folder, stem: "a", files: ["a.jpg"], raw: nil, jpg: "a.jpg",
                    id: folder + "/a", format: "JPG", date: "b",
                    evidence: PhotoEvidence(digest: "first", stamp: nil, changeSeconds: -1, changeNanos: -1))
    let colors: [PhotoRule] = [.hair("银"), .clothing("白"), .iris("金")]
    func hits(_ library: Ratings, _ rules: [PhotoRule], excluding: [PhotoRule] = [],
              any: Bool = false, candidates: Bool = false, photos: [Shot]? = nil, access: AnalysisAccess? = nil) throws -> [String] {
        let search = PhotoSearch(include: rules, exclude: excluding, any: any, candidates: candidates)
        let scope = SearchScope(ratings: RatingSnapshot(library), excluded: [], unified: true,
                                connected: false, filter: .all, search: search)
        let flag = StopFlag()
        let ready = try scope.withPeople(from: library.url, flag: flag)
        guard let result = ready.run(photos ?? [shot], keep: nil, flag: flag, access: access) else {
            throw fault("逐人查询中断")
        }
        return result.photos.map(\.id)
    }

    // A window must not join its old background snapshot with another
    // library's subjects after the directory has been replaced in-place.
    try db.mark(shot, "tag:背景：月亮", true)
    try fm.moveItem(at: db.directory, to: base.appendingPathComponent("previous"))
    let other = try Ratings(url)
    try other.index([], receipts: [:])
    let initial = try other.savePerson(Occurrence(frame: "first", box: [0,0,0.5,1], role: .primary), on: shot)
    var value = initial.person!
    value.colors = ManualColors(subject: initial.id, hair: ["银"], clothing: ["白"], iris: ["金"])
    let moon = colors + [.background("月亮")]
    try other.mark(shot, "tag:背景：月亮", true)
    let before = SearchScope(ratings: RatingSnapshot(other), excluded: [], unified: true, connected: false,
                             filter: .all, search: PhotoSearch(include: moon))
    try other.mark(shot, "tag:背景：月亮", false)
    let gold = try other.savePerson(value, on: shot, replacing: initial)
    if let delayed = try? before.withPeople(from: url),
       delayed.run([shot], keep: nil, flag: StopFlag())?.photos.isEmpty == false {
        throw fault("并发提交后不能拼接已撤回的月亮和新确认的金瞳")
    }
    guard (try? hits(db, colors)) == nil, try hits(other, moon).isEmpty,
          try hits(other, colors) == [shot.id] else { throw fault("原路径换库后不可跨库拼接人物和背景") }
    guard try hits(other, colors, excluding: [.background("花朵")]).isEmpty else {
        throw fault("清空背景后未知，不能证明没有花朵")
    }
    try other.mark(shot, "tag:背景：月亮", true)
    try other.mark(shot, "tag:背景：枫叶", true)
    let both = moon + [.background("枫叶")]
    guard try hits(other, both) == [shot.id], try hits(other, both, excluding: [.iris("蓝")]) == [shot.id],
          try hits(other, both, excluding: [.background("花朵")]) == [shot.id],
          try hits(other, [.hair("银色"), .iris("蓝")], any: true) == [shot.id],
          try hits(other, [.hair("红"), .background("月亮")], any: true) == [shot.id],
          try hits(other, colors, access: AnalysisAccess(folders: [folder])).isEmpty,
          try hits(other, colors, access: AnalysisAccess(folders: [], deleted: [shot.id: ["first": 0]])).isEmpty
    else { throw fault("严格筛选必须沿用背景标注和当前可见范围") }
    var replacement = shot
    replacement.evidence = PhotoEvidence(digest: "new", stamp: nil, changeSeconds: -1, changeNanos: -1)
    guard try hits(other, colors, photos: [replacement]).isEmpty else { throw fault("换图后仍沿用了旧颜色") }
    let paired = Shot(folder: folder, stem: "b", files: ["b.arw", "b.jpg"], raw: "b.arw", jpg: "b.jpg",
                      id: folder + "/b", format: "ARW + JPG", date: "b", evidence: shot.evidence,
                      sharedDigests: ["b.jpg": "pair"])
    guard try hits(other, both, photos: [paired]).isEmpty else { throw fault("另一画面不能借用相同身份的颜色") }
    let pairedBox = try other.savePerson(Occurrence(frame: "first.pair", box: [0,0,1,1], role: .primary), on: paired)
    var pairedPerson = pairedBox.person!
    pairedPerson.colors = ManualColors(subject: pairedBox.id, hair: ["银色", "蓝"], clothing: ["白"], iris: ["金"])
    _ = try other.savePerson(pairedPerson, on: paired, replacing: pairedBox)
    guard try hits(other, both + [.hair("蓝")], photos: [paired]) == [paired.id] else {
        throw fault("配对画面应按本画面的人物观察与共享身份的背景组合")
    }
    let split = PhotoCorrection(date: Date(), copy: PhotoCopy(paired)!, action: .split("local-copy"))
    try other.identities.record(split)
    guard try hits(other, colors, photos: [paired]).isEmpty else { throw fault("拆分后的副本误用原身份的颜色") }
    var unknown = value
    unknown.colors?.iris = []
    let unlabeled = try other.savePerson(unknown, on: shot, replacing: gold)
    guard try hits(other, colors).isEmpty, try hits(other, [], excluding: [.iris("蓝")]).isEmpty,
          try hits(other, [.hair("银")]) == [shot.id] else { throw fault("未知瞳色既不能命中也不能用于排除") }
    let right = try other.savePerson(Occurrence(frame: "first", box: [0.6,0,1,1], role: .secondary), on: shot)
    var black = right.person!
    black.colors = ManualColors(subject: right.id, hair: ["黑"], clothing: ["黑"], iris: ["金"])
    let secondary = try other.savePerson(black, on: shot, replacing: right)
    guard try hits(other, colors).isEmpty, try hits(other, colors, candidates: true).isEmpty,
          try hits(other, [.iris("金"), .background("枫叶")]) == [shot.id],
          try hits(other, [.hair("银")], excluding: [.iris("蓝")]).isEmpty
    else { throw fault("合照不能拼接两人的颜色，次要主体的独立条件应命中") }
    black.role = .background
    _ = try other.savePerson(black, on: shot, replacing: secondary)
    let confirmed = try other.savePerson(value, on: shot, replacing: unlabeled)
    guard try hits(other, both) == [shot.id] else { throw fault("新标注应立即可用") }
    value.colors = ManualColors(subject: confirmed.id)
    _ = try other.savePerson(value, on: shot, replacing: confirmed)
    guard try hits(other, [.iris("金")]).isEmpty, try hits(Ratings(url), [.hair("银")]).isEmpty,
          try hits(other, [], excluding: [.iris("蓝")]).isEmpty else { throw fault("撤回应立即生效，重开不能复活") }

    let disagree = RatingChange(id: UUID(), photo: "first", base: [], source: "Web",
        before: RatingState(choices: [:]), after: RatingState(choices: ["Web": 0]), undoOf: nil, field: "tag:背景：枫叶")
    try other.apply(disagree)
    let hair = [PhotoRule.hair("银")]
    var restored = value
    restored.colors = gold.person!.colors
    let previous = try other.people(on: shot).first { $0.id == gold.id }!
    _ = try other.savePerson(restored, on: shot, replacing: previous)
    guard try hits(other, both).isEmpty, try hits(other, hair, excluding: [.background("枫叶")]).isEmpty,
          try hits(other, moon) == [shot.id] else { throw fault("背景冲突需逐项保留未知") }

    // Simulate staged Web pages on the production sync journal's independent
    // connection. Publish only complete pages and never use contested edits.
    let local = try Ratings(base.appendingPathComponent("synced/ratings.sqlite"))
    try local.index([], receipts: [:])
    let journal = try SyncJournal(local.url, access: .people)
    var state = try journal.preparePeople(service: "A")
    let id = UUID()
    func web(_ person: Occurrence, after prior: PeopleEdit? = nil) -> PeopleEdit {
        PeopleEdit(id: id, version: UUID(), base: prior?.version, profile: nil, person: person, source: "Web")
    }
    var person = Occurrence(frame: "first", box: [0,0,1,1], role: .primary)
    let original = web(person)
    try journal.stagePeople([original], reset: false)
    state = try journal.publishPeople(after: state, replacement: "A", flag: StopFlag())
    person.colors = ManualColors(subject: id, hair: ["银"], clothing: ["白"], iris: ["金"])
    let imported = web(person, after: original)
    try journal.stagePeople([imported], reset: false)
    guard try hits(local, colors).isEmpty else { throw fault("未提交的同步页不可见") }
    state = try journal.publishPeople(after: state, replacement: nil, flag: StopFlag())
    guard try hits(local, colors) == [shot.id] else { throw fault("同步新标注后应立即可见") }
    var edit = person
    edit.colors?.iris = ["蓝"]
    let pending = try local.savePerson(edit, on: shot, replacing: imported)
    guard try hits(local, colors).isEmpty, try hits(local, [.iris("蓝")]) == [shot.id] else {
        throw fault("本机待同步的人工标注应立即生效")
    }
    let remote = web(person, after: imported)
    try journal.stagePeople([remote], reset: false)
    state = try journal.publishPeople(after: state, replacement: nil, flag: StopFlag())
    guard try hits(local, colors).isEmpty, try hits(local, [.iris("蓝")]).isEmpty,
          try hits(local, [], excluding: [.iris("红")]).isEmpty else { throw fault("冲突中的两支均不能作为证据") }
    try local.resolvePeople(pending, against: remote, keepLocal: false)
    guard try hits(local, colors) == [shot.id] else { throw fault("冲突解决后应重新匹配") }
    _ = try journal.publishPeople(after: state, replacement: "B", flag: StopFlag())
    guard try hits(local, colors).isEmpty, try hits(local, [], excluding: [.iris("红")]).isEmpty else {
        throw fault("更换服务后旧标注待核对，不能继续用于搜索")
    }
    print("PASS · 逐人颜色、组合背景、并发提交、共享冲突和可见范围")
}
