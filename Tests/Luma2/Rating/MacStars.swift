import AppKit

// In-memory peer speaks the protected, stars-only device protocol. All file
// accesses are confined to the old-receipt fixture created by the test.
final class StarPeer: MacRatingDevice {
    let serviceID = "test-rating-service"
    let pairingID = "test-mac"
    var smbHost: String?
    var smbRoot = "library/photos"
    var smbChecks = 0
    let page = ProtectionPage(epoch: 2, token: "approved", folders: [], history: [:], cleared: 0, deletions: [])
    var known = Set<String>()
    var local: String?
    private let earlyLock = NSLock()
    private var requested = [String: [String]]()
    var earlyFrames: [String] { earlyLock.withLock { Array(Set(requested.values.flatMap { $0 })) } }
    var showTasks = false
    let library = UUID().uuidString.lowercased()
    var groups = [[String: Any]]()
    var archiveRoot: URL?
    var archiveCurrent = true
    var archiveOnline = true
    var archiveLegacy = false
    var archiveCalls = 0
    var archiveChanges = [String: String]()
    var history = [[String: Any]]()
    var sent = [[String: Any]]()
    var requestedInventory = false
    var starsOnly = false
    var watched: (([String:Any]) -> Void)?
    var onRatingCheck: (() -> Void)?
    var disconnect = false
    var failBeforeCommit = false

