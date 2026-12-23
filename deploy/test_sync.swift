import AppKit

func testLibrarySync(_ args: [String]) throws {
    let base = dir(args[1]), root = args[2]
    let db = try Ratings(base.appendingPathComponent("library.sqlite"))
    let shared = try SharedLibrary(db.url)
    let credential = base.appendingPathComponent("device")
    if ["pause", "resume", "expired", "revoked"].contains(args[3]) {
        let device = try JSONDecoder().decode(MacDevice.self, from: Data(contentsOf: credential))
        try shared.prepare()
        let previous = try shared.snapshot(root: root)!
        if args[3] == "revoked" {
            do {
                _ = try shared.receive(device, root: root)
                fatalError("revoked Mac received an update")
            } catch { precondition(error.localizedDescription.contains("撤销")) }
            let unchanged = try shared.snapshot(root: root)!
            precondition(previous.state.lastSync == unchanged.state.lastSync)
            let stale = unchanged.photos.first { $0.stem == "A" }!
            let input = BatchInput(photo: stale, rating: 0, catalogDate: "260104")
            let target = base.appendingPathComponent("downloads")
            try fm.createDirectory(at: target, withIntermediateDirectories: false)
            do {
                let stage = try StagedGroup(input, base: target.resolvingSymlinksInPath(), nas: false)
                try stage.write(editRating: false) { _, _ in }
                _ = try stage.verify { _, _ in }
                fatalError("same-path replacement inherited stale identity")
            } catch is ImportConflict {}
            print("PASS · revocation and changed SMB copy blocked")
            return
        }
        if args[3] == "expired" {
            _ = try device.call("library.sync")
        }
        let match = previous.photos.first { $0.stem == "A" }!
        precondition(db.value(match) == 5)
        var state = try shared.receive(device, root: root)
        if args[3] == "pause" {
            let changed = try shared.snapshot(root: root)!
            precondition(!state.complete && changed.photos.count == 1 && changed.photos.first?.stem == "A")
            precondition(state.total == 262 && state.lastSync == previous.state.lastSync)
            state = try shared.receive(device, root: root)
            let partial = try shared.snapshot(root: root)!
            precondition(!state.complete && partial.photos.count == 251)
            print("PASS · deletion first, partial shared library checkpoint")
            return
        }
        if args[3] == "resume" { precondition(state.complete) }
        if args[3] == "expired" { precondition(!state.complete) }
        while !state.complete { state = try shared.receive(device, root: root) }
        let final = try shared.snapshot(root: root)!
        precondition(final.photos.count == 262 && Set(final.photos.map(\.id)).count == 262)
        let history = try db.history(match)
        precondition(db.value(match) == 5 && history.map { $0.after.stars } == [4, 5])
        precondition(!final.photos.contains { $0.stem == "微光" })
        print("PASS · resumed or reconciled shared library, no duplicates, pending work intact")
        return
    }
    if args[3] == "offline" {
        _ = NSApplication.shared
        let browser = Browser(db)
        browser.root = root
        browser.load()
        let deadline = Date().addingTimeInterval(5)
        while browser.scanning != nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(browser.sharedCheckpoint?.lastSync != nil && browser.list.count == 2)
        precondition(!browser.online && browser.resultCounts.offline == 2)
        browser.applySearch(PhotoSearch(include: [.filename("A.ARW")]))
        precondition(browser.current?.paired == true && db.value(browser.current!) == 4)
        precondition(browser.sharedReport.matches.count == 1 && browser.sharedReport.unknown.count == 1)
        precondition(browser.aiExclusion(browser.current!.folder) != nil)
        browser.rate(5)
        precondition(db.value(browser.current!) == 5)
        browser.setFilter(.rated)
        precondition(browser.list.isEmpty)
        print("PASS · cold launch, coverage, availability, offline search, ratings, exclusions")
        return
    }
    let local = base.appendingPathComponent("Mac")
    try fm.createDirectory(at: local, withIntermediateDirectories: false)
    try Data("abc".utf8).write(to: local.appendingPathComponent("local.ARW"))
    let shot = assemble([["", "local.ARW"]], root: local.path)[0].identified(nil)
    try db.index([shot], receipts: [:])
    try db.set(shot, 4)
    try db.set("unproven", 5)
    try shared.prepare()
    let saved = try LegacyArchive(shared.archive).restore(to: base.appendingPathComponent("trial.sqlite"))
    precondition(saved.value(shot) == 4 && saved.stars["unproven"] == 5)
    let device = try MacDevice.pair(host: "127.0.0.1", port: UInt16(args[4])!, code: readLine()!, name: "离线测试")
    try JSONEncoder().encode(device).write(to: credential, options: .withoutOverwriting)
    _ = NSApplication.shared
    let browser = Browser(db)
    browser.root = root
    browser.syncShared(using: device, showReport: false)
    let deadline = Date().addingTimeInterval(10)
    while browser.scanning != nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(browser.sharedCheckpoint?.complete == true && browser.library.count == 2)
    let snapshot = try shared.snapshot(root: root)!
    precondition(snapshot.photos.count == 2)
    let match = snapshot.photos.first { $0.stem == "A" }!
    precondition(match.paired && db.value(match) == 4)
    precondition(snapshot.state.lastSync != nil && snapshot.state.total == 2)
    precondition(snapshot.state.excluded == ["260104"] && snapshot.state.aiExcluded == ["260104"])
    let bytes = try Data(contentsOf: local.appendingPathComponent("local.ARW"))
    precondition(bytes == Data("abc".utf8))
    print("PASS · Mac backup, pairing, direct TLS snapshot and matching")
}

