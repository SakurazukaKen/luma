import AppKit
import CryptoKit

// Device protocol fixture, with the same pagination as protection.sync and library.sync.
private final class ResultDevice: MacRatingDevice {
    let pairingID = "paired-mac"
    let webEdit = UUID().uuidString
    let serviceID = "test-pair"
    var operations = [String]()
    var backgroundOnly = false
    var includePending = false
    var resetCursor = false
    var token = "approved"
    var epoch = 1, cleared = 0
    var cursor = "done"
    var publish: SharedResults.Call?
    var faces: SharedResults.Call?
    var annotationsUnavailable = false
    var revoked = false
    var disconnected = false
    var interrupt = false
    var tile: Data?
    var blocked = ["private"]
    var invalidGemma = [String: Int]()
    var restored = [SharedRemoval]()
    var manifest = false
    var digest = Data(repeating: 7, count: 32).base64EncodedString()

    func call(_ operation: String, _ input: [String: Any]) throws -> [String: Any] {
        if backgroundOnly && Thread.isMainThread { throw fault("同步请求不能阻塞主线程") }
        if operation == "jobs.selection" { return ["remaining": 120] }
        operations.append(operation)
        if revoked { throw DeviceFailure.unauthorized }
        if disconnected { throw DeviceFailure.connection }
        if let faces, operation.hasPrefix("faces.") { return try faces(operation, input) }
        if let publish, ["semantic.sync", "semantic.publish", "surface.publish"].contains(operation) {
            return try publish(operation, input)
        }
        switch operation {
        case "jobs.overview":
            return ["state": "ok", "policy": "1", "selectionWait": 0,
                    "tasks": ["gemma", "pose", "face"].map { ["queue": $0, "frame": digest, "state": "completed"] }]
        case "faces.groups": return ["state":"unavailable"]
        case "ratings.sync":
            guard (input["protection"] as? [String:Any])?["token"] as? String == token else {
                throw fault("未核对保护记录")
            }
            let edit: [String: Any] = ["id": webEdit, "photo": digest, "field": "rating", "initial": false,
                "base": [], "source": "Web", "before": ["choices": [String:Int]()], "after": ["choices": ["Web": 5]]]
            return ["scope": input["scope"] as? String ?? "all", "events": input["cursor"] == nil ? [["edit": edit, "actor": "web", "accepted": true]] : [],
                    "cursor": webEdit, "complete": true, "receipts": [], "protected": true, "reset": false]
        case "cos.sync": return ["entries": []]
        case "people.sync":
            if annotationsUnavailable { throw DeviceFailure.forbidden }
            return ["events": [], "receipts": [], "reset": false, "complete": true]
        case "views.sync", "poses.sync": return ["rows": [], "reset": false, "complete": true]
        case "protection.sync":
            guard Set(input.keys).isSubset(of: ["token", "epoch", "initialSync", "after"]) else {
                throw fault("仅同步 AI 时不上传本机回收记录")
            }
            return ["epoch": epoch, "token": token, "folders": blocked, "history": [:],
                    "cleared": cleared, "deletions": [], "invalidGemma": invalidGemma,
                    "restored": try JSONSerialization.jsonObject(with: JSONEncoder().encode(restored))]
        case "protection.ack":
            guard input["token"] as? String == token, input["epoch"] as? Int == epoch,
                  input.count == 2 else { throw fault("只能确认当前授权") }
            return ["accepted": true]
        case "library.thumbnails":
            guard let tile, input["token"] as? String == token, input["inventory"] as? String == "done",
                  let revisions = input["revisions"] as? [Int], input.count == 3,
                  operations.contains("semantic.sync"), Set(revisions).isSubset(of: [1, 2]) else {
                throw fault("应先同步索引，缩略图请求只能包含授权、清单与版本号")
            }
            return ["state": "ok", "tiles": Dictionary(uniqueKeysWithValues: revisions.map { (String($0), tile.base64EncodedString()) })]
        case "library.sync":
            if interrupt && input["cursor"] == nil && input["priority"] as? String != "album" {
                throw fault("首批应优先当前浏览目录，只能发送 NAS 相对路径")
            }
            guard input["policy"] as? Int == epoch, Set(input.keys).isSubset(of: ["policy", "cursor", "priority"]) else {
                throw fault("不能上报 Mac 信息")
            }
            let first = input["cursor"] == nil || resetCursor
            if !first && interrupt { throw DeviceFailure.connection }
            resetCursor = false
            let album = first ? "album" : "private"
            let group: [String: Any] = ["revision": first ? 1 : 2, "location": album + "/a",
                "files": [["path": album + "/a.jpg", "sha256": digest]]]
            var groups = [group]
            if includePending && !first {
                groups.append(["revision": 3, "location": "pending/a",
                               "files": [["path": "pending/a.jpg", "sha256": digest]]])
            }
            return ["online": true, "thumbnails": tile == nil ? 0 : 1, "reset": first, "count": includePending ? 3 : 2, "groups": groups, "invalidate": [],
                    "complete": !first, "cursor": first ? "next" : cursor, "excluded": [], "aiExcluded": []]
        case "protection.check":
            if input["early"] as? Bool == true {
                guard input.count == 2, input["token"] as? String == token else { throw fault("提前执行检查范围错误") }
                return ["current": true, "early": [String]()]
            }
            if let prior = input["checkInventory"] as? String {
                return ["current": input["token"] as? String == token, "inventoryCurrent": prior == cursor]
            }
            guard input["token"] as? String == token, input["capabilities"] as? Bool == true,
                  input.count == 2 else { throw fault("未核对同步授权") }
            return ["current": true, "gemmaPublish": 1, "gemmaManifest": manifest ? 1 : 0, "surfacePublish": 1,
                    "gemmaApproved": true, "surfaceApproved": true, "faceExchange": faces == nil ? 0 : 1]
        case "semantic.sync":
            if manifest {
                guard input["token"] as? String == token, input["inventory"] as? String == "done",
                      input["dimensions"] as? Int == 768,
                      input["profile"] as? String == SemanticProfile.gemma560.remoteID else {
                    throw fault("缺少已核对的清单或版本")
                }
                var reply: [String: Any] = ["state": "ok", "token": token, "dimensions": 768,
                                            "profile": SemanticProfile.gemma560.remoteID]
                if let fetch = input["fetch"] as? [[String: String]] {
                    guard fetch == [["location": "album/a", "frame": digest]], !blocked.contains("album")
                    else { throw fault("不能请求已排除的向量") }
                    let vector = (Data(count: 3068) + Data([0, 0, 128, 63])).base64EncodedString()
                    reply["rows"] = [["location": "album/a", "frame": digest, "vector": vector]]
                } else {
                    guard input["manifest"] as? Bool == true else { throw fault("必须先核对索引") }
                    reply["complete"] = true
                    reply["cursor"] = "received"
                    reply["reset"] = input["cursor"] == nil
                    reply["rows"] = input["cursor"] == nil ? [["location": "album/a", "frame": digest]] : []
                }
                return reply
            }
            guard input["token"] as? String == token, input["inventory"] as? String == "done",
                  let profile = input["profile"] as? String, profile == SemanticProfile.gemma560.remoteID,
                  input.count == 3 || input["cursor"] as? String == "received" else { throw fault("只能请求所选 Gemma 向量") }
            let vector = (Data(count: 3068) + Data([0, 0, 128, 63])).base64EncodedString()
            let rows = ["album/a", "private/a", "pending/a"].map { ["location": $0, "frame": digest, "vector": vector] }
            return ["state": "ok", "token": token, "profile": profile, "complete": true,
                    "reset": true, "cursor": "received", "rows": rows]
        default: throw fault("不允许的请求 " + operation)
        }
    }
}