    func put(_ digest: String, stars: Int) {
        history.append(["id": UUID().uuidString, "photo": digest, "field": "rating", "initial": false,
                        "base": [String](), "source": "Web", "before": ["choices": [String:Int]()],
                        "after": ["choices": ["Web": stars]]])
    }

    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        if let root = archiveRoot, operation == "archive.cached" || operation == "archive.samples", let keys = payload["locations"] as? [String] {
            if archiveLegacy && operation == "archive.cached" { throw DeviceFailure.forbidden }
            archiveCalls += 1
            guard archiveOnline else { throw DeviceFailure.connection }
            var hits = [String: [String: [String: Any]]]()
            for group in groups {
                guard let key = group["location"] as? String, keys.contains(key),
                      let files = group["files"] as? [[String: String]] else { continue }
                for member in files {
                    guard let path = member["path"], let digest = member["sha256"] else { continue }
                    let url = root.appendingPathComponent(path)
                    guard let stamp = try? FileStamp.read(url), let sample = try? fileSample(url, stamp: stamp) else { continue }
                    hits[key, default: [:]][path] = ["size": stamp.size, "sha256": digest,
                        "sample": archiveChanges[path] ?? sample.base64EncodedString(),
                        "version": ["10","27",String(stamp.size),"1234567890","456"]]
                }
            }
            return ["state":"ok", "groups":hits, "missing":[String]()]
        }
        if archiveRoot != nil && operation == "protection.check" && payload["checkInventory"] != nil {
            return ["current": true, "inventoryCurrent": archiveCurrent]
        }
        if operation == "status", smbHost != nil { smbChecks += 1; return ["smbRoot": smbRoot] }
        if operation == "ratings.watch" {
            watched?(payload)
            throw DeviceFailure.connection
        }
        if operation == "ratings.check" {
            onRatingCheck?()
            let event = history.last { $0["photo"] as? String == payload["photo"] as? String }
            let stars = (event?["after"] as? [String:[String:Int]])?["choices"]?.values.first
            let version = event?["id"] as? String
            return ["current": stars == payload["expectedStars"] as? Int &&
                    payload["versions"] as? [String] == [version].compactMap { $0 }]
        }
        if operation == "protection.sync" {
            guard payload["records"] == nil else { throw TestError("评分同步发送了回收记录") }
            return try JSONSerialization.jsonObject(with: JSONEncoder().encode(page)) as! [String:Any]
        }
        if operation == "protection.ack" { return ["accepted": true] }
        if operation == "jobs.overview", showTasks, let local {
            let rows = ["pose", "gemma", "face"].map { queue -> [String: Any] in
                ["queue": queue, "frame": local, "state": "original", "early": earlyLock.withLock { requested[queue] != nil }]
            }
            return ["state": "ok", "policy": "2", "selectionWait": 106, "tasks": rows]
        }
        if operation == "jobs.early" {
            guard payload["token"] as? String == page.token, let module = payload["module"] as? String,
                  (showTasks ? ["pose", "gemma", "face"] : ["pose"]).contains(module),
                  let frames = payload["frames"] as? [String], payload.count == 3 else {
                throw TestError("手动请求只能发送核准的模块和画面版本")
            }
            earlyLock.withLock { requested[module] = frames }
            return ["state": "ok"]
        }
        if operation == "protection.check" {
            if payload["capabilities"] as? Bool == true && !earlyFrames.isEmpty {
                throw DeviceFailure.connection // independent index exchange is unavailable
            }
            return payload["early"] as? Bool == true ? ["current": true, "early": earlyFrames] : ["current": true]
        }
        if operation == "library.sync" {
            requestedInventory = true
            return ["online": true, "count": groups.count, "groups": groups, "invalidate": [], "complete": payload["cursor"] != nil,
                    "reset": payload["cursor"] == nil, "cursor": UUID().uuidString, "excluded": [], "aiExcluded": []]
        }
        if !groups.isEmpty {
            if operation == "cos.sync" { return ["entries": []] }
            if operation == "people.sync" { return ["events": [], "receipts": [], "reset": false, "complete": true] }
            if operation == "views.sync" || operation == "poses.sync" {
                return ["rows": [], "reset": false, "complete": true]
            }
        }
        guard let stamp = payload["protection"] as? [String: Any], stamp["token"] as? String == page.token,
              stamp["epoch"] as? Int == page.epoch else { throw TestError("缺少保护记录") }
        if operation == "ratings.match" {
            guard let photos = payload["photos"] as? [String], !photos.isEmpty, photos.count <= 256,
                  Set(photos).count == photos.count, payload.count == 2,
                  photos.allSatisfy({ Data(base64Encoded: $0)?.count == 32 }) else { throw TestError("核对请求越界") }
            return ["state": "ok", "known": photos.filter(known.contains)]
        }
        if operation == "ratings.sync", !groups.isEmpty, payload["scope"] as? String == "marks" {
            guard (payload["edits"] as? [[String: Any]])?.isEmpty == true else { throw TestError("暂停时提交了评分") }
            return ["scope": "marks", "events": [], "protected": true, "receipts": [], "complete": true, "reset": true]
        }
        guard operation == "ratings.sync", (payload["scope"] as? String) == (groups.isEmpty || starsOnly ? "stars" : nil),
              let edits = payload["edits"] as? [[String: Any]], edits.count <= 100 else { throw TestError("越权同步") }
        let after = (payload["cursor"] as? String).flatMap { cursor in
            history.firstIndex { $0["id"] as? String == cursor }
        }
        if failBeforeCommit && !edits.isEmpty { failBeforeCommit = false; throw DeviceFailure.connection }
        for edit in edits {
            guard edit["field"] as? String == "rating", edit["localFiles"] == nil, edit["observed"] == nil,
                  let digest = edit["photo"] as? String,
                  known.contains(digest) || (local == digest && payload["localOriginals"] as? [String] == [digest]
                      && payload["library"] as? String == library) else { throw TestError("发送了未核对的评分或其他字段") }
            sent.append(edit)
            if !history.contains(where: { $0["id"] as? String == edit["id"] as? String }) { history.append(edit) }
        }
        if disconnect && !edits.isEmpty { disconnect = false; throw DeviceFailure.connection }
        let rows = history.dropFirst((after ?? -1) + 1)
        let events: [[String: Any]] = rows.prefix(100).map { ["edit": $0, "actor": "fixture", "accepted": true] }
        var response: [String: Any] = ["events": events, "scope": "stars", "protected": true,
            "receipts": edits.map { ["id": $0["id"]!, "status": "accepted"] }, "complete": rows.count <= 100, "reset": after == nil]
        if local != nil {
            response["library"] = library
            response["serverTime"] = RatingChange.now
        }
        response["cursor"] = rows.prefix(100).last?["id"] ?? payload["cursor"]
        return response
    }
}

