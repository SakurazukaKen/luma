import Foundation

// Isolated Mac command-line scenario, without NSApplication or a mounted share.
@main enum TestBatch {
    static func main() throws {
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("ratings.sqlite")
        let db = try Ratings(url)
        let shots = try ["A", "B", "C", "D"].map { name -> Shot in
            let file = name + ".jpg"
            try Data(name.utf8).write(to: root.appendingPathComponent(file))
            return assemble([["", file]], root: root.path)[0].identified(nil)
        }
        let (a, b, c, d) = (shots[0], shots[1], shots[2], shots[3])
        try db.index(shots, receipts: [:])
        try db.apply(db.change(a, to: 2, source: "Web"))
        try db.set(d, 1)
        let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false,
                                connected: false, filter: .all, search: PhotoSearch(exclude: [.text("D.jpg")]))
        let selected = scope.run(shots, keep: nil, flag: StopFlag())!.photos
        let plan = try db.batch(selected + [a], stars: 4)
        precondition(plan.count == 3)
        precondition(plan.first(where: { $0.shot.id == a.id })!.detail.contains("2 → 4"))
        let chosen = plan.filter { $0.shot.id != c.id }
        let changes = try db.applyBatch(chosen)
        _ = try db.applyBatch(chosen)
        let saved = try Ratings(url)
        let log = try saved.history(a)
        precondition(log.count == 2 && log.last!.source.contains("批量"))
        precondition(shots.map(saved.knownStars) == [4, 4, 0, 1])
        print("PASS · filtered batch, exceptions, preview and replay")
        try saved.apply(saved.change(b, to: 5, source: "Web"))
        let result = try db.undoBatch(changes)
        precondition(result.conflicts == ["B.jpg · 评分"])
        _ = try db.undoBatch(changes)
        let after = try Ratings(url)
        let undone = try after.history(a)
        precondition(undone.count == 3 && undone.last!.undoOf == log.last!.id)
        precondition(undone.last!.after.choices == ["Web": 2])
        precondition(shots.map(after.knownStars) == [2, 5, 0, 1])
        print("PASS · field-level undo, provenance, stale branch and replay")
        try after.mark(a, "favorite", true)
        try after.mark(a, "album:一", true)
        try after.mark(a, "tag:旧", true)
        _ = try after.applyBatch(after.batch([a, b], mode: .append, tags: ["夏", "夜"]))
        precondition(after.collections(a) == ["favorite", "album:一", "tag:旧", "tag:夏", "tag:夜"])
        _ = try after.applyBatch(after.batch([a, b], mode: .remove, tags: ["夜"]))
        precondition(after.collections(b) == ["tag:夏"])
        let overwrite = try after.batch([a, b], stars: 3, mode: .replace, tags: ["新"])
        let entries = try after.applyBatch(overwrite)
        precondition(after.collections(a) == ["favorite", "album:一", "tag:新"])
        try after.mark(a, "tag:夏", false)
        let conflict = try after.undoBatch(entries)
        precondition(conflict.conflicts == ["A.jpg · 标签 · 夏"])
        precondition(after.collections(a) == ["favorite", "album:一", "tag:旧"])
        precondition(after.collections(b) == ["tag:夏"] && after.collections(c).isEmpty)
        precondition(shots.map(after.knownStars) == [2, 5, 0, 1])
        for shot in shots {
            let file = try Data(contentsOf: root.appendingPathComponent(shot.main))
            precondition(file == Data(shot.stem.utf8))
        }
        print("PASS · append, remove, replace, newer tag version and intact originals")
    }
}
