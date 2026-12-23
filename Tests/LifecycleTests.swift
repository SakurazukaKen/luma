import AppKit

func checkLocalLifecycle(_ base: URL, jpg: Data) throws {
    let source = base.appendingPathComponent("source")
    let bin = base.appendingPathComponent("Recycle")
    let unplugged = base.appendingPathComponent("offline")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    try jpg.write(to: source.appendingPathComponent("A.jpg"))
    try (jpg + Data([1])).write(to: source.appendingPathComponent("B.jpg"))

    func open() throws -> Browser {
        let browser = try Browser(Ratings(base.appendingPathComponent("ratings.sqlite")))
        browser.root = source.path
        browser.onMac = false
        browser.load()
        waitFor { browser.scanning == nil }
        return browser
    }
    let first = try open()
    let a = first.library.first { $0.stem == "A" }!
    _ = try first.db.set(a, 5)
    let entry = try BinEntry.deletion([a], expected: [:])
    try entry.store(in: bin)
    try fm.moveItem(at: source, to: unplugged)
    let offline = try open()
    precondition(offline.list.map(\.stem) == ["B"], "离线快照不能复活已回收照片，也不能误删未挂载的副本")
    try fm.moveItem(at: unplugged, to: source)
    try entry.restore(in: bin)
    let restored = try open()
    precondition(restored.list.count == 2 && restored.db.value(restored.list.first { $0.stem == "A" }!) == 5)
}