func testMacStars(_ directory: URL, digest: String, remote: Shot, local: Shot) throws {
    func open(_ name: String) throws -> Browser {
        let browser = Browser(try Ratings(directory.appendingPathComponent(name + ".sqlite")))
        browser.startLibrary()
        waitForPhotos(browser)
        return browser
    }
    let browser = try open("独立评分")
    let peer = StarPeer()
    let selection = browser.current?.id
    _ = try browser.exchangeStars(peer, protection: peer.page, flag: StopFlag())
    expect(peer.sent.isEmpty && browser.db.value(local) == 4, "NAS 未核对的旧星仅保留本机显示")
    peer.known = [digest]
    _ = try browser.exchangeStars(peer, protection: peer.page, flag: StopFlag())
    _ = try browser.exchangeStars(peer, protection: peer.page, flag: StopFlag())
    let first = peer.sent.first ?? [:]
    let values = first["after"] as? [String:[String:Int]]
    expect(peer.sent.count == 1 && first["initial"] as? Bool == true && first["photo"] as? String == digest &&
           values?["choices"] == ["旧版回执":4] && browser.current?.id == selection && browser.sharedCheckpoint == nil &&
           browser.db.identities.cached.isEmpty && browser.db.value(remote) == 4,
           "无需打开或重读旧照片，在原日期视图按 NAS 主片摘要发送一次无路径初始正星")
    expect(try browser.db.identities.ratingCursor() == nil, "单独评分不推进全量评分与整理的游标")
    print("PASS · 仅同步评分使用独立游标，旧回执按 NAS 已知主片匹配后只发送一次")

    for value in [0, 2, 4] {
        let view = try open("NAS当前\(value)")
        let nas = StarPeer()
        nas.known = [digest]
        nas.put(digest, stars: value)
        _ = try view.exchangeStars(nas, protection: nas.page, flag: StopFlag())
        expect(nas.sent.isEmpty && view.db.value(local) == value, "NAS 已有清分、改分或同分不得被旧回执覆盖")
    }
    let modified = try open("新版优先")
    let peer2 = StarPeer()
    peer2.known = [digest]
    let cleared = try modified.db.set(local, 0)
    peer2.disconnect = true
    do {
        _ = try modified.exchangeStars(peer2, protection: peer2.page, flag: StopFlag())
        expect(false, "断线时未尝试发送新版清分")
    } catch DeviceFailure.connection {}
    let resumed = try open("新版优先")
    _ = try resumed.exchangeStars(peer2, protection: peer2.page, flag: StopFlag())
    expect(peer2.sent.count == 1 && peer2.sent.first?["id"] as? String == cleared.id.uuidString &&
           resumed.db.value(remote) == 0 && resumed.db.identities.pendingLocal.isEmpty,
           "仅核验本人改分的旧本机副本，回执丢失时先拉取已确认操作，重启后不再发送")
    let changed = try browser.db.set(remote, 5)
    _ = try browser.exchangeStars(peer, protection: peer.page, flag: StopFlag())
    let outgoing = peer.sent.last
    expect(peer.sent.count == 2 && outgoing?["id"] as? String == changed.id.uuidString &&
           outgoing?["base"] as? [String] == [first["id"] as! String] && browser.db.value(remote) == 5,
           "在已同步的回执上再次评分，保留实际见到的共同版本")
    let verified = try remote.identifiedForAction()
    try browser.db.index([verified], receipts: [:])
    try browser.db.mark(verified, "favorite", true)
    _ = try browser.exchangeStars(peer, protection: peer.page, flag: StopFlag())
    expect(try browser.db.identities.pendingRatings([digest]).map { $0.0.field } == ["favorite"],
           "仅评分核对不能吞掉收藏待提交或全量游标")
    print("PASS · 新版改星、主动清分、回执丢失、重连、共同版本和收藏隔离")

    let automatic = try open("自动评分")
    let service = StarPeer()
    service.known = [digest]
    let location = String(remote.id.dropFirst(automatic.root.count + 1))
    let files = try remote.files.map { name in
        ["path": String(remote.path(name).dropFirst(automatic.root.count + 1)),
         "sha256": try streamHash(file(remote.path(name))).base64EncodedString()]
    }
    service.groups = [["location": location, "files": files, "revision": 1]]
    automatic.ratingPeer = { service }
    automatic.configureMacRatings(.automatic, pairing: service.pairingID)
    let before = automatic.current?.id
    let revised = try automatic.db.set(remote, 3)
    expect(automatic.sharedRatingStatus.contains("待提交") && automatic.db.value(local) == 3,
           "本机即时选片打星会提示待提交")
    let deadline = Date().addingTimeInterval(8)
    while (automatic.sharedCheckpoint?.ratingsReconciled != true || automatic.searching) && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    expect(service.sent.count == 1 && service.sent.first?["id"] as? String == revised.id.uuidString &&
           automatic.current?.id == before && automatic.sharedRatingMode == .automatic,
           "自动模式由浏览评分唤起并保持当前选片 " + automatic.sharedRatingStatus)
    try automatic.configureSharedRatings(.off)
    let disabled = try open("自动评分")
    expect(disabled.macRatingMode == .off, "明确暂停评分在重启后仍生效")
    print("PASS · 旧版评分配对直接进入共享图库，本机改分自动提交，显式暂停重启后生效")
    service.groups = []
    for mode in SharedRatingMode.allCases {
        let fresh = try open("全量\(mode.title)")
        let source = dir(fresh.root).standardizedFileURL.path
        let first = try SharedLibrary(fresh.db.url).receive(service, root: source, firstRatingMode: mode)
        let next = try SharedLibrary(fresh.db.url).receive(service, root: source)
        expect(!first.complete && first.ratingMode == mode && next.complete && next.ratingMode == mode,
               "首次明确选择的同步模式必须经得起中断续传")
    }
    print("PASS · 共享图库首页记录首次模式，续传保留手动与关闭")
}