func checkFirstResultSync(_ directory: URL) throws {
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let root = "/Volumes/synthetic-nas"
    let device = ResultDevice()
    let library = try SharedLibrary(db.url, inventory: .results)
    var pages = [Int]()
    let snapshot = try library.resultInventory(device, root: root, flag: StopFlag()) { pages.append($0) }
    guard pages == [1, 2], snapshot.photos.count == 2, snapshot.state.cursor == "done",
          snapshot.state.ratingMode == nil, snapshot.state.ratingsReconciled != true,
          snapshot.state.resultSelection == nil,
          try SharedLibrary(db.url).snapshot(root: root) == nil,
          let policy = try library.protection(), !policy.pending,
          policy.access(local: []).exclusion(root + "/private") != nil,
          device.operations == ["protection.sync", "protection.ack", "library.sync", "library.sync"] else {
        throw fault("首轮只核对授权和分页索引，不切换浏览来源或启用共享")
    }
    print("PASS · first AI-only inventory, permissions and progress without shared browsing or edits")

    let follow = SharedResultSelection(meshes: true)
    let both = SharedResultSelection(gemma: true, meshes: true)
    let vectors = SharedResultSelection(gemma: true)
    _ = try library.configureResults(both, for: snapshot.state)
    let flag = StopFlag()
    device.resetCursor = true
    let cancelled = try? library.resultInventory(device, root: root, flag: flag) { _ in flag.stop() }
    guard cancelled == nil, let partial = try library.checkpoint(), !partial.complete,
          partial.cursor == "next", partial.resultSelection == both,
          try library.configureResults(vectors, for: partial).resultSelection == vectors,
          (try? library.configureResults(both, for: partial)) == nil,
          try library.configureResults(nil, for: partial).resultSelection == nil else {
        throw fault("停止时保留已接收页面，离线仍可关闭跟随")
    }
    let resume = try SharedLibrary(db.url, inventory: .results)
    var resumedPages = [Int]()
    let finished = try resume.resultInventory(device, root: root, flag: StopFlag()) { resumedPages.append($0) }
    guard resumedPages == [1], finished.state.resultSelection == nil, finished.photos.count == 2 else {
        throw fault("下次手动同步应从中断处继续并遵守取消跟随的选择")
    }
    print("PASS · cancelled inventory resumes from the stored page and permits offline opt-out")
    _ = try resume.configureResults(follow, for: finished.state)
    let ordinary = try SharedLibrary(db.url)
    guard try ordinary.checkpoint() == nil else { throw fault("跟随选项不能启用普通共享") }
    let wrong = try ordinary.receive(device, root: root + "-other")
    guard wrong.resultSelection == nil else { throw fault("其他来源不得继承授权") }
    _ = try ordinary.receive(device, root: root)
    let manual = try ordinary.receive(device, root: root)
    guard manual.complete, manual.resultSelection == follow, manual.ratingsReconciled != true else {
        throw fault("首次明确手动同步同一来源时才承接所选结果")
    }
    _ = try ordinary.configureResults(nil, for: manual)
    guard try ordinary.receive(device, root: root).resultSelection == nil else {
        throw fault("关闭跟随后旧授权不得复活")
    }
    print("PASS · AI follow-up carried only to the paired source on manual shared sync, revocable")

    // The two inventory cursors can coexist, but share a protection watermark.
    // Reconciliation in either one must revoke both grants before the next page.
    for first in [ordinary, resume] {
        let manual = try ordinary.receive(device, root: root)
        _ = try ordinary.configureResults(both, for: manual)
        let alone = try resume.resultInventory(device, root: root, flag: StopFlag()) { _ in }
        _ = try resume.configureResults(follow, for: alone.state)
        device.epoch += 1
        device.cleared = device.epoch
        device.token = "after-clear-\(device.epoch)"
        _ = try first.reconcileProtection(device, root: root)
        guard try ordinary.checkpoint()?.resultSelection == vectors, try resume.checkpoint()?.resultSelection == nil
        else { throw fault("跨代清除必须撤回两套清单中的网格跟随，保留向量选择") }
        guard try ordinary.receive(device, root: root).resultSelection?.meshes != true else {
            throw fault("接管清单不可恢复已撤销的网格选择")
        }
        let restored = try ordinary.configureResults(follow, for: ordinary.checkpoint()!)
        guard restored.resultSelection == follow, try ordinary.receive(device, root: root).resultSelection == follow else {
            throw fault("清除后应允许重新勾选网格")
        }
        device.epoch += 1
        device.cleared = device.epoch
        device.token = "new-clear-\(device.epoch)"
        guard try ordinary.receive(device, root: root).resultSelection == nil else {
            throw fault("首个新页面不能继续沿用核对前的网格授权")
        }
    }
    print("PASS · full clear revokes both inventories' mesh follow-up until explicit re-selection")
}

