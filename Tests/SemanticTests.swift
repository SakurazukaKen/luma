import AppKit

// Explicit opt-in only. The model is separate from the disposable gallery.
func checkSemantic(_ base: URL, runtime: URL, resources: URL) throws {
    let invalid = base.appendingPathComponent("invalid-runtime")
    try fm.createDirectory(at: invalid.appendingPathComponent("model"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: invalid.appendingPathComponent(".venv"), withDestinationURL: runtime.appendingPathComponent(".venv"))
    do {
        _ = try SemanticEncoder(runtime: invalid, resources: resources).text("测试")
        preconditionFailure("不能接受缺失文件的模型")
    } catch { precondition(error.localizedDescription.contains("校验失败")) }
    let encoder = SemanticEncoder(runtime: runtime, resources: resources)
    let red = try encoder.text("红色背景")
    let blue = try encoder.text("纯蓝色背景")
    precondition(red != blue && !red.bytes.isEmpty)
    print("PASS · offline Chinese query encoding")
    try checkCosCandidates(base.appendingPathComponent("cos"), encoder: encoder)
    try checkSemanticIndex(base, encoder: encoder)
    try checkScopedAnalysis(base.appendingPathComponent("versions"), encoder: encoder)
    try checkLocalPurge(base.appendingPathComponent("lifecycle"), encoder: encoder, image: base.appendingPathComponent("unmounted/one.jpg"))
    try checkWorker(base, runtime: runtime, resources: resources)
}

private func checkSemanticIndex(_ base: URL, encoder: SemanticEncoder) throws {
    let folder = base.appendingPathComponent("synthetic")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    for (name, color) in [("one", [0.0, 0.0, 1.0]), ("two", [1.0, 0.0, 0.0])] {
        let ctx = CGContext(data: nil, width: 320, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: color[0], green: color[1], blue: color[2], alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 320))
        let url = folder.appendingPathComponent(name + ".jpg")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(dest))
    }
    let shots = assemble([["", "one.jpg", "two.jpg"]], root: folder.path).map { $0.identified(nil) }
    let index = try SemanticIndex(directory: base)
    let policy = AnalysisAccess(folders: [])
    for shot in shots { try index.analyze(shot, access: policy, encoder: encoder, authorized: { true }) }
    try fm.moveItem(at: folder, to: base.appendingPathComponent("unmounted"))
    let reopened = try SemanticIndex(directory: base)
    let hits = try reopened.rank(shots, query: encoder.text("红色背景"), flag: StopFlag())
    precondition(hits.photos.map(\.stem) == ["two", "one"] && hits.coverage == 2)
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    try db.index(shots, receipts: [:])
    _ = try db.set(shots[0], 4)
    let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: true, connected: false,
                            filter: .four, search: PhotoSearch())
    let strict = try scope.semanticResults(shots, access: policy, index: reopened, vector: encoder.text("红色背景"),
                                           keep: nil, flag: StopFlag())
    precondition(strict.photos.map(\.stem) == ["one"] && strict.counts.offline == 1 && strict.counts.coverage == 1)
    let hidden = try scope.semanticResults(shots, access: AnalysisAccess(folders: [base.path]),
                                           index: reopened, vector: nil, keep: nil, flag: StopFlag())
    precondition(hidden.photos.isEmpty && hidden.counts.eligible == 0)
    try reopened.remove(frames: Set(shots.compactMap(\.frameVersion)))
    let pending = try reopened.rank(shots, query: nil, flag: StopFlag())
    precondition(pending.coverage == 0 && pending.photos.count == 2)
    print("PASS · active clearing makes removed frame versions pending")
    print("PASS · strict rating and AI exclusions on offline semantic search")
    print("PASS · semantic rank after loss of originals and reopening the index")
}

private func checkWorker(_ base: URL, runtime: URL, resources: URL) throws {
    let folder = base.appendingPathComponent("unmounted")
    let bad = folder.appendingPathComponent("broken.jpg")
    try Data("broken".utf8).write(to: bad)
    let shots = assemble([["", "one.jpg", "two.jpg", "broken.jpg"]], root: folder.path).map { $0.identified(nil) }
    let directory = base.appendingPathComponent("fresh")
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let service = SemanticService(directory: directory, resources: resources)
    precondition(service.settings == nil)
    var settings = SemanticSettings(runtime: runtime)
    settings.allowBattery = true
    try service.configure(settings)
    func start() throws -> Process {
        let access = AnalysisAccess(folders: [])
        return try service.launch(shots, access: access, priority: [shots[2].id], offline: [])
    }
    settings.paused = true
    try service.configure(settings)
    do {
        _ = try start()
        preconditionFailure("暂停时不允许新任务")
    } catch { precondition(error.localizedDescription.contains("暂停")) }
    settings.paused = false
    try service.configure(settings)
    let interrupted = try start()
    interrupted.terminate()
    interrupted.waitUntilExit()
    let retry = try start()
    retry.waitUntilExit()
    let first = try service.progress()
    precondition(first.finished && first.completed == 2 && first.failed == 1 && !first.issue.isEmpty)
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let failures = try db.reviewQueue(shots, access: AnalysisAccess(folders: [])).items(.failed)
    precondition(failures.map { $0.shot.main } == ["broken.jpg"] && !failures[0].evidence.isEmpty)
    let excluded = try db.reviewQueue(shots, access: AnalysisAccess(folders: [folder.path]))
    precondition(excluded.items(.failed).isEmpty)
    let second = try start()
    second.waitUntilExit()
    let resumed = try service.progress()
    precondition(resumed.finished && resumed.reused == 2)
    let original = folder.appendingPathComponent("one.jpg")
    let newName = folder.appendingPathComponent("new.jpg")
    try (Data(contentsOf: original) + Data([1])).write(to: newName)
    let added = assemble([["", "new.jpg"]], root: folder.path).map { $0.identified(nil) }
    let incremental = try service.launch(shots + added, access: AnalysisAccess(folders: []), priority: [], offline: [])
    incremental.waitUntilExit()
    let increment = try service.progress()
    precondition(increment.completed == 3 && increment.reused == 2)
    print("PASS · pause, model validation, incremental import")
    let stale = shots.first { $0.stem == "two" }!
    try Data("replacement".utf8).write(to: folder.appendingPathComponent(stale.main))
    let check = try SemanticIndex(directory: directory)
    try check.remove(frames: [stale.frameVersion!])
    let staleWork = try start()
    staleWork.waitUntilExit()
    let status = try service.progress()
    precondition(status.completed == 1 && status.failed == 2)
    let forbidden = try service.launch(shots, access: AnalysisAccess(folders: [base.path]), priority: [], offline: [])
    forbidden.waitUntilExit()
    let protected = try service.progress()
    precondition(protected.finished && protected.total == 0)
    print("PASS · stale input and excluded work rejected")
    print("PASS · worker interruption, isolated bad image, restart and no repeated analysis")
}
