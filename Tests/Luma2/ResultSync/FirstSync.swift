import Foundation

// Device protocol fixture, with the same pagination as protection.sync and library.sync.
private final class ResultDevice: LibraryDevice {
    let serviceID = "test-pair"
    var operations = [String]()
    var backgroundOnly = false
    var includePending = false
    var resetCursor = false
    var token = "approved"
    var epoch = 1, cleared = 0
    var cursor = "done"
    var publish: SharedResults.Call?
    let digest = Data(repeating: 7, count: 32).base64EncodedString()

    func call(_ operation: String, _ input: [String: Any]) throws -> [String: Any] {
        if backgroundOnly && Thread.isMainThread { throw fault("同步请求不能阻塞主线程") }
        operations.append(operation)
        if let publish, ["semantic.sync", "semantic.publish", "surface.publish"].contains(operation) {
            return try publish(operation, input)
        }
        switch operation {
        case "protection.sync":
            guard Set(input.keys).isSubset(of: ["token", "epoch", "initialSync", "after"]) else {
                throw fault("仅同步 AI 时不上传本机回收记录")
            }
            return ["epoch": epoch, "token": token, "folders": ["private"], "history": [:],
                    "cleared": cleared, "deletions": []]
        case "protection.ack":
            guard input["token"] as? String == token, input["epoch"] as? Int == epoch,
                  input.count == 2 else { throw fault("只能确认当前授权") }
            return ["accepted": true]
        case "library.sync":
            guard input["policy"] as? Int == epoch, Set(input.keys).isSubset(of: ["policy", "cursor"]) else {
                throw fault("不能上报 Mac 信息")
            }
            let first = input["cursor"] == nil || resetCursor
            resetCursor = false
            let album = first ? "album" : "private"
            let group: [String: Any] = ["revision": first ? 1 : 2, "location": album + "/a",
                "files": [["path": album + "/a.jpg", "sha256": digest]]]
            var groups = [group]
            if includePending && !first {
                groups.append(["revision": 3, "location": "pending/a",
                               "files": [["path": "pending/a.jpg", "sha256": digest]]])
            }
            return ["online": true, "reset": first, "count": includePending ? 3 : 2, "groups": groups, "invalidate": [],
                    "complete": !first, "cursor": first ? "next" : cursor, "excluded": [], "aiExcluded": []]
        case "protection.check":
            guard input["token"] as? String == token, input["capabilities"] as? Bool == true,
                  input.count == 2 else { throw fault("未核对同步授权") }
            return ["current": true, "gemmaPublish": 1, "surfacePublish": 1,
                    "gemmaApproved": true, "surfaceApproved": true]
        case "semantic.sync":
            guard input["token"] as? String == token, input["inventory"] as? String == "done",
                  let profile = input["profile"] as? String, profile == SemanticProfile.gemma560.remoteID,
                  input.count == 3 else { throw fault("只能请求所选 Gemma 向量") }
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
