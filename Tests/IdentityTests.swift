import AppKit

func checkPhotoIdentity(_ base: URL, jpg: Data) throws {
    let mac = base.appendingPathComponent("Mac/260101")
    let nas = base.appendingPathComponent("NAS/260101")
    for folder in [mac, nas] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let local = mac.appendingPathComponent("A.JPG")
    let backup = nas.appendingPathComponent("B.JPG")
    try jpg.write(to: local)
    try jpg.write(to: backup)

    let url = base.appendingPathComponent("ratings.sqlite")
    var jobs = [TransferJob]()
    func browse(_ database: URL = url, refresh: Bool = true) throws -> Browser {
        let browser = try Browser(Ratings(database))
        browser.root = nas.path
        browser.target = mac
        browser.auto = false
        browser.transfers.jobs = jobs
        browser.loadMac(catalog: nil, roots: [mac])
        browser.load(refresh)
        waitFor { !browser.macLoading && browser.scanning == nil }
        return browser
    }

    func backupRecord(_ photo: Shot, in name: String) throws -> TransferJob {
        let history = base.appendingPathComponent(name)
        try fm.createDirectory(at: history, withIntermediateDirectories: true)
        let item = BatchInput(photo: photo, rating: 0, catalogDate: "260101")
        let group = try StagedGroup(item, base: history, nas: true)
        try group.write(editRating: false) { _, _ in }
        var transfer = TransferJob(route: .backup, source: photo.folder, destination: history.path, items: [item])
        transfer.proofs[photo.id] = try group.verify { _, _ in }
        transfer.finished = true
        return transfer
    }

    let a = assemble([["", "A.JPG"]], root: mac.path)[0]
    let b = assemble([["", "B.JPG"]], root: nas.path)[0]
    let unproven = base.appendingPathComponent("unproven.sqlite")
    try Ratings(unproven).set(a.id, 5)
    try (jpg + Data([7])).write(to: local)
    let beforeScan = try Ratings(unproven)
    precondition(beforeScan.value(a) == 0, "无照片证据的传输或索引条目不能读取路径旧评分")
    precondition(!Filter.unrated.accepts(a, beforeScan), "无照片证据的旧条目同样不能视为可回收的未评分照片")
    let pending = try browse(unproven)
    pending.showUnifiedLibrary()
    pending.setFilter(.rated)
    precondition(pending.list.isEmpty, "首次扫描前同路径换图不能凭路径自动继承旧评分")
    precondition(pending.db.legacy.unmatched == [a.id: 5])
    let archive = try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        .first { $0.lastPathComponent.hasPrefix("Legacy-") }!
    let restored = try LegacyArchive(archive).restore(to: base.appendingPathComponent("restored.sqlite"))
    precondition(restored.stars == [a.id: 5])
    jobs = [try backupRecord(a, in: "new-backup")]
    let review = try browse(unproven)
    review.showUnifiedLibrary()
    review.setFilter(.rated)
    precondition(review.list.isEmpty && review.db.legacy.unmatched == [a.id: 5], "新备份不能证明旧评分归属")
    review.setFilter(.all)
    review.rebuild(b.id)
    try review.matchLegacyRating(a.id, to: review.current!)
    review.setFilter(.five)
    precondition(review.list.map(\.id) == [b.id] && review.db.legacy.unmatched.isEmpty)
    let resolved = try browse(unproven)
    resolved.showUnifiedLibrary()
    resolved.setFilter(.five)
    precondition(resolved.list.map(\.id) == [b.id] && resolved.db.legacy.unmatched.isEmpty)

    try jpg.write(to: local)

    let verified = try [a, b].map { try backupRecord($0, in: "previous-backups") }
    jobs += verified
    let ambiguous = base.appendingPathComponent("ambiguous.sqlite")
    try Ratings(ambiguous).set(a.id, 3)
    let reusedPath = try browse(ambiguous)
    reusedPath.showUnifiedLibrary()
    reusedPath.setFilter(.rated)
    precondition(reusedPath.list.isEmpty && reusedPath.db.legacy.unmatched == [a.id: 3],
                 "同路径有过不同照片的核验记录时需要人工核对")

    jobs = verified
    try Ratings(url).set(a.id, 5)
    try Ratings(url).set(b.id, 1, export: true)
    let browser = try browse()
    precondition(browser.db.value(browser.current!) == 5, "旧复制零值不能覆盖正星")
    precondition(browser.list.count == 1)
    browser.rate(4)
    browser.onMac = true
    browser.rebuild()
    precondition(browser.current?.stem == "A")
    precondition(browser.db.value(browser.current!) == 4, "副本之间应共享评分")

    let duplicate = mac.appendingPathComponent("Copy.JPG")
    try jpg.write(to: duplicate)
    let burst = mac.appendingPathComponent("Burst.JPG")
    try (jpg + Data([2])).write(to: burst)
    for name in ["A.xmp", "Burst.xmp"] {
        try Data("matched sidecar".utf8).write(to: mac.appendingPathComponent(name))
    }
    let merged = try browse()
    merged.showUnifiedLibrary()
    precondition(merged.list.count == 2, "仅合并内容相同的照片")
    merged.setFilter(.four)
    precondition(merged.list.count == 1)
    precondition(Set(merged.copies(of: merged.current!).map(\.main)) == ["A.JPG", "B.JPG", "Copy.JPG"])
    merged.applyExclusions([mac.path])
    precondition(merged.list.map(\.main) == ["B.JPG"])
    precondition(merged.duplicateCount(for: merged.current!) == 1, "每卷保留第一份，正常备份不算重复")
    try fm.removeItem(at: duplicate)
    try fm.removeItem(at: burst)
    let conflictDB = base.appendingPathComponent("conflict.sqlite")
    try Ratings(conflictDB).set(a.id, 4)
    try Ratings(conflictDB).set(b.id, 2)
    let conflicting = try browse(conflictDB)
    conflicting.showUnifiedLibrary()
    conflicting.setFilter(.ratingConflict)
    precondition(conflicting.list.count == 1)
    precondition(conflicting.db.conflict(conflicting.current!) == [a.id: 4, b.id: 2])
    precondition(!Filter.unrated.accepts(conflicting.current!, conflicting.db))
    conflicting.rate(2)
    precondition(conflicting.list.isEmpty)
    let checked = try browse(conflictDB)
    checked.showUnifiedLibrary()
    precondition(checked.db.value(checked.current!) == 2 && checked.db.conflict(checked.current!) == nil)
    try (jpg + Data([1])).write(to: local)
    let reopened = try browse()
    precondition(reopened.db.value(reopened.current!) == 4)
    reopened.onMac = true
    reopened.rebuild()
    precondition(reopened.db.value(reopened.current!) == 0, "同路径换图不能继承旧评分")

    let input = BatchInput(photo: reopened.current!, rating: 0, catalogDate: "260101")
    let staged = try StagedGroup(input, base: nas, nas: true)
    try staged.write(editRating: false) { _, _ in }
    var job = TransferJob(route: .backup, source: mac.path, destination: nas.path, items: [input])
    job.proofs[a.id] = try staged.verify { _, _ in }
    jobs = [job]
    let backedUp = try browse()
    backedUp.showUnifiedLibrary()
    backedUp.setFilter(.backedUp)
    precondition(backedUp.list.count == 1)
    precondition(backedUp.duplicateCount(for: backedUp.current!) == 0)
    backedUp.rate(3)
    try fm.moveItem(at: nas, to: base.appendingPathComponent("unmounted"))
    let offline = try browse(refresh: false)
    offline.setFilter(.three)
    precondition(!offline.online && offline.list.count == 2)
    try (jpg + Data([3])).write(to: local)
    let replaced = try browse(refresh: false)
    replaced.onMac = true
    replaced.setFilter(.backedUp)
    precondition(replaced.list.isEmpty, "旧核验记录不能证明替换照片已备份")
    let migration = base.appendingPathComponent("first-use.sqlite")
    try Ratings(migration).set(a.id, 5)
    let firstUse = try browse(migration, refresh: false)
    firstUse.showUnifiedLibrary()
    firstUse.setFilter(.five)
    precondition(firstUse.list.map(\.folder) == [staged.folder.path], "已核验旧副本的评分不能套给首次扫描前已替换的照片")
    print("PASS · merged identities, old rating backup, unmatched review, proven recovery and conflict resolution, sidecars, backup vs duplicate, replacement and offline restart")
}