func checkLocalPurge(_ base: URL, encoder: SemanticEncoder, image: URL) throws {
    let a = base.appendingPathComponent("a/day"), b = base.appendingPathComponent("b")
    var shots = [Shot]()
    for folder in [a, b] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.copyItem(at: image, to: folder.appendingPathComponent("A.jpg"))
        shots.append(assemble([["", "A.jpg"]], root: folder.path)[0].identified(nil))
    }
    _ = NSApplication.shared
    let browser = try Browser(Ratings(base.appendingPathComponent("ratings.sqlite")))
    try browser.db.index(shots, receipts: [:])
    _ = try browser.db.set(shots[0], 4)
    try browser.db.mark(shots[0], "album:参考", true)
    let annotation = try browser.db.savePerson(Occurrence(frame: shots[0].annotationVersion!,
        box: [0.2, 0.2, 0.6, 0.6], role: .primary), on: shots[0])
    let access = AnalysisAccess(folders: [])
    let index = try SemanticIndex(directory: base)
    try index.analyze(shots[0], access: access, encoder: encoder, authorized: { true })
    browser.library = shots
    browser.unified = true
    browser.recount()
    func exclude(_ folders: Set<String>) throws -> Int {
        browser.localAIExcluded = folders
        browser.scheduleSemanticAnalysis()
        browser.semantic.queue.sync {}
        browser.applySearch(PhotoSearch(), semantic: .pending)
        waitFor { !browser.searching }
        return try index.rank(shots, query: nil, flag: StopFlag()).coverage
    }
    let first = try exclude([a.deletingLastPathComponent().path])
    precondition(first == 2 && browser.resultCounts.coverage == 1)
    try (Data(contentsOf: image) + Data([0, 1])).write(to: b.appendingPathComponent("A.jpg"))
    let updated = shots[1].identified(nil)
    browser.library = [shots[0], updated]
    browser.recount()
    let last = try exclude([a.deletingLastPathComponent().path])
    precondition(last == 0, "允许目录换图后，旧版本仅剩排除副本，应清除旧向量")
    try Data(contentsOf: image).write(to: b.appendingPathComponent("A.jpg"))
    shots[1] = shots[1].identified(nil)
    browser.library = shots
    browser.recount()
    try index.analyze(shots[1], access: access, encoder: encoder, authorized: { true })
    let both = try exclude([])
    precondition(both == 2)
    let second = try exclude([base.path])
    precondition(second == 0 && browser.resultCounts.eligible == 0, "仅排除副本剩余时必须清除独有向量")
    precondition(browser.db.collections(shots[1]) == ["album:参考"] && browser.db.value(shots[1]) == 4)
    browser.applySearch(PhotoSearch())
    precondition(browser.list.count == 1)

    try browser.semantic.configure(SemanticSettings(runtime: encoder.runtime))
    try index.analyze(shots[0], access: access, encoder: encoder, authorized: { true })
    let input = try access.input(shots[0])
    let versions = base.appendingPathComponent("AnalysisVersions")
    _ = try input.record(for: shots[0], in: versions)
    browser.localAIExcluded = []
    browser.applySearch(PhotoSearch(), semantic: .pending)
    waitFor { !browser.searching }
    precondition(browser.list.isEmpty && browser.resultCounts.coverage == 1)
    var cleared: Result<Void, Error>?
    browser.clearLocalAnalysis { cleared = $0 }
    waitFor { cleared != nil && !browser.searching }
    try cleared!.get()
    let before = try input.record(for: shots[0], in: versions)
    precondition(before == nil && browser.semantic.settings?.paused == true)
    precondition(browser.list.count == 1 && browser.resultCounts.coverage == 0)
    precondition(browser.db.value(shots[1]) == 4 && browser.db.collections(shots[1]) == ["album:参考"])
    let people = try browser.db.people(on: shots[1])
    precondition(people == [annotation])
    print("PASS · manual local clean-up pauses analysis, refreshes pending results and protects manual records")
    let bin = base.appendingPathComponent("Recycle")
    let policy = AnalysisLifecycle(directory: base)
    try index.analyze(shots[1], access: access, encoder: encoder, authorized: { true })
    try policy.reconcile(shots, access: access)
    var recycle = try BinEntry.deletion([shots[1]], expected: [:])
    let archived = try BinEntry.deletion([shots[0]], expected: [:])
    let calendar = Calendar.current
    recycle.date = calendar.date(from: DateComponents(year: 2025, month: 1, day: 31, hour: 12))!
    let archive = BinEntry(date: recycle.date, members: archived.members, retained: recycle.members)
    try archive.store(in: bin)
    try archive.purge(allowLastCopy: false, in: bin, clock: { recycle.date.addingTimeInterval(40 * 86400) })
    let unmounted = base.appendingPathComponent("offline")
    try fm.moveItem(at: b, to: unmounted)
    try policy.reconcile([], access: access, at: recycle.date.addingTimeInterval(90 * 86400))
    let retained = try index.rank(shots, query: nil, flag: StopFlag())
    precondition(retained.coverage == 2, "未挂载的已归档副本仍算存活")
    try fm.moveItem(at: unmounted, to: b)
    recycle.date = calendar.date(from: DateComponents(year: 2026, month: 1, day: 31, hour: 12))!
    try recycle.store(in: bin)
    let month = calendar.date(from: DateComponents(year: 2026, month: 2, day: 28, hour: 12))!
    do {
        try recycle.purge(allowLastCopy: true, in: bin, clock: { month })
        preconditionFailure("满一个月当天不得删除")
    } catch {}
    let purged = month.addingTimeInterval(60 * 86400)
    func coverage(_ date: Date) throws -> Int {
        try policy.reconcile([], access: access, at: date)
        let reopened = try SemanticIndex(directory: base)
        return try reopened.rank(shots, query: nil, flag: StopFlag()).coverage
    }
    let paused = try coverage(purged)
    precondition(paused == 2 && RecycledCopies(directory: base).visible(shots).isEmpty)
    try recycle.purge(allowLastCopy: true, in: bin, clock: { purged })
    let beforeExpiry = try coverage(purged.addingTimeInterval(30 * 86400 - 1))
    precondition(beforeExpiry == 2 && RecycledCopies(directory: base).visible(shots).isEmpty)
    let expired = try coverage(purged.addingTimeInterval(30 * 86400))
    precondition(expired == 0)
    try (Data(contentsOf: image) + Data([3])).write(to: b.appendingPathComponent("A.jpg"))
    let newCopy = shots[1].identified(nil)
    let imported = try policy.reconcile([newCopy], access: access)
    precondition(imported.visible.count == 1)
    try index.analyze(newCopy, access: access, encoder: encoder, authorized: { true })
    try (Data(contentsOf: image) + Data([2])).write(to: b.appendingPathComponent("A.jpg"))
    try policy.reconcile([newCopy.identified(nil)], access: AnalysisAccess(folders: [b.path]))
    let stale = try index.rank([newCopy], query: nil, flag: StopFlag())
    precondition(stale.coverage == 0, "同路径换图后排除目录，旧索引也不得复活")
    print("PASS · scoped AI cleanup, manual month cutoff and 30 days after last permanent deletion")
}