func testZeroReceipt(_ directory: URL, local: Shot, digest: String) throws {
    let db = directory.appendingPathComponent("旧零重连.sqlite")
    func load() throws -> Browser {
        let view = Browser(try Ratings(db))
        view.startLibrary()
        waitForPhotos(view)
        return view
    }
    let peer = StarPeer(), view = try load()
    peer.known = [digest]
    _ = try view.exchangeStars(peer, protection: peer.page, flag: StopFlag())
    expect(peer.sent.isEmpty, "旧零不能生成清分")
    let score = try view.db.set(local, 3)
    peer.failBeforeCommit = true
    do {
        _ = try view.exchangeStars(peer, protection: peer.page, flag: StopFlag())
        expect(false, "缺少失败前的真实评分提交尝试")
    } catch DeviceFailure.connection {}
    let resumed = try load()
    _ = try resumed.exchangeStars(peer, protection: peer.page, flag: StopFlag())
    expect(peer.sent.count == 1 && peer.sent.first?["id"] as? String == score.id.uuidString &&
           peer.sent.first?["initial"] as? Bool == false,
           "旧零记录上的新版正星在提升后断线，重启仍能按原编号补发")
    print("PASS · 旧版零不构成清分，后续本人评分仍可跨启动续传")
}

func testRatingPages(_ source: Browser) throws {
    let view = Browser(try Ratings(source.db.directory.appendingPathComponent("多页回执.sqlite")))
    let previous = source.db.identities.corrections.previousCopies
    view.db.identities.installPreviousCopies(previous)
    let peer = StarPeer()
    peer.known = Set(previous.agreedStars.keys)
    guard peer.known.count > 100, let selected = peer.known.first else { throw TestError("需要多页回执") }
    for i in 0..<100 { peer.put(Data(repeating: UInt8(i), count: 32).base64EncodedString(), stars: 1) }
    peer.put(selected, stars: 0)
    peer.put(selected, stars: 5)
    _ = try view.exchangeStars(peer, protection: peer.page, flag: StopFlag())
    let photos = peer.sent.compactMap { $0["photo"] as? String }
    expect(Set(photos) == peer.known.subtracting([selected]) && photos.count == peer.known.count - 1 &&
           RatingSnapshot(view.db).rating(identity: selected).conflict != nil && view.db.identities.cached.isEmpty,
           "拉完所有历史页才分批补旧星，保留末页已有清分与正星冲突")
    print("PASS · 跨百条回放和提交，末页已有冲突不会被旧回执覆盖")
}