func checkFirstResultAction(_ directory: URL) throws {
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let browser = Browser(db)
    browser.root = "/Volumes/synthetic-nas"
    let device = ResultDevice()
    device.backgroundOnly = true
    device.includePending = true
    // A restored copy has not yet been reported to the server. Withhold the
    // affected target without publishing the record or blocking unrelated photos.
    let folder = directory.appendingPathComponent("Recycle/Restored")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let member = BinMember(original: file(browser.root + "/pending/a.jpg"), stamp: try FileStamp.read(db.url),
                           digest: Data(base64Encoded: device.digest)!)
    let record = BinEntry(members: [member], retained: [])
    try JSONEncoder().encode(record).write(to: record.manifest(folder))
    let selection = SharedResultSelection(gemma: true)
    browser.syncResults(using: { device }, selection: selection, follow: true, verifyLegacy: false)
    guard browser.resultSync != nil, !browser.resultProgress.isEmpty else { throw fault("缺少可停止的任务") }
    let deadline = Date().addingTimeInterval(5)
    while browser.resultSync != nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    let inventory = try SharedLibrary(db.url, inventory: .results)
    guard browser.resultSync == nil, browser.sharedCheckpoint == nil, browser.sharedSync == nil,
          browser.resultSummary.contains("接收 1"), !browser.resultSummary.contains("网格"),
          try inventory.checkpoint()?.resultSelection == selection,
          try inventory.protection()?.hasLocalChanges(directory: directory) == true,
          try SharedLibrary(db.url).checkpoint() == nil,
          device.operations == ["protection.sync", "protection.ack", "library.sync", "library.sync",
                                "protection.check", "semantic.sync"] else {
        throw fault("一次操作只交换授权和所选 AI 结果 " + browser.resultSummary)
    }
    browser.toggleTasks()
    guard let page = browser.workspace?.tool as? TaskWorkspace,
          page.overview.queues[.semanticSync]?.count == 1,
          page.overview.queues[.semanticSync]?.first?.state == .completed,
          page.overview.queues[.semanticSync]?.first?.photo == device.digest,
          page.overview.queues[.gemma] == nil else { throw fault("交换已有向量应单列一项索引同步，不新增推理") }
    browser.toggleTasks()
    print("PASS · one manual action receives only approved Gemma rows off the main thread, withholds unreported restores")

    let saved = try inventory.checkpoint()
    let full = try inventory.configureResults(.init(gemma: true, meshes: true), for: saved!)
    browser.syncResults(using: { throw DeviceFailure.connection }, selection: selection, follow: true,
                        verifyLegacy: false, displayed: full)
    let disconnection = Date().addingTimeInterval(5)
    while browser.resultSync != nil && Date() < disconnection { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard browser.resultSync == nil, try inventory.checkpoint()?.resultSelection == selection else {
        throw fault("仅撤回网格跟随须先在本机生效，即使设备未连接")
    }
    print("PASS · narrowing follow-up to vectors is durable before pairing or network access")

    browser.syncResults(using: { throw DeviceFailure.connection }, selection: selection, follow: false,
                        verifyLegacy: false, displayed: saved)
    let end = Date().addingTimeInterval(5)
    while browser.resultSync != nil && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard browser.resultSync == nil, try inventory.checkpoint()?.resultSelection == nil else {
        throw fault("取消跟随不能因当次连接失败而丢失")
    }
    print("PASS · opting out takes effect even when the requested one-shot transfer fails")

    let previous = try inventory.configureResults(.init(meshes: true), for: inventory.checkpoint()!)
    device.operations.removeAll()
    device.epoch = 2
    device.cleared = 2
    device.token = "cleared-with-preselected-meshes"
    browser.syncResults(using: { device }, selection: .init(meshes: true), follow: true,
                        verifyLegacy: false, displayed: previous)
    let refresh = Date().addingTimeInterval(5)
    while browser.resultSync != nil && Date() < refresh { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard browser.resultSync == nil, try inventory.checkpoint()?.resultSelection == nil,
          device.operations == ["protection.sync", "protection.ack", "library.sync"] else {
        throw fault("本次才收到清除记录时不得重新保存或发送清除前预选的网格")
    }
    print("PASS · a newly received clear forces fresh approval of a preselected mesh grant")
}

func checkFirstResultUpload(_ db: Ratings, root: String, local: Shot, token: String, cursor: String,
                            publish: @escaping SharedResults.Call) throws {
    let browser = Browser(db)
    browser.root = root
    browser.mac.photos = [local]
    let device = ResultDevice()
    device.backgroundOnly = true
    device.token = token
    device.cursor = cursor
    device.publish = publish
    let both = SharedResultSelection(gemma: true, meshes: true)
    browser.syncResults(using: { device }, selection: both, follow: false, verifyLegacy: false)
    let deadline = Date().addingTimeInterval(5)
    while browser.resultSync != nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard browser.resultSync == nil, browser.sharedCheckpoint == nil, browser.sharedSync == nil,
          try SharedLibrary(db.url, inventory: .results).checkpoint()?.resultSelection == nil,
          try SharedLibrary(db.url).checkpoint() == nil,
          device.operations == ["protection.sync", "protection.ack", "library.sync", "library.sync",
                                "protection.check", "semantic.sync", "semantic.publish", "surface.publish"]
    else { throw fault("首次手动同步所选网格和向量失败 " + browser.resultSummary) }
    print("PASS · a single first-run action publishes the selected synthetic SAM mesh and Gemma vector")
}

func checkAutomaticLibrary(_ directory: URL) throws {
    let settings = LibrarySettings()
    defer { settings.save() }
    var paired = settings
    paired.source = directory.appendingPathComponent("offline").path
    paired.save()
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let device = ResultDevice()
    let fileData = Data("temporary original".utf8)
    device.digest = Data(SHA256.hash(data: fileData)).base64EncodedString()
    let earlier = try SharedLibrary(db.url)
    _ = try earlier.receive(device, root: paired.source, firstRatingMode: .manual)
    _ = try earlier.receive(device, root: paired.source)
    try db.set("升级前操作", 3)
    let mac = Browser(db)
    device.manifest = true
    device.annotationsUnavailable = true
    device.backgroundOnly = true
    mac.ratingPeer = { device }
    mac.startLibrary()
    let end = Date().addingTimeInterval(4)
    while Date() < end && (mac.current.map(db.value) != 5 || mac.sharedRatingMode != .automatic || mac.searching) {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    guard !mac.online, mac.current.map(db.value) == 5, mac.sharedRatingMode == .automatic else {
        throw fault("已配对的手动图库在 SMB 离线时应自动收到 Web 评分 " + mac.sharedRatingStatus)
    }
    let backups = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    guard try backups.filter({ $0.lastPathComponent.hasPrefix("Before") }).contains(where: {
        try Ratings($0.appendingPathComponent("ratings.sqlite")).stars["升级前操作"] == 3
    }) else { throw fault("升级前应备份最新本机数据库") }
    print("PASS · 手动图库升级先备份，SMB 断开时仍自动同步 Web 评分")

    let index = try SemanticIndex(directory: directory, profile: .gemma560)
    let publicPhoto = mac.library.first { $0.folder == paired.source + "/album" }
    let access = try mac.currentAnalysisAccess()
    let people = PeopleSession(mac)
    people.start()
    let deadline = Date().addingTimeInterval(3)
    while Date() < deadline && people.busy { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard let publicPhoto, (try? index.reference(publicPhoto, access: access)) != nil,
          people.source == .local, !people.blocked else {
        throw fault("人脸不可用应回到本机，Gemma 无需额外启用即可取得兼容向量 " + mac.sharedRatingStatus + people.issue)
    }
    guard mac.resultProgress.contains("接收 1"), (try? mac.semantic.progress()) == nil else {
        throw fault("自动向量交换必须独立显示进度，不产生推理任务 " + mac.resultProgress)
    }
    print("PASS · 人脸故障独立回退本机，SMB 离线仍可取得 Gemma 结果")

    // The mount and the device service have independent lifetimes.
    device.annotationsUnavailable = false
    device.disconnected = true
    mac.applySearch(PhotoSearch(), semantic: .reference(id: publicPhoto.id, frame: device.digest))
    guard until({ !mac.searching }), mac.resultCounts.coverage == 1, mac.list.map(\.id) == [publicPhoto.id],
          mac.resultCounts.offline == 1 else {
        throw fault("离线时图库参考可直接检索已同步范围，无需安装编码器 " + mac.notice)
    }
    mac.applySearch(PhotoSearch())
    guard until({ !mac.searching }) else { throw fault("退出离线检索超时") }
    print("PASS · 原片与设备服务均离线，按图库参考检索已覆盖画面")
    let original = URL(fileURLWithPath: publicPhoto.path(publicPhoto.main))
    try fm.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fileData.write(to: original)
    let center = NSWorkspace.shared.notificationCenter
    center.post(name: NSWorkspace.didWakeNotification, object: nil)
    func until(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && !condition() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return condition()
    }
    guard until({ mac.online && mac.current.map(db.value) == 5 && mac.sharedRatingStatus.contains("待重试") }) else {
        throw fault("唤醒后设备服务断开，SMB 原片与已缓存的评分仍应可用 " + mac.sharedRatingStatus)
    }
    try publicPhoto.validateShared(publicPhoto.main)
    device.blocked.append("album")
    device.epoch += 1
    device.token = "after-exclusion"
    device.disconnected = false
    guard until({ mac.aiExclusion(publicPhoto.folder) != nil && mac.sharedSync == nil }),
          (try? index.reference(publicPhoto, access: mac.currentAnalysisAccess())) == nil,
          mac.current.map(db.value) == 5, mac.notice.isEmpty else {
        throw fault("临时故障应自动恢复，新的 AI 排除阻止旧结果回流，保留原片和评分")
    }
    print("PASS · 唤醒仅 SMB 可用，设备服务自动重连后优先删除已排除结果")

    let hits = PeopleMatches(cacheIDs: [publicPhoto.cacheID], total: 1, represented: 1)
    let filter = PeopleFilter(source: .local, version: "local", selection: .init(), matches: hits)
    mac.applyPeople(filter, search: PhotoSearch())
    guard until({ !mac.searching }) else { throw fault("应用人物筛选超时") }
    mac.pollProtection()
    guard until({ !mac.checkingProtection && !mac.searching && mac.scanning == nil }),
          mac.peopleFilter?.matches?.total == 1 else { throw fault("无变化的增量核对应保留人物筛选") }
    print("PASS · 无变化时保留人物筛选和查看位置")
    mac.applySearch(PhotoSearch())
    guard until({ !mac.searching }) else { throw fault("清空人物筛选超时") }

    for oldMode in [SharedRatingMode.manual, .off] {
        let folder = directory.appendingPathComponent(oldMode.rawValue)
        let fresh = Browser(try Ratings(folder.appendingPathComponent("ratings.sqlite")))
        fresh.configureMacRatings(oldMode, pairing: device.pairingID)
        fresh.ratingPeer = { device }
        fresh.startLibrary()
        let paused = oldMode == .off
        guard until({ fresh.sharedCheckpoint?.complete == true && !fresh.searching && fresh.current != nil }),
              fresh.sharedRatingMode == (paused ? .off : .automatic),
              fresh.current.map(fresh.db.value) == (paused ? 0 : 5),
              fresh.notice.isEmpty else { throw fault("旧版仅评分配对应自动载入共享清单并保留显式暂停 " + oldMode.title) }
    }
    print("PASS · 旧版仅评分配对自动升为共享图库，保留显式暂停")

    device.revoked = true
    center.post(name: NSWorkspace.didWakeNotification, object: nil)
    guard until({ mac.sharedRatingStatus.contains("撤销") && mac.library.isEmpty && !mac.online }) else {
        throw fault("撤销以后应立即停止共享访问 " + mac.sharedRatingStatus)
    }
    let reopened = Browser(try Ratings(db.url))
    device.operations = []
    reopened.ratingPeer = { device }
    reopened.startLibrary()
    guard until({ reopened.sharedRatingStatus.contains("撤销") }), device.operations.isEmpty,
          reopened.library.isEmpty, !reopened.online, try Data(contentsOf: original) == fileData,
          reopened.db.stars["升级前操作"] == 3 else {
        throw fault("已撤销的设备在重启后不得再次连接或暴露共享清单，保留已有文件和本机记录")
    }
    print("PASS · 撤销后停止共享访问，重启不再重试，保留本机数据")
}

func checkGemmaClear(_ db: Ratings, root: String, local: Shot) throws {
    let index = try SemanticIndex(directory: db.directory)
    let library = try SharedLibrary(db.url)
    guard let before = try library.protection(),
          (try? index.reference(local, access: before.access(local: []))) != nil else {
        throw fault("缺少离线设备的本机结果")
    }
    let device = ResultDevice()
    device.epoch = 2
    device.token = "after-web-gemma-clear"
    device.invalidGemma = [local.frameVersion!:2]
    _ = try library.reconcileProtection(device, root: root)
    guard let current = try library.protection(),
          (try? index.reference(local, access: current.access(local: []))) == nil else {
        throw fault("Web 清理后的本机旧向量不可离线检索或重新上传")
    }
    print("PASS · Web 按画面清理后，先移除离线 Mac 的旧向量")
}

func checkAutomaticFaces(_ directory: URL) throws {
    let settings = LibrarySettings()
    defer { settings.save() }
    var paired = settings
    paired.source = directory.appendingPathComponent("offline").path
    paired.save()
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let device = ResultDevice(), flag = StopFlag()
    let browser = Browser(db)
    browser.root = paired.source
    let picture = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let jpeg = picture.representation(using: .jpeg, properties: [:])!
    let index = try SemanticIndex(directory: directory)
    let access = AnalysisAccess(folders: [])
    func detect(_ label: String, _ axes: [Int]) throws -> Shot {
        let shot = assemble([["local", label + ".jpg"]], root: directory.path)[0]
        try fm.createDirectory(at: dir(shot.folder), withIntermediateDirectories: true)
        try (jpeg + Data(label.utf8)).write(to: file(shot.path(shot.main)))
        let actual = shot.identified(nil)
        try index.analyzeFaces(actual, access: access, detect: { _ in
            axes.map { axis in
                var vector = [Float](repeating: 0, count: 512)
                vector[axis] = 1
                return FaceDetection(box: axis == 1 ? [0.6,0.1,0.8,0.4] : [0.1,0.1,0.3,0.4],
                                     eyes: [], confidence: 0.95, vector: vector)
            }
        }, authorized: { true })
        return actual
    }
    let original = try detect("inherited", [4])
    var blocked = assemble([["ordinary", "inherited.jpg"]], root: directory.path)[0]
    blocked.evidence = original.evidence
    blocked.inheritedAIExclusion = true
    let lifecycle = AnalysisLifecycle(directory: directory)
    try lifecycle.reconcile([original, blocked], access: access)
    guard try index.faceFrame(on: original, access: access) != nil else { throw fault("还有合规副本时不可清除人脸") }
    try lifecycle.reconcile([original], access: AnalysisAccess(folders: [original.folder]))
    guard try SemanticIndex(directory: directory).faceFrame(on: original, access: access) == nil else {
        throw fault("离线的继承排除副本不能保留旧人脸")
    }
    let cached = try detect("known-restriction", [5])
    var unverified = assemble([["ordinary", "known-restriction.jpg"]], root: directory.path)[0]
    unverified.evidence = cached.evidence
    try lifecycle.reconcile([cached, unverified], access: access)
    unverified.inheritedAIExclusion = true
    unverified.evidence = nil
    try lifecycle.reconcile([cached, unverified], access: access)
    try lifecycle.reconcile([cached], access: AnalysisAccess(folders: [cached.folder]))
    guard try SemanticIndex(directory: directory).faceFrame(on: cached, access: access) == nil else {
        throw fault("仅有浏览元数据的继承排除也必须限制已记住的画面")
    }
    let pair = try detect("pair", [0,1]), solo = try detect("private", [2])
    let originals = [pair, solo]
    device.digest = pair.frameVersion!
    let prior = try db.faceReview([pair], access: access)
    let rejected = UUID()
    try db.correctFaces([prior.groups[0].anchor], action: .reject(rejected), access: access)
    let initial = try LocalPeople(library: PeopleLibrary(url: db.url, root: browser.root, checkpoint: nil,
        photos: originals, corrections: .init(), access: access, exclusions: []), flag: flag)
    let page = try initial.list(q: "", offset: 0, limit: 20, version: nil, flag: flag)
    let first = page.rows.first { $0.cover.frame == pair.frameVersion && $0.cover.box.first == 0.1 }!
    _ = try initial.change(.rename(group: first.id, name: "本机甲"), version: page.version, flag: flag)
    let shared = try SharedLibrary(db.url)
    _ = try shared.receive(device, root: browser.root)
    _ = try shared.receive(device, root: browser.root)
    var sent = [String]()
    var returned = [[String:Any]]()
    let groupIDs = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()]
    let ids = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()]
    let frame = try index.faceFrame(on: pair, access: shared.protection()!.access(local: []))!
    var reviewCount = 0
    var name = "甲"
    device.faces = { op, data in
        guard data["token"] as? String == "approved", data["inventory"] as? String == "done",
              op == "faces.apply" || data["profile"] as? String == "face/" + FaceDetection.version else { throw fault("需要先核验授权和清单") }
        if op == "faces.publish" {
            guard let row = data["row"] as? [String:Any], let key = row["frame"] as? String else { throw fault("缺少人脸画面") }
            sent.append(key)
            guard let edits = row["corrections"] as? [[String:Any]], edits.count == 1,
                  let action = edits.first?["action"] as? [String:Any],
                  (action["reject"] as? [String:String])?["_0"] == rejected.uuidString else {
                throw fault("缺少已有的模特否决记录")
            }
            returned = edits
            let records = row["choices"] as? [[String:Any]]
            guard records?.first?["name"] as? String == "本机甲" else { throw fault("缺少本机纠错") }
            return ["state":"ok", "review":0]
        }
        if op == "faces.apply", let change = data["change"] as? [String:Any],
           change["action"] as? String == "rename", change["group"] as? String == groupIDs[0],
           let updated = change["name"] as? String {
            if updated == "新的冲突" {
                reviewCount += 1
                return ["state":"ok", "group":groupIDs[0], "review":true]
            }
            name = updated
            return ["state":"ok", "group":groupIDs[0]]
        }
        guard op == "faces.sync" else { throw fault("人物不可用") }
        let detections = try JSONSerialization.jsonObject(with: JSONEncoder().encode(frame.detections.reversed().map { $0 }))
        let features: [String:Any] = ["digest":frame.visual.digest, "width":16, "height":16, "detections":detections]
        let members: [[String:Any]] = [1,0].map { i in
            ["box":frame.detections[i].box, "corrections":i == 0 ? returned : [], "name":i == 0 ? name : "乙", "group":groupIDs[i], "id":ids[i],
             "cover":true, "managed":true, "aliases":i == 0 ? ["本机甲"] : [], "previousCover":false]
        }
        let rows: [[String:Any]] = [["frame":frame.source, "revision":"1", "faces":features, "members":members, "decisionReview":reviewCount > 0]]
        return ["state":"ok", "version":name, "complete":true, "profile":data["profile"]!, "token":"approved",
                "rows":data["version"] as? String == name ? [] : rows]
    }
    browser.mac.photos = originals
    browser.ratingPeer = { device }
    func wait(line: Int = #line, _ ready: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard ready() else { throw fault("等待人物同步超时") }
    }
    browser.pollPairedLibrary()
    try wait { !browser.checkingProtection && browser.scanning == nil && !browser.searching }
    browser.toggleTasks()
    guard let tasks = browser.workspace?.tool as? TaskWorkspace else { throw fault("任务总览未打开") }
    try wait { tasks.overview.queues[.gemma]?.count == 1 }
    let report = tasks.overview
    guard report.photos == 1, report.queues[.pose]?.count == 1, report.queues[.face]?.count == 1,
          report.queues[.semanticSync]?.count == 1, report.queues[.people]?.count == 1,
          report.queues[.people]?.first?.state == .completed else {
        throw fault("同一张合照独立列出三项分析、语义索引和人脸同步，照片只计一次")
    }
    browser.toggleTasks()
    guard sent == [device.digest] else { throw fault("首次配对只应上传已入库合照和人工记录 " + browser.sharedRatingStatus) }
    browser.mac.photos = originals
    let people = PeopleSession(browser)
    people.start()
    try wait { !people.busy }
    guard people.total == 3, people.groups.map(\.count) == [1,1,1],
          people.groups.first(where: { $0.name == "甲" })?.id == groupIDs[0],
          people.groups.first(where: { $0.name == "乙" })?.id == groupIDs[1] else {
        throw fault("首次同步保留两位同框人物和本机独有人脸 " + people.issue)
    }
    people.query = "本机甲"
    try wait { !people.busy }
    guard people.groups.map(\.id) == [groupIDs[0]] else { throw fault("旧名应能查到原组") }
    print("PASS · 自动配对交换合照，按画面和人脸对应保留别名，不上传仅 Mac 的照片")
    device.disconnected = true
    people.rename(people.groups[0], "离线改名")
    try wait { !people.busy }
    let offline = PeopleSession(browser)
    offline.start()
    try wait { !offline.busy }
    guard offline.groups.contains(where: { $0.name == "离线改名" && $0.id == groupIDs[0] }) else {
        throw fault("离线改名未持久化 " + offline.issue)
    }
    tasks.perform(.pause, queue: .manual)
    tasks.perform(.pause)
    device.disconnected = false
    browser.pollPairedLibrary()
    try wait { !browser.checkingProtection }
    guard name == "甲" else { throw fault("独立暂停人工修改时发送了离线改名") }
    tasks.perform(.resume, queue: .manual)
    try wait { !browser.checkingProtection }
    guard name == "离线改名" else { throw fault("全局暂停时应继续同步人工修改") }
    tasks.perform(.resume)
    try wait { !browser.checkingProtection }
    for _ in 0..<2 {
        browser.pollPairedLibrary()
        try wait { !browser.checkingProtection }
        guard name == "离线改名", sent == [device.digest] else {
            throw fault("重连后应自动提交人工记录，已确认的检测无需再发 " + browser.sharedRatingStatus)
        }
    }
    print("PASS · 离线改名持久保存，重连后自动补传并保留稳定组身份")
    tasks.perform(.pause, queue: .people)
    let conflict = PeopleSession(browser)
    conflict.start()
    try wait { !conflict.busy && !browser.checkingProtection }
    conflict.rename(conflict.groups.first { $0.id == groupIDs[0] }!, "新的冲突")
    try wait { !conflict.busy }
    browser.pollPairedLibrary()
    try wait { !browser.checkingProtection }
    guard reviewCount == 1 else { throw fault("暂停人脸特征时应发送人工操作") }
    let reopened = Browser(try Ratings(db.url))
    reopened.root = paired.source
    reopened.mac.photos = originals
    reopened.ratingPeer = { device }
    reopened.pollPairedLibrary()
    try wait { !reopened.checkingProtection && reopened.scanning == nil }
    reopened.toggleTasks()
    (reopened.workspace!.tool as! TaskWorkspace).perform(.resume, queue: .people)
    try wait { !reopened.checkingProtection && reopened.scanning == nil }
    guard reviewCount == 1, reopened.localTasks().contains(where: {
        $0.queue == .people && $0.state == .review && $0.frame == frame.source
    }) else { throw fault("回执后重启须接受待核对页，不能重复发出或遗漏冲突 · \(reviewCount) · " + reopened.sharedRatingStatus + String(describing: reopened.localTasks().map { $0.detail })) }
    print("PASS · 暂停人脸特征时保留已回执操作，重启并恢复后显示待核对")
}

func checkMissedGemmaDeletion(_ db: Ratings, root: String, target: Shot) throws {
    let device = ResultDevice()
    device.epoch = 3
    device.token = "after-restore"
    device.restored = [SharedRemoval(id: UUID(), location: "manual", frame: target.frameVersion!, action: "restore",
                                     files: ["manual.nef", "manual.jpg"], purgedAt: nil, revision: 17)]
    let library = try SharedLibrary(db.url)
    _ = try library.reconcileProtection(device, root: root)
    let after = try library.protection()!.access(local: [])
    let index = try SemanticIndex(directory: db.directory)
    var restored = target
    restored.sharedRevision = 18
    guard after.allows(restored), (try? index.reference(restored, access: after)) == nil else {
        throw fault("最后副本删除后，重新核验的新副本不可复活旧向量")
    }
    print("PASS · 离线期间最后一份副本删除又恢复，后续同画面副本没有旧向量")
}

func checkOfflineLibrary(_ directory: URL, phase: String) throws {
    var paired = LibrarySettings()
    paired.source = directory.appendingPathComponent("offline").path
    paired.receiveRated = false
    paired.save()
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let client = Browser(db), device = ResultDevice()
    client.configureMacRatings(.automatic, pairing: device.pairingID)
    device.interrupt = phase == "interrupt"
    if device.interrupt { client.folderPath = paired.source + "/album" }
    device.disconnected = !device.interrupt
    let picture = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 96, pixelsHigh: 48, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    device.tile = picture.representation(using: .jpeg, properties: [:])
    device.faces = { _, _ in throw DeviceFailure.connection }
    client.ratingPeer = { device }
    client.startLibrary()
    func until(_ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(5)
        while !condition() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return condition()
    }
    if phase == "cached" {
        guard until({ !client.checkingProtection && !client.searching && client.current != nil }),
              let photo = client.current, db.value(photo) == 5 else { throw fault("离线重开应保留评分") }
        client.pipe.update(client.list, 0, 1, [], false, false)
        guard until({ client.visibleThumbnail(photo)?.size.width == 96 }) else { throw fault("离线单张模式应显示已缓存小图") }
        client.applySearch(PhotoSearch(), semantic: .reference(id: paired.source + "/album/a", frame: device.digest))
        guard until({ !client.searching }), client.resultCounts.coverage == 1,
              client.current?.id == paired.source + "/album/a" else { throw fault("重启后离线语义查询应命中已同步范围") }
        print("PASS · 断网重开后保留评分、语义索引和小图")
        try checkPreviewSpace(client, photo: photo, directory: directory, jpeg: device.tile!)
        return
    }
    guard until({ !client.checkingProtection && !client.searching && client.current != nil }),
          client.indexCoverage == "共享索引 1 / 2（50%）" else {
        throw fault("清单中断后应显示部分范围 " + client.sharedRatingStatus + client.status)
    }
    if device.interrupt { print("PASS · 首次同步中断后保留第一页，退出客户端"); return }
    client.applySearch(PhotoSearch(include: [.text("album")]))
    guard until({ !client.searching }), client.current?.id == paired.source + "/album/a",
          client.resultCounts.offline == 1, client.accessibilityLabel()?.contains("原片暂不可用") == true
    else { throw fault("离线重启应命中 NAS 独有记录并显示缺图 " + (client.accessibilityLabel() ?? "")) }
    print("PASS · 新进程离线启动，可查 NAS 独有照片并提示缺图")
    client.applySearch(PhotoSearch(include: [.text("a.jpg")]))
    guard until({ !client.searching }), let current = client.current else { throw fault("应可按文件名搜索") }
    client.zoom = true
    client.offset = NSPoint(x: 80, y: 60)
    client.stripX = 50
    device.disconnected = false
    client.resumePairedLibrary()
    guard until({ client.sharedCheckpoint?.complete == true && !client.checkingProtection && !client.searching }),
          client.library.count == 2, client.list.count == 1, client.current?.frameVersion == current.frameVersion,
          client.query == "a.jpg", client.zoom, client.offset == NSPoint(x: 80, y: 60), client.stripX == 50
    else { throw fault("重连后清单应续传，按身份去重并保留筛选与缩放位置 " + client.sharedRatingStatus) }
    print("PASS · 重连续传按身份合并，保留筛选、照片、滚动和缩放")
    guard until({ client.sharedRatingStatus.contains("人脸待同步") || device.operations.contains("faces.sync") }) else {
        throw fault("未中断人脸同步 " + client.sharedRatingStatus)
    }
    client.applySearch(PhotoSearch(), semantic: .reference(id: paired.source + "/album/a", frame: device.digest))
    guard until({ !client.searching }), client.resultCounts.coverage == 1,
          client.current?.id == paired.source + "/album/a" else { throw fault("仅人脸服务断开时应能语义检索 " + client.notice) }
    print("PASS · 仅人脸服务中断时，仍可语义检索")
    client.pipe.update(client.list, 0, 1, [0], false, true)
    guard until({ client.current.flatMap(client.visibleThumbnail)?.size.width == 96 }) else {
        throw fault("SMB 离线时通过配对服务同步小图 " + client.sharedRatingStatus)
    }
}

private func checkPreviewSpace(_ client: Browser, photo: Shot, directory: URL, jpeg: Data) throws {
    var settings = LibrarySettings()
    guard settings.previewGB == 20 else { throw fault("默认大预览上限应为 20 GB") }
    client.rate(3)
    let photos = try ["first", "second", "third", "blocked"].map { stem -> Shot in
        let shot = assemble([["", stem + ".jpg"]], root: directory.path)[0]
        try (jpeg + Data(stem.utf8)).write(to: file(shot.path(shot.main)))
        return shot.identified(nil)
    }
    let files = photos.map { Request(shot: $0, quality: .view).cacheURL("v1") }
    func wait(line: Int = #line, _ ready: () -> Bool) throws {
        let end = Date().addingTimeInterval(4)
        while !ready() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard ready() else { throw fault("等待预览操作超时，行 \(line)") }
    }
    func warm(_ shots: [Shot]) throws {
        var finished = false
        client.pipe.warm(shots, StopFlag()) { count, _ in finished = count == shots.count }
        try wait { finished }
    }
    try warm(Array(photos.prefix(2)))
    let size = try Data(contentsOf: files[0]).count
    for (i, url) in files.prefix(2).enumerated() {
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(i + 1))], ofItemAtPath: url.path)
    }
    settings.previewGB = Double(size) * 2.5 / 1_000_000_000
    settings.save()
    client.pipe.update([photos[0]], 0, 1, [], false, false)
    try wait { client.pipe.get(photos[0], .view) != nil }
    try warm([photos[2]])
    try wait { !fm.fileExists(atPath: files[1].path) }
    guard fm.fileExists(atPath: files[0].path), fm.fileExists(atPath: files[2].path) else {
        throw fault("命中过的预览应优先保留")
    }
    settings.minimumFreeGB = 100_000
    settings.save()
    try warm([photos[3]])
    guard files.allSatisfy({ !fm.fileExists(atPath: $0.path) }),
          try Ratings(client.db.url).value(photo) == 3,
          try photos.allSatisfy({ try Data(contentsOf: file($0.path($0.main))).starts(with: jpeg) })
    else { throw fault("空间紧张时只应淘汰大预览，保留原片和待同步评分") }
    let reopened = Pipeline()
    reopened.update([photo], 0, 1, [0], false, true)
    try wait { reopened.thumbnail(photo)?.size.width == 96 }
    print("PASS · 大预览默认 20 GB，调整后按使用顺序淘汰，磁盘紧张时保留小图、评分和原片")
    settings.minimumFreeGB = 20
    settings.save()
    let local = directory.appendingPathComponent("local")
    try fm.createDirectory(at: local, withIntermediateDirectories: true)
    for stem in ["one", "two"] { try jpeg.write(to: local.appendingPathComponent(stem + ".jpg")) }
    client.loadMac(catalog: nil, roots: [local])
    try wait { !client.macLoading && client.mac.photos.count == 2 }
    try wait { client.mac.photos.allSatisfy {
        fm.fileExists(atPath: Request(shot: $0, quality: .tile).cacheURL("v1").path)
    } }
    print("PASS · 配对图库中仅在 Mac 的照片也有离线小图")
}