func testRatingSync(_ args: [String]) throws {
    _ = NSApplication.shared
    let root = args[2]
    func pair(_ name: String) throws -> (Browser, MacDevice) {
        let browser = try Browser(Ratings(dir(args[1]).appendingPathComponent(name + ".sqlite")))
        browser.root = root
        return try (browser, MacDevice.pair(host: "127.0.0.1", port: UInt16(args[4])!, code: readLine()!, name: name))
    }
    let (a, first) = try pair("A"), (b, second) = try pair("B")
    func sync(_ browser: Browser, _ client: MacDevice) {
        browser.syncShared(using: client, showReport: false)
        let deadline = Date().addingTimeInterval(20)
        while browser.scanning != nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        precondition(browser.sharedCheckpoint?.complete == true)
    }
    let photos = assemble([["2026/2026-01-05", "IMG0.jpg", "IMG1.jpg", "IMG2.jpg"]], root: root).map { $0.identified(nil) }
    let photo = photos[0]
    try a.db.index(photos, receipts: [:])
    try a.db.set(photo, 4)
    try b.db.set(photo.id, 0, export: true)
    try b.db.index(photos, receipts: [:])
    for shot in photos.dropFirst() {
        try a.db.set(shot, 3)
        try b.db.set(shot, 5)
    }
    sync(a, first)
    sync(b, second)
    precondition(b.db.value(photo) == 4, "旧零值不可覆盖另一台 Mac 的正星")
    try b.db.set(photo, 0)
    sync(b, second)
    sync(a, first)
    precondition(a.db.rating(photo).choices == ["Mac": 0], "明确清分必须同步")
    print("PASS · Mac positive first merge, explicit clear, two independent SQLite libraries")

    let local = dir(args[1]).appendingPathComponent("Release/260105")
    try fm.createDirectory(at: local, withIntermediateDirectories: true)
    let original = file(photo.path(photo.main)), copy = local.appendingPathComponent(photo.main)
    try fm.copyItem(at: original, to: copy)
    let shot = assemble([["", photo.main]], root: local.path)[0].identified(nil)
    a.target = local
    a.loadMac(catalog: nil, roots: [local])
    while a.macLoading { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    a.onMac = true
    a.setFilter(.unrated)
    precondition(a.list.count == 1)
    try b.db.set(photo, 5)
    sync(b, second)
    sync(a, first)
    let changed = try a.db.batch(a.list, stars: 1)
    precondition(a.list.isEmpty && changed.isEmpty && a.db.value(shot) == 5)
    try b.db.set(photo, 0)
    sync(b, second)
    sync(a, first)
    precondition(a.list.count == 1)
    let input = BatchInput(photo: shot, rating: 0, catalogDate: "260105")
    var backup = TransferJob(route: .backup, source: local.path, destination: root, items: [input])
    try backup.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 1000, records: dir(args[1]),
                       volumes: TransferVolumes(writableNAS: { _ in dir(root) }), validate: { _ in }, accepted: { _, _ in })
    precondition(backup.complete)
    a.transfers.jobs = [backup]
    let bin = dir(args[1]).appendingPathComponent("release-bin")
    func release(_ client: MacDevice?) -> Bool {
        let choices = a.transferReview().releases
        precondition(choices.count == 1)
        var done: Result<Int, Error>?
        DispatchQueue.global().async {
            let result = Result { try a.release(choices, device: client, catalog: nil, in: bin) }
            DispatchQueue.main.async { done = result }
        }
        let end = Date().addingTimeInterval(20)
        while done == nil && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return (try? done!.get()) == 1
    }
    precondition(!release(nil) && fm.fileExists(atPath: copy.path))
    var unavailable = try JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as! [String: Any]
    unavailable["port"] = Int(args[5])!
    let offline = try JSONDecoder().decode(MacDevice.self, from: JSONSerialization.data(withJSONObject: unavailable))
    precondition(!release(offline) && fm.fileExists(atPath: copy.path))
    let inventory = try SharedLibrary(a.db.url)
    _ = try inventory.receive(first, root: root)
    a.load()
    while a.scanning != nil { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    precondition(!release(first) && fm.fileExists(atPath: copy.path), "索引完成但尚未对账")
    sync(a, first)
    try b.db.set(photo, 5)
    sync(b, second)
    precondition(!release(first) && fm.fileExists(atPath: copy.path), "远端改分")
    try b.db.set(photo, 0)
    sync(b, second)
    precondition(!release(first) && fm.fileExists(atPath: copy.path), "远端清分后旧版本仍须对账")
    try a.db.set(photo, 0)
    precondition(!release(first) && fm.fileExists(atPath: copy.path), "本机待提交")
    try b.db.set(photo, 5)
    sync(b, second)
    sync(a, first)
    precondition(a.db.conflict(shot) != nil && a.transferReview().releases.isEmpty)
    try a.db.set(shot, 0)
    sync(a, first)
    sync(b, second)
    precondition(release(first) && !fm.fileExists(atPath: copy.path) && fm.fileExists(atPath: original.path))
    print("PASS · mounted NAS, missing service, unfinished sync, stale clear, pending edits and relevant conflicts")

    let initial = try a.ratingDecisions()
    precondition(initial.count == 2 && initial.allSatisfy { $0.highest == 5 })
    try a.resolveRatings(initial, choosing: .highest)
    sync(a, first)
    sync(b, second)
    precondition(photos.dropFirst().allSatisfy { b.db.value($0) == 5 })
    precondition(Set(b.transferReview().downloads.map(\.id)) == Set(photos.dropFirst().map(\.id)))
    try b.db.set(photo, 3)
    try a.db.set(photo, 3)
    for shot in photos.dropFirst() {
        try a.db.set(shot, 1)
        try b.db.set(shot, 4)
    }
    sync(a, first)
    sync(b, second)
    sync(a, first)
    precondition(a.db.value(photo) == 3 && b.db.value(photo) == 3)
    let conflicts = try a.ratingDecisions()
    precondition(conflicts.count == 2 && conflicts.allSatisfy { $0.highest == nil && $0.local == 1 && $0.remote == 4 })
    try a.resolveRatings(conflicts, choosing: .local)
    sync(a, first)
    sync(b, second)
    precondition(photos.dropFirst().allSatisfy { b.db.value($0) == 1 })
    let prior = try b.db.change(photo, to: 2, source: "LrC · /isolated/test.lrcat")
    try b.db.apply(prior)
    let pending = try b.db.identities.ratingCounts([prior.photo])
    precondition(pending.pending == 1)
    sync(b, second)
    sync(a, first)
    let imported = try a.db.history(photo).last!
    precondition(imported.source.hasPrefix("LrC") && !imported.source.contains("/"))
    _ = try b.db.undo(prior, expecting: prior.id)
    let remote = try a.db.set(photo, 5)
    sync(a, first)
    sync(b, second)
    precondition(b.db.value(photo) == 5 && b.db.conflict(photo) == nil)
    let stale = try b.db.identities.ratingCounts([prior.photo])
    precondition(stale.pending == 0 && stale.stale == 1)
    _ = try a.db.undo(remote, expecting: remote.id)
    sync(a, first)
    sync(b, second)
    let history = try b.db.history(photo)
    precondition(b.db.value(photo) == 2 && history.last?.undoOf == remote.id)
    print("PASS · initial-only highest, offline branches, equal edits, batch resolution, stale and accepted undo")
}