func checkOfflineCopies(_ root: URL, jpeg: Data) throws {
    let base = root.appendingPathComponent("共享核验")
    let local = base.appendingPathComponent("Mac")
    let nas = base.appendingPathComponent("尚未挂载")
    try fm.createDirectory(at: local, withIntermediateDirectories: true)
    let image = local.appendingPathComponent("A.JPG")
    try jpeg.write(to: image)
    try (jpeg + Data([1])).write(to: local.appendingPathComponent("独有.JPG"))
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let browser = Browser(db)
    browser.root = nas.path
    browser.onMac = true
    browser.loadMac(catalog: nil, roots: [local])
    waitForPhotos(browser)
    guard let a = browser.list.firstIndex(where: { $0.main == "A.JPG" }) else { throw TestError("未找到 Mac 原片") }
    browser.select(a)
    browser.rate(3)
    let peer = StarPeer()
    let digest = try streamHash(image).base64EncodedString()
    peer.groups = [["revision": 1, "location": "renamed",
                    "files": [["path": "renamed.JPG", "size": jpeg.count, "sha256": digest]]]]
    let library = try SharedLibrary(db.url)
    _ = try library.receive(peer, root: nas.path)
    _ = try library.receive(peer, root: nas.path)
    browser.onMac = false
    browser.load(checkShared: false)
    waitForPhotos(browser)
    let deadline = Date().addingTimeInterval(5)
    while browser.list.count != 2 && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    browser.setFilter(.rated)
    waitForPhotos(browser)
    guard let shot = browser.current else { throw TestError("共享索引覆盖了本机修改") }
    expect(browser.copies(of: shot).count == 2 && shot.main == "A.JPG" && browser.offlineCount == 0 &&
           render(Request(shot: shot, quality: .detail)) != nil,
           "NAS 未挂载时也能用共享清单核验本机副本，从本机读取原片")
    browser.setFilter(.all)
    browser.setLocationFilter(.localOnly)
    waitForPhotos(browser)
    expect(browser.list.map(\.main) == ["独有.JPG"] && browser.current?.browseID != nil,
           "共享清单排除不可能相同的本机独有照片，无须打开整库原片")
    print("PASS · 已配对的共享索引离线去重，不读取无关本机原片")
}

