import Foundation

func checkLegacyBackup(_ base: URL) throws {
    let source = base.appendingPathComponent("legacy.sqlite")
    let legacy = try Ratings(source)
    try legacy.set("a", 5)
    try legacy.set("b", 1, export: true)
    try legacy.link("a", "b")
    let archive = base.appendingPathComponent("archive")
    try Ratings.backupLegacy(from: source, to: archive)
    try legacy.set("a", 2)
    do {
        try Ratings.backupLegacy(from: source, to: archive)
        preconditionFailure("must not replace a backup")
    } catch {}
    let restored = try LegacyArchive(archive).restore(to: base.appendingPathComponent("trial.sqlite"))
    precondition(restored.stars == ["a": 5, "b": 0])
    precondition(restored.copies["b"] == 1 && restored.locations == ["a": "b"])
}

func checkLegacyScan(_ base: URL) throws {
    let original = base.appendingPathComponent("legacy.JPG")
    let content = Data("original".utf8)
    try content.write(to: original)
    let date = try original.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    let source = base.appendingPathComponent("scan.sqlite")
    let legacy = try Ratings(source)
    try legacy.set("a", 5)
    try legacy.set("b", 1, export: true)
    try legacy.set("c", 3)
    try legacy.set("d", 4)
    try legacy.set(original.path, 2)
    let archive = base.appendingPathComponent("scan")
    let matches = ["a": "one", "b": "one", "c": "two", "d": "two"]
    do {
        _ = try LegacyArchive(archive).scan(matches: matches, limit: 1)
        preconditionFailure("missing backup")
    } catch {}
    try Ratings.backupLegacy(from: source, to: archive)
    let first = try LegacyArchive(archive).scan(matches: matches, limit: 2)
    precondition(first.scanned == 2 && !first.complete)
    let next = try LegacyArchive(archive).scan(matches: matches, limit: 3)
    precondition(next.scanned == 5 && next.complete)
    precondition(next.unmatched == [original.path: 2])
    precondition(next.ratings == ["one": 5])
    precondition(next.conflicts == ["two": ["c": 3, "d": 4]])
    let after = try Data(contentsOf: original)
    let modified = try original.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    precondition(content == after && modified == date)
}

func checkFirstConnectionBackup(_ base: URL) throws {
    let path = base.appendingPathComponent("new.sqlite")
    let first = try Ratings(path)
    try first.set("before", 4)
    let session = try SharedLibrary(path)
    try session.prepare()
    try first.set("before", 3)
    let resume = try SharedLibrary(path)
    try resume.prepare()
    let restored = try LegacyArchive(resume.archive).restore(to: base.appendingPathComponent("old-copy.sqlite"))
    precondition(restored.stars["before"] == 4, "续传不可覆盖首连备份")
    try fm.removeItem(at: resume.archive.appendingPathComponent("sha256"))
    let retry = try SharedLibrary(path)
    try retry.prepare()
    let recovered = try LegacyArchive(retry.archive).restore(to: base.appendingPathComponent("new-copy.sqlite"))
    precondition(recovered.stars["before"] == 3, "无效备份不可当作已成功备份")
}
