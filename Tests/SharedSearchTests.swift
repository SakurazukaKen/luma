import Foundation

func checkSharedSearch(_ base: URL) throws {
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    try db.index([], receipts: [:])
    func shared(_ folder: String, _ name: String, _ revision: Int) throws -> Shot {
        let path = base.appendingPathComponent(folder)
        try fm.createDirectory(at: path, withIntermediateDirectories: true)
        let file = name + ".arw"
        try Data(name.utf8).write(to: path.appendingPathComponent(file))
        var shot = assemble([[folder, file]], root: base.path)[0].identified(nil)
        shot.sharedRevision = revision
        shot.sharedDigests = [file: shot.evidence!.digest]
        return shot
    }
    let a = try shared("a", "x", 1), m = try shared("m", "y", 2), z = try shared("z", "x", 3)
    try db.set(a, 4)
    try db.set(m, 4)
    var scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false, connected: false,
                            filter: .four, search: PhotoSearch(), order: .descending, sharedRoot: base.path)
    let hits = scope.run([a, m, z], keep: nil, flag: StopFlag(), resume: db.identity(a))
    guard hits?.photos.map(\.id) == [z.id, m.id], hits?.selected == 0, hits?.counts.offline == 2 else {
        throw fault("共享四星相册应按身份展示 z/x、m/y，并恢复 x")
    }
    scope.order = .ascending
    let ascending = scope.run([z, a, m], keep: a.id, flag: StopFlag())
    guard ascending?.photos.map(\.id) == [m.id, z.id], ascending?.selected == 1 else {
        throw fault("路径升序仍展示同一副本，重建列表时应保留此前副本所在的照片身份")
    }
    let unified = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: true, connected: true,
                              filter: .four, search: PhotoSearch(), order: .descending)
    let regrouped = unified.run([a, m, z], keep: a.id, flag: StopFlag())
    guard regrouped?.photos.map(\.id) == [z.id, m.id], regrouped?.selected == 0 else {
        throw fault("全库内同一照片改用另一份共享副本时也应保留选中项")
    }
    var local = a
    local.sharedRevision = nil
    local.sharedDigests = nil
    let preferred = unified.run([local, m, z], keep: z.id, flag: StopFlag())
    guard preferred?.photos.map(\.id) == [m.id, local.id], preferred?.selected == 1 else {
        throw fault("全库内优先本机原片，按身份续选")
    }
    for mode in [Filter.all, .four, .unchecked] {
        let physical = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false, connected: true,
                                   filter: mode, search: PhotoSearch(), sharedRoot: base.path)
        let copies = physical.run([a, m, z], keep: a.id, flag: StopFlag())
        guard copies?.photos.map(\.id) == [a.id, m.id, z.id], copies?.selected == 0,
              copies?.counts.migratable == 3 else { throw fault("普通目录和备份浏览须保留每个文件副本") }
    }
    let browser = Browser(db)
    browser.root = base.path
    browser.library = [a, m, z]
    browser.openView(SavedView(scope: .nas, filter: .four, order: .ascending,
                               search: PhotoSearch(), photo: db.identity(a)))
    guard browser.list.map(\.id) == [m.id, z.id], browser.current?.id == z.id else {
        throw fault("共享续选应在升序相册中选中 z/x")
    }
    browser.switchLibrary(false)
    guard browser.candidates(.stars(4)).photos.map(\.id) == [a.id, m.id, z.id],
          browser.candidates(.all, backup: true).photos.map(\.id) == [a.id, m.id, z.id] else {
        throw fault("从智能相册回到来源后，迁移与备份不能遗漏副本")
    }
    browser.openView(SavedView(scope: .nas, order: .descending, search: PhotoSearch(include: [.stars(4, nil)])))
    browser.applySearch(PhotoSearch())
    guard browser.list.map(\.id) == [a.id, m.id, z.id] else {
        throw fault("清除条件应回到按副本浏览的来源列表")
    }
    // The larger copy fails the strict condition. Do not discard a/x just
    // because z/x belongs to the same identity, or use z/x's metadata.
    var measured = a
    measured.evidence?.capture = Capture(focalLength: 85)
    let strict = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false, connected: true,
                             filter: .four, search: PhotoSearch(exclude: [.focalLength(35, 35)]))
    let known = strict.run([z, measured, m], keep: z.id, flag: StopFlag())
    guard known?.photos.map(\.id) == [a.id], known?.selected == 0, known?.counts.migratable == 1 else {
        throw fault("未知焦距不能满足排除条件，应保留可匹配的另一份副本")
    }
    let stars = SearchScope(ratings: RatingSnapshot(db), excluded: [z.folder], unified: false, connected: true,
                            filter: .all, search: PhotoSearch(include: [.stars(4, nil)]))
    let eligible = stars.run([a, m, z], keep: nil, flag: StopFlag(), resume: db.identity(z))
    guard eligible?.photos.map(\.id) == [m.id, a.id], eligible?.selected == 1,
          eligible?.counts.migratable == 2 else { throw fault("先排除不参与星级筛选的副本，再按降序续选") }
    var people = PersonIndex(corrections: db.identities.corrections)
    people.models["one"] = ["青"]
    people.frames[db.annotationFrame(a)!] = [.init(edit: nil, options: [.model: ["one": "候选依据"]])]
    let candidates = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false, connected: true,
                                 filter: .all, search: PhotoSearch(include: [.model("青")], candidates: true),
                                 people: people)
    let hit = candidates.run([a, m, z], keep: nil, flag: StopFlag())
    guard hit?.photos.map(\.id) == [z.id], hit?.evidence == [z.id: ["候选依据"]] else {
        throw fault("只应展示命中副本的候选依据")
    }
    let beforeRank = candidates.run([a, m, z], keep: nil, flag: StopFlag(), merge: false)
    guard beforeRank?.photos.map(\.id) == [a.id, z.id] else { throw fault("语义排序前仍需评估每个画面") }
    let cancelled = StopFlag()
    cancelled.stop()
    guard scope.run([a, z], keep: nil, flag: cancelled) == nil,
          scope.run([], keep: nil, flag: cancelled) == nil else {
        throw fault("已取消的相册检索不能发布结果，包括空列表")
    }
    print("PASS · shared NAS anchors, strict filters, selection, evidence, cancellation and physical transfer scope")
}
