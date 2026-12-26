import AppKit

private final class ArchivePeer: LibraryDevice {
    let base = StarPeer()
    var serviceID: String { base.serviceID }
    var observedInventory: String?
    var probes = 0
    var calls = [String: Int]()
    var check: (String, Int) throws -> Bool = { _, _ in true }
    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        if operation == "semantic.sync" || operation == "faces.sync" {
            observedInventory = payload["inventory"] as? String
            return [:]
        }
        if operation == "status" {
            probes += 1
            if probes == 1 { throw DeviceFailure.connection }
            return [:]
        }
        guard operation == "ratings.check", let path = payload["location"] as? String else {
            return try base.call(operation, payload)
        }
        calls[path, default: 0] += 1
        return ["current": try check(path, calls[path]!)]
    }
}

func checkArchiveRecovery(in root: URL) throws {
    let local = root.appendingPathComponent("Mac"), nas = root.appendingPathComponent("NAS")
    let bin = root.appendingPathComponent("Recycle"), remote = nas.appendingPathComponent("day")
    for folder in [local, remote] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let peer = ArchivePeer(), browser = try Browser(Ratings(root.appendingPathComponent("archive.sqlite")))
    peer.base.archiveRoot = nas
    browser.root = nas.path
    browser.target = local
    for stem in ["A", "B", "C", "D", "E", "F", "G"] {
        let names = [stem + ".ARW", stem + ".JPG"]
        for folder in [local, remote] {
            for name in names { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        }
        let members = try names.map { name in
            ["path": "day/" + name, "sha256": try streamHash(file(remote.path + "/" + name)).base64EncodedString()]
        }
        peer.base.groups.append(["location": "day/" + stem.lowercased(), "revision": 1, "files": members])
        browser.mac.photos.append(assemble([[""] + names], root: local.path)[0].identified(nil, checkGroup: true))
    }
    let library = try SharedLibrary(browser.db.url)
    _ = try library.receive(peer, root: browser.root)
    let state = try library.receive(peer, root: browser.root)
    try library.finishRatings(cursor: state.cursor, mode: .automatic)
    let snapshot = try library.snapshot(root: browser.root)!
    browser.sharedCheckpoint = snapshot.state
    browser.library = snapshot.photos
    try browser.db.index(browser.mac.photos + browser.library, receipts: [:])
    try browser.db.identities.prepareSharing([], legacy: [:])
    browser.list = browser.mac.photos
    browser.checkedPhotos = Set(browser.list.map(\.cacheID))
    browser.online = true
    let choices = browser.checkedReleases([])
    expect(choices.count == 7, "未评分勾选范围")
    let refresh = try library.receive(peer, root: browser.root)
    try library.finishRatings(cursor: refresh.cursor, mode: .automatic)
    expect(refresh.cursor != state.cursor, "模拟后台无关索引更新")
    let exchange = try ExchangeCheckpoint(library, peer: peer, snapshot: snapshot, policy: library.protection()!)
    try exchange.check()
    for operation in ["semantic.sync", "faces.sync"] {
        _ = try exchange.call(operation, ["inventory": state.cursor])
        expect(peer.observedInventory == refresh.cursor, "继续交换时采用已复核的新清单")
    }
    browser.online = false // stale background probe, both stores are actually readable
    try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                         ofItemAtPath: local.appendingPathComponent("E.JPG").path)
    try Data("different".utf8).write(to: remote.appendingPathComponent("D.JPG"))
    func present(_ name: String) -> Bool { fm.fileExists(atPath: local.appendingPathComponent(name).path) }
    peer.check = { path, attempt in
        if path == "day/b", attempt == 2 {
            guard !present("B.ARW") else { throw TestError("未模拟移动后断网") }
            throw DeviceFailure.connection
        }
        if path == "day/b", attempt == 3 { expect(present("B.ARW") && present("B.JPG"), "断线后先整组恢复") }
        if path == "day/c", attempt == 2 { return false }
        return true
    }
    // Only the JPG in this temporary pair is locked. Neither member may
    // move, and the job should skip even the ratings round trip.
    let locked = local.appendingPathComponent("G.JPG")
    try fm.setAttributes([.immutable: true], ofItemAtPath: locked.path)
    var outcome: Result<Int, Error>?
    var updates = [ArchiveProgress]()
    DispatchQueue.global().async {
        let result = Result {
            try browser.release(choices, device: peer, catalog: nil, in: bin) { value in
                DispatchQueue.main.sync { updates.append(value) }
            }
        }
        DispatchQueue.main.async { outcome = result }
    }
    let end = Date().addingTimeInterval(10)
    while outcome == nil && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    try fm.setAttributes([.immutable: false], ofItemAtPath: locked.path)
    if case .failure(let error) = outcome { print("回收中断 · " + error.localizedDescription) }
    if updates.last?.moved != 4 { print("实际跳过", updates.last?.skipped ?? []) }
    expect((try? outcome?.get()) == 4 && BinEntry.history(in: bin).count == 4 &&
           peer.probes == 2 && updates.contains { $0.waiting && $0.processed == 1 } &&
           updates.last?.processed == 7 && updates.last?.skipped.count == 3 &&
           updates.last?.skipped.contains(where: { $0.contains("文件已锁定") && $0.contains("G.JPG") }) == true &&
           peer.calls["day/g"] == nil &&
           Set(updates.compactMap { $0.committed?.id }).count == 4 &&
           peer.calls["day/a"] == 2 && peer.calls["day/b"] == 4 && peer.calls["day/f"] == 2,
           "连接恢复后只重试当前组，跳过独立异常，继续后面的照片")
    for shot in browser.list {
        for name in shot.files {
            expect(present(name) == ["C", "D", "G"].contains(shot.stem) &&
                   fm.fileExists(atPath: remote.appendingPathComponent(name).path), "整组保留并保护 NAS")
        }
    }
    peer.check = { _, _ in throw DeviceFailure.unauthorized }
    let pending = choices.filter { ["C", "D"].contains($0.shot.stem) }
    outcome = nil
    DispatchQueue.global().async {
        let result = Result { try browser.release(pending, device: peer, catalog: nil, in: bin) }
        DispatchQueue.main.async { outcome = result }
    }
    let deadline = Date().addingTimeInterval(3)
    while outcome == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard case .failure(DeviceFailure.unauthorized) = outcome, present("C.ARW"), present("D.ARW"),
          BinEntry.history(in: bin).count == 4 else { throw TestError("撤销授权后仍在回收") }
    let cache = RecycleSnapshot(root)
    for _ in 0..<100 { _ = try cache.current() }
    expect(cache.reads == 1, "未变的回收记录只解析一次")
    try fm.createDirectory(at: bin.appendingPathComponent("Restored"), withIntermediateDirectories: true)
    _ = try cache.current()
    expect(cache.reads == 2, "恢复记录变化后立刻失效")
    try library.quarantine(root: browser.root, device: peer, revokedPairing: "revoked")
    expect((try? exchange.check()) == nil, "真实授权变化必须阻止新页面")
    print("PASS · 人脸与索引通过新清单续传，撤权阻断，回收记录 100 次检查只加载一次")
    print("PASS · 组内任一 Mac 文件锁定时两份都不移动，不发起评分复核")
    print("PASS · 回收忽略过期离线提示，移动后断网整组回滚续跑，评分或文件不符仅跳过本组")
}