func testRatedUpload(_ parent: URL, image: CGImage, early: Bool = false, matrix: Bool = false, paused: Bool = false) throws {
    let base = parent.appendingPathComponent(paused ? "PausedEarly" : matrix ? "PhotoTasks" : early ? "EarlyUpload" : "RatedUpload")
    let local = base.appendingPathComponent("Mac"), nas = base.appendingPathComponent("NAS")
    for folder in [local, nas] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let raw = local.appendingPathComponent("Local.ARW")
    try Data("local-only".utf8).write(to: raw)
    let jpg = local.appendingPathComponent("Local.JPG")
    let out = CGImageDestinationCreateWithURL(jpg as CFURL, "public.jpeg" as CFString, 1, nil)!
    let tags = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2025:11:01 12:34:56"]]
    CGImageDestinationAddImage(out, image, tags as CFDictionary)
    guard CGImageDestinationFinalize(out) else { throw TestError("临时照片写入失败") }
    let peer = StarPeer(), digest = try streamHash(raw).base64EncodedString()
    let known = nas.appendingPathComponent("Other.JPG")
    try Data("another".utf8).write(to: known)
    peer.groups = [["location": "other", "revision": 1,
                    "files": [["path": "Other.JPG", "sha256": try streamHash(known).base64EncodedString()]]]]
    peer.local = digest
    var settings = LibrarySettings()
    settings.source = nas.path
    settings.destination = local.path
    settings.save()
    defer { LibrarySettings.reset() }
    let client = try Browser(Ratings(base.appendingPathComponent("paired.sqlite")))
    client.ratingPeer = { peer }
    client.configureMacRatings(.automatic, pairing: peer.pairingID)
    client.startLibrary()
    waitForPhotos(client)
    func sync() {
        client.resumePairedLibrary()
        let end = Date().addingTimeInterval(5)
        while Date() < end && (client.checkingProtection || client.macLoading || client.scanning != nil || client.copying != nil) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        expect(client.sharedCheckpoint?.ratingsReconciled == true, "评分未合并 " + client.sharedRatingStatus)
    }
    sync()
    guard let shot = client.mac.managedPhotos.first(where: { $0.main == "Local.ARW" }) else {
        throw TestError("未载入本机原片")
    }
    var now = Date()
    client.transfers.clock = { now }
    let archiveDay = nas.appendingPathComponent("2025/2025-11-01")
    let automaticJob = TransferJob(route: .backup, source: local.path, destination: nas.path,
                                   items: [BatchInput(photo: shot, rating: 4)], automatic: true)
    var manualJob = automaticJob
    manualJob.automatic = nil
    client.excluded.insert(local.path)
    client.runEarly([shot], module: .gemma)
    expect(client.notice.contains("排除自动传输") && peer.earlyFrames.isEmpty &&
           !client.canStart(automaticJob) && client.canStart(manualJob),
           "排除本机目录后，提前执行与已排队的自动上传必须跳过，手动传输仍可用 · " + client.notice + " · " + shot.folder + " · " + local.path)
    client.excluded.remove(local.path)
    if early {
        client.transfers.volumes.writableNAS = { dir($0) }
        if matrix {
            _ = try client.db.set(shot, 3)
            sync()
            peer.showTasks = true
            client.toggleTasks()
            guard let page = client.workspace?.tool as? TaskWorkspace else { throw TestError("未进入后台任务") }
            page.showPhotos(.pose)
            func wait(_ ready: () -> Bool) throws {
                let until = Date().addingTimeInterval(6)
                while !ready(), Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
                guard ready() else { throw TestError("未收到照片明细或手动请求回执 " + page.connection) }
            }
            try wait { page.matrix?.rows.first?.items[.face] != nil }
            for module in [TaskQueue.pose, .gemma, .face] {
                guard let row = page.matrix?.rows.first, row.photo == digest, let item = row.items[module]?.first,
                      item.state == .original, page.canRunEarly(item) else { throw TestError("不能从明细提前执行 " + module.title) }
                page.inspect(item)
                page.runEarly(item)
                try wait { page.inspected?.early == true }
            }
            try wait { page.matrix?.rows.first?.items[.upload]?.first?.state == .completed }
            let tasks = page.matrix?.rows.first?.items ?? [:]
            let linked = [TaskQueue.pose, .gemma, .face].compactMap { tasks[$0]?.first.flatMap(page.prerequisite) }
            guard linked.count == 3, Set(linked.map(\.id)).count == 1, let upload = linked.first,
                  upload.queue == .upload, upload.photo == digest, upload.filename == shot.main,
                  upload.transferID == client.transfers.jobs.first(where: { $0.destination == nas.path })?.id else { throw TestError("三项分析应追到同一组原片上传") }
            page.inspect(upload)
            guard page.inspected?.queue == .upload else { throw TestError("前置同步未展开") }
            client.toggleTasks()
        } else {
            if paused {
                client.toggleTasks()
                (client.workspace!.tool as! TaskWorkspace).perform(.pause, queue: .ratings)
                client.toggleTasks()
                let wait = Date().addingTimeInterval(5)
                while (client.checkingProtection || client.scanning != nil) && Date() < wait {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                }
                expect(client.holds.holds(.ratings), "评分应保持暂停")
            }
            client.runEarly([shot], module: .pose)
        }
        let end = Date().addingTimeInterval(8)
        while Date() < end && !client.transfers.jobs.contains(where: { $0.destination == nas.path && $0.complete }) {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        let frame = try digest + "." + streamHash(jpg).base64EncodedString()
        guard peer.earlyFrames == [frame], peer.sent.count == (matrix ? 1 : 0),
              client.transfers.jobs.filter({ $0.destination == nas.path }).count == 1,
              let job = client.transfers.jobs.first(where: { $0.destination == nas.path }),
              job.proofs[shot.id]?.count == 2, job.complete,
              try Data(contentsOf: nas.appendingPathComponent("2025/2025-11-01/Local.ARW")) == Data(contentsOf: raw),
              try Data(contentsOf: nas.appendingPathComponent("2025/2025-11-01/Local.JPG")) == Data(contentsOf: jpg)
        else { throw TestError("手动白模未立即上传所选未评分照片组 " + client.transfers.status + client.transfers.details + client.sharedRatingStatus) }
        try fm.removeItem(at: job.url)
        print(matrix ? "PASS · 照片明细中白模、Gemma 与人脸检测共用同一个完整原片回执" : "PASS · 手动白模独立于评分，整组回读后保留本机原片")
        return
    }
    client.toggleTasks()
    (client.workspace!.tool as! TaskWorkspace).perform(.pause, queue: .manual)
    client.toggleTasks()
    peer.starsOnly = true
    var lastWatch = [String:Any]()
    peer.watched = { request in DispatchQueue.main.async { lastWatch = request } }
    client.transfers.volumes.writableNAS = { _ in throw DeviceFailure.connection }
    _ = try client.db.set(shot, 1)
    sync()
    now.addTimeInterval(8)
    _ = try client.db.set(shot, 4)
    now.addTimeInterval(2)
    sync()
    let latest = peer.sent.last?["after"] as? [String: [String: Int]]
    expect(peer.sent.last?["photo"] as? String == digest && latest?["choices"] == ["Mac": 4],
           "仅本机原片评分应先于传输送达 " + client.sharedRatingStatus)
    let deadline = Date().addingTimeInterval(2)
    while client.watchingRatings && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    expect(lastWatch["scope"] as? String == "stars" && lastWatch["people"] == nil &&
           lastWatch["cursor"] as? String == peer.sent.last?["id"] as? String, "单独暂停人工修改后仅监听最新星级游标")
    client.toggleTasks()
    peer.starsOnly = false
    (client.workspace!.tool as! TaskWorkspace).perform(.resume, queue: .manual)
    client.toggleTasks()
    now.addTimeInterval(7)
    sync()
    func uploads() -> [TransferJob] { client.transfers.jobs.filter { $0.destination == nas.path } }
    expect(uploads().isEmpty, "末次评分尚未稳定即传输")
    now.addTimeInterval(1)
    sync()
    guard uploads().count == 1, let interrupted = uploads().first, interrupted.resumePending == true,
          interrupted.proofs.isEmpty else { throw TestError("SMB 断线后未保留一次待重试上传 " + client.transfers.status) }
    client.transfers.volumes.writableNAS = { dir($0) }
    client.excluded.insert(archiveDay.path)
    sync()
    expect(uploads().first?.ratingWithdrawn == true && uploads().first?.resumePending == false &&
           client.transfers.uploadHeads[digest] == nil && !fm.fileExists(atPath: archiveDay.path) && fm.fileExists(atPath: raw.path),
           "排除 NAS 目标日期后应停止已在重试的自动上传并保留本机原片")
    client.excluded.remove(archiveDay.path)
    _ = try client.db.set(shot, 0)
    sync()
    expect(uploads().first?.resumePending == false && uploads().first?.proofs.isEmpty == true,
           "清分应撤销尚未回读的独立评分上传")
    _ = try client.db.set(shot, 4)
    sync()
    now.addTimeInterval(10)
    sync()
    sync()
    guard uploads().count == 1, let job = uploads().first, job.id == interrupted.id,
          job.items.first?.rating == 4, job.complete, job.proofs[shot.id]?.count == 2,
          try Data(contentsOf: nas.appendingPathComponent("2025/2025-11-01/Local.ARW")) == Data(contentsOf: raw),
          try Data(contentsOf: nas.appendingPathComponent("2025/2025-11-01/Local.JPG")) == Data(contentsOf: jpg)
    else { throw TestError("重连后复用上传并保留 Mac 原片 " + client.transfers.status + client.transfers.details) }
    try fm.removeItem(at: job.url)
    print("PASS · 配对 Mac 先同步评分，末次评分稳定十秒后上传，SMB 断线恢复仅一份整组回执")
}
