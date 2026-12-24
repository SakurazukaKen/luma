import AppKit

// The device boundary uses dispatch_scenario.py's payloads, without a listener,
// paired credential, mounted folder or photo on disk.
final class DispatchDevice: MacRatingDevice {
    let pairingID = "test-owner"
    let serviceID = "test-service"
    let root = "/Volumes/test-originals"
    let large = "semantic/Siglip2-787800c8-sRGB2560-v1"
    let worker = "a0000000-a000-4000-8000-000000000001"
    var online = true, compatible: Bool? = true, pressure = "", extensions = ["jpg"]
    var scenario = "active"
    var firstFormat = "jpg"
    var forceTarget: String?
    var overrideRevision: String?
    var overrideProfile: String?
    var responseState: String?
    var beforeResponse: (() -> Void)?
    var paused = false
    var requests = [(String, [String: Any])]()
    var activity = false
    var queuePage: [String: Any]?

    func call(_ operation: String, _ fields: [String: Any]) throws -> [String: Any] {
        if operation == "jobs.selection" {
            guard !Thread.isMainThread, fields.count == 1, fields["active"] as? Bool == true
            else { throw fault("Selection must not transmit photos, paths or device time") }
            DispatchQueue.main.async { self.activity = true }
            return ["state": "ok", "remaining": 120]
        }
        requests.append((operation, fields))
        switch operation {
        case "folder.ai": return ["state": "ok"]
        case "protection.sync":
            return ["epoch": 9, "token": "approved", "folders": ["private"], "history": [:],
                    "cleared": 0, "deletions": []]
        case "protection.ack": return ["accepted": true]
        case "library.sync":
            let digest = Data(repeating: 7, count: 32).base64EncodedString()
            let group: [String: Any] = ["revision": 42, "location": "album/a",
                "files": [["path": "album/A." + firstFormat, "sha256": digest]]]
            let extra: [String: Any] = ["revision": 73, "location": "album/b",
                "files": [["path": "album/B.jpg", "sha256": Data(repeating: 8, count: 32).base64EncodedString()]]]
            let blocked: [String: Any] = ["revision": 85, "location": "private/c",
                "files": [["path": "private/C.jpg", "sha256": digest]]]
            return ["online": true, "reset": true, "count": 3, "groups": [group, extra, blocked], "invalidate": [],
                    "complete": true, "cursor": "catalog", "excluded": [], "aiExcluded": ["private"]]
        case "jobs.control":
            if fields["node"] != nil {
                guard fields["policy"] as? String == "9", fields.count == 4,
                      fields["node"] as? String == worker else { throw fault("错误的节点控制范围") }
                return ["state": "ok", "changed": 1]
            }
            guard fields["policy"] as? String == "9", fields["action"] as? String == "retry",
                  fields["queue"] as? String == "face",
                  fields["frames"] as? [String] == [Data(repeating: 7, count: 32).base64EncodedString()],
                  fields.count == 4 else { throw fault("错误的单项重试范围") }
            return ["state": "ok", "changed": 1]
        case "jobs.overview":
            if let queuePage { return queuePage }
            let photo = Data(repeating: 7, count: 32).base64EncodedString()
            let node: [String: Any] = ["id": worker, "name": "Studio", "models": ["gemma"],
                "online": true, "seen": 1777000100, "pressures": [], "paused": false, "recent": 6, "seconds": 2.5]
            return ["state": "ok", "policy": "9", "selectionWait": 0,
                    "routing": ["modules": ["gemma", "pose", "face"], "preferred": [:], "nodes": [node]], "tasks": [
                ["queue": "pose", "frame": photo, "state": "completed"],
                ["queue": "face", "frame": photo, "state": "failed", "reason": "decode"],
                ["queue": "gemma", "frame": photo, "state": "active", "device": worker, "node": "Studio"]
            ]]
        case "jobs.status", "jobs.enqueue":
            beforeResponse?()
            if let responseState { return ["state": responseState] }
            let profile = ["face": "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2",
                           "pose": "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4",
                           "gemma": "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"][fields["module"] as? String ?? ""] ?? large
            let node: [String: Any] = ["id": forceTarget ?? worker, "name": "Studio", "backend": "mac", "extensions": extensions,
                "online": online, "compatible": compatible as Any? ?? NSNull(), "pressure": pressure, "active": 1, "assigned": 0]
            let ids = fields["revisions"] as? [String] ?? []
            let tasks: [[String: Any]] = ids.map { revision in
                let state = operation == "jobs.enqueue" ? "waiting" : scenario
                let actual: Any = ["completed", "active"].contains(state) ? worker as Any : NSNull()
                return ["revision": overrideRevision ?? revision, "target": fields["target"] ?? NSNull(), "device": actual,
                        "state": state, "transferred": state == "active" ? 128 : 0, "inputBytes": state == "active" ? 512 : 0]
            }
            return ["state": "ok", "profile": profile, "dispatchProfile": overrideProfile ?? profile, "policy": "9",
                    "schedule": ["paused": paused, "reason": paused ? "manual" as Any : NSNull()], "dispatchNodes": [node], "tasks": tasks]
        default: throw fault("Unexpected operation " + operation)
        }
    }
}

func checkDispatch(_ directory: URL) throws {
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let device = DispatchDevice()
    let library = try SharedLibrary(db.url)
    let state = try library.receive(device, root: device.root)
    let shot = try library.snapshot(root: device.root)!.photos[0]
    let request = try NASDispatch(library: library, root: device.root, cursor: state.cursor,
                                  photos: [shot], module: .gemma, exclusions: [], corrections: .init())
    let review = try request.status(on: device)
    guard let (op, fields) = device.requests.last, op == "jobs.status",
          Set(fields.keys) == ["module", "token", "inventory", "revisions"],
          fields["module"] as? String == "gemma", fields["revisions"] as? [String] == ["42"],
          fields["inventory"] as? String == "catalog", fields["token"] as? String == "approved",
          review.tasks.first?.state == .active, review.tasks.first?.device == device.worker,
          review.tasks.first?.transferred == 128, review.nodes.first?.name == "Studio"
    else { throw fault("Status must bind only the selected approved revision to its actual worker") }
    guard review.progress(for: review.tasks[0]).contains("Studio"),
          review.progress(for: review.tasks[0]).contains("25%") else { throw fault("Show actual transfer progress") }
    print("PASS · selected shared revision, credential-bound status and worker progress")

    device.scenario = "missing"
    for (module, profile, target) in [(NASDispatch.Module.gemma, "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1", nil),
                                      (.gemma, "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1", device.worker),
                                      (.face, "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2", device.worker),
                                      (.pose, "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4", device.worker)] {
        let order = try NASDispatch(library: library, root: device.root, cursor: state.cursor,
                                    photos: [shot], module: module, exclusions: [], corrections: .init())
        let result = try order.enqueue(on: device, reviewed: order.status(on: device), target: target)
        guard let (op, fields) = device.requests.last, op == "jobs.enqueue",
              Set(fields.keys) == ["module", "token", "inventory", "revisions", "target", "profile", "policy"],
              fields["profile"] as? String == profile, fields["policy"] as? String == "9",
              fields["module"] as? String == module.rawValue, fields["revisions"] as? [String] == ["42"],
              target == nil ? fields["target"] is NSNull : fields["target"] as? String == target,
              result.tasks.first?.state == .waiting, result.tasks.first?.target == target else { throw fault("Unexpected dispatch payload") }
    }
    print("PASS · auto and specific targets, exact Gemma, face and SAM v4 profiles")

    func rejectTarget(_ id: String) throws {
        let latest = try request.status(on: device)
        guard (try? request.enqueue(on: device, reviewed: latest, target: id)) == nil,
              device.requests.last?.0 == "jobs.status" else { throw fault("Assigned to unavailable worker") }
    }
    try rejectTarget("a0000000-a000-4000-8000-000000000002")
    device.online = false
    try rejectTarget(device.worker)
    device.online = true
    device.compatible = nil
    try rejectTarget(device.worker)
    device.compatible = true
    for cause in ["battery", "editing", "manual", "game", "unavailable"] {
        device.pressure = cause
        try rejectTarget(device.worker)
    }
    device.pressure = ""
    device.extensions = ["png"]
    try rejectTarget(device.worker)
    device.extensions = ["jpg"]
    print("PASS · inactive, foreign, incompatible or paused choices never silently fall back to automatic")

    func make(_ picks: [Shot], excluding: Set<String> = [], cursor: String = "catalog") throws -> NASDispatch {
        try NASDispatch(library: library, root: device.root, cursor: cursor, photos: picks, module: .pose,
                        exclusions: excluding, corrections: .init())
    }
    var stale = shot
    stale.sharedRevision = 43
    var swapped = shot
    swapped.evidence = nil
    let before = device.requests.count
    guard (try? make([])) == nil, (try? make([shot, shot])) == nil,
          (try? make(Array(repeating: shot, count: 101))) == nil,
          (try? make([shot, stale])) == nil, (try? make([swapped])) == nil,
          (try? make([shot], excluding: [device.root + "/album"])) == nil,
          (try? make([shot], cursor: "old")) == nil,
          (try? make([shot]).enqueue(on: device, reviewed: review, target: nil)) == nil,
          device.requests.count == before else { throw fault("Selection is not current and bounded") }
    print("PASS · reject empty, repeated, oversized, changed, locally excluded or unreviewed selections")
    device.forceTarget = "malformed"
    guard (try? request.status(on: device)) == nil else { throw fault("Unexpected worker id") }
    device.forceTarget = nil
    device.overrideRevision = "43"
    guard (try? request.status(on: device)) == nil else { throw fault("Unexpected NAS revision") }
    device.overrideRevision = nil
    device.overrideProfile = "pose/Vision-body1-sRGB2560-v1"
    guard (try? make([shot]).status(on: device)) == nil else { throw fault("SAM must never downgrade") }
    device.overrideProfile = "face/YuNet-2023mar-SFace-2021dec-sRGB2560-960-v1"
    let faces = try NASDispatch(library: library, root: device.root, cursor: state.cursor,
                                photos: [shot], module: .face, exclusions: [], corrections: .init())
    guard (try? faces.status(on: device)) == nil else { throw fault("Face recognition must never downgrade") }
    device.overrideProfile = nil
    for rejection in ["changed", "inventory", "stale", "offline", "unavailable", "unsupported", "disabled"] {
        device.responseState = rejection
        guard (try? request.status(on: device)) == nil else { throw fault("Rejected scope remained visible") }
    }
    print("PASS · stale or revoked NAS replies, malformed worker ids and profile downgrade rejected")
}

func waitUntil(_ condition: () -> Bool) throws {
    let expiry = Date().addingTimeInterval(5)
    while !condition() && Date() < expiry { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard condition() else { throw fault("Dispatch inspector did not settle") }
}

func checkManualTIFF(_ directory: URL) throws {
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let device = DispatchDevice()
    device.firstFormat = "tiff"
    device.scenario = "missing"
    let library = try SharedLibrary(db.url)
    let state = try library.receive(device, root: device.root)
    let shot = try library.snapshot(root: device.root)!.photos[0]
    for module in NASDispatch.Module.allCases {
        let order = try NASDispatch(library: library, root: device.root, cursor: state.cursor,
                                    photos: [shot], module: module, exclusions: [], corrections: .init())
        for extensions in [[], ["jpg"], ["tif"]] {
            device.extensions = extensions
            let report = try order.status(on: device)
            guard (try? order.enqueue(on: device, reviewed: report, target: nil)) == nil,
                  (try? order.enqueue(on: device, reviewed: report, target: device.worker)) == nil,
                  device.requests.last?.0 == "jobs.status" else { throw fault("TIFF must be explicitly advertised") }
        }
        device.extensions = ["jpg", "tif", "tiff"]
        let report = try order.status(on: device)
        let result = try order.enqueue(on: device, reviewed: report, target: device.worker)
        guard result.tasks.first?.target == device.worker else { throw fault("TIFF-capable worker was ignored") }
    }
    print("PASS · explicit TIFF capability required for SAM, Gemma and face")
}

func checkDefaultQueue(_ directory: URL) throws {
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let browser = Browser(db)
    let owner = QueueOwner()
    browser.root = ""
    browser.list = []
    browser.toggleTasks()
    browser.showNASDispatch(paired: { owner })
    guard let panel = browser.dispatchSession else { throw fault("Expected queue without a mounted NAS") }
    panel.setVisible(true)
    try waitUntil { !panel.rated.busy }
    guard !panel.manual, panel.rated.report?.rated == 7, panel.report == nil,
          panel.options.isEmpty, !panel.catalogReady, browser.sharedSync == nil else {
        throw fault("The default tab must show the owner's NAS queue without inspecting local selections")
    }
    guard let progress = panel.rated.report?.modules.first, let assigned = progress.workers.first(where: { $0.active > 0 }),
          let busy = progress.workers.first(where: { $0.pressure == "editing" }),
          progress.name(of: assigned) != progress.name(of: busy),
          assigned.status(paused: true).contains("处理中"), busy.status(paused: false).contains("选片"),
          !busy.status(paused: true).contains("处理中") else {
        throw fault("Paired names, active leases and busy participants must be distinct")
    }
    browser.grid.toggle()
    browser.sharedSync = StopFlag()
    panel.update()
    guard panel.rated.report?.rated == 7, !panel.busy, !panel.rated.busy else {
        throw fault("Browsing and syncing must not invalidate queue controls")
    }
    browser.sharedSync = nil
    NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: nil)
    guard panel.rated.report == nil, !panel.rated.busy else { throw fault("Inactive app kept its previous controls") }
    panel.setVisible(true)
    try waitUntil { !panel.rated.busy }
    panel.showManual(true)
    guard panel.rated.report == nil, panel.manual, !panel.canEnqueue else { throw fault("Inactive tab kept its controls") }
    panel.showManual(false)
    try waitUntil { !panel.rated.busy }
    browser.toggleTasks()
    guard panel.rated.report == nil, browser.dispatchSession == nil else { throw fault("Queue stayed active after closing") }
    print("PASS · empty local library and no NAS catalog still open owner progress first; exit stops both tabs")
    browser.toggleTasks()
    browser.showNASDispatch(paired: { owner })
    guard let reopened = browser.dispatchSession else { throw fault("Cannot reopen queue") }
    reopened.setVisible(true)
    try waitUntil { !reopened.rated.busy }
    browser.singlePhoto = true
    browser.grid = false
    guard browser.dispatchSession == nil, reopened.rated.report == nil else {
        throw fault("Switching to offline single-file browsing kept the NAS session alive")
    }
    print("PASS · opening a standalone photo closes an existing NAS queue")
}

func checkInspector(_ directory: URL) throws {
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let browser = Browser(db)
    let device = DispatchDevice()
    browser.root = device.root
    browser.list = assemble([["album", "A.jpg"]], root: device.root)
    browser.inspectorMode = .tasks
    let panel = NASDispatchSession(browser, paired: {
        guard !Thread.isMainThread else { throw fault("Pairing must run in the background") }
        return device
    })
    panel.showManual(true)
    panel.setVisible(true)
    try waitUntil { !panel.busy }
    guard device.requests.isEmpty, panel.report == nil else { throw fault("No automatic enrollment") }
    panel.syncInventory()
    try waitUntil { !panel.busy && !panel.options.isEmpty }
    guard device.requests.map(\.0) == ["protection.sync", "protection.ack", "library.sync"],
          browser.sharedCheckpoint == nil, browser.sharedSync == nil, browser.current?.sharedRevision == nil,
          try SharedLibrary(db.url).checkpoint() == nil, panel.report == nil, panel.checked.isEmpty,
          panel.options.first?.sharedRevision == 42 else { throw fault("AI-only inventory changed browsing or silently selected a name") }
    panel.toggle(panel.options[0])
    try waitUntil { !panel.busy && panel.report != nil }
    guard panel.checked.count == 1, panel.report?.tasks.first?.device == device.worker,
          device.requests.last?.0 == "jobs.status" else { throw fault("No report for explicitly checked NAS copy") }
    panel.stop()
    print("PASS · AI-only index in task sidebar, no photo inspection, shared browsing, upload or automatic assignment")
}

func checkBrowsing(_ directory: URL) throws {
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let browser = Browser(db)
    let device = DispatchDevice()
    browser.root = device.root
    browser.ratingPeer = { device }
    let library = try SharedLibrary(db.url)
    browser.sharedCheckpoint = try library.receive(device, root: browser.root)
    browser.library = try library.snapshot(root: browser.root)!.photos
    try db.index(browser.library, receipts: [:])
    browser.recount()
    browser.rebuild()
    let position = browser.current?.id
    browser.filter = .three
    browser.gridY = 37
    browser.stripX = 19
    let shortcut = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: 0, context: nil, characters: "t", charactersIgnoringModifiers: "t", isARepeat: false, keyCode: 17)!
    guard browser.performKeyEquivalent(with: shortcut), browser.workspace?.title == "后台任务",
          browser.inspectorMode != .tasks else { throw fault("⌘T 未打开独立任务页") }
    guard let page = browser.workspace?.tool as? TaskWorkspace else { throw fault("找不到任务总览") }
    try waitUntil { page.overview.tasks.count == 3 }
    let summary = page.overview
    for overview in [TaskOverview([]), summary] {
        guard TaskCategory.allCases.flatMap({ overview.cards(in: $0, issuesOnly: false) }) == TaskQueue.allCases
        else { throw fault("总览须常驻所有队列并保留分类顺序") }
    }
    guard summary.cards(in: .analysis, issuesOnly: true) == [.face] else { throw fault("待处理仍须独立筛选") }
    guard summary.photos == 1, summary.running == 1, summary.issues == 1, summary.completed == 1,
          summary.queues[.gemma]?.count == 1, summary.queues[.face]?.count == 1,
          summary.queues[.pose]?.count == 1, summary.queues[.semanticSync] == nil,
          summary.queues[.cluster] == nil else { throw fault("总览应按身份去重，模块工作和失败独立统计") }
    page.showNodes()
    guard page.showingNodes, let node = page.shared?.routing?.nodes.first, node.id == device.worker,
          node.online, node.recent == 6, node.seconds == 2.5, node.models == [.gemma],
          page.current(on: node).first?.frame == summary.queues[.gemma]?.first?.frame else {
        throw fault("计算节点未展示对应照片、近期速度与可用模型")
    }
    page.prefer(node.id, for: .gemma)
    try waitUntil { !page.sending }
    page.setPaused(true, node: node)
    try waitUntil { !page.sending }
    let sent = device.requests.filter { $0.0 == "jobs.control" }.map { $0.1 }
    guard sent.compactMap({ $0["queue"] as? String }) == ["gemma", "node"],
          sent.compactMap({ $0["action"] as? String }) == ["prefer", "pause"],
          sent.allSatisfy({ $0["node"] as? String == device.worker }) else {
        throw fault("未单独设置优先节点和暂停该节点")
    }
    page.showOverview()
    guard !page.showingNodes else { throw fault("未返回总览") }
    page.showPhotos(.gemma)
    guard let matrix = page.matrix, matrix.focus == .gemma, matrix.rows.count == 1,
          let row = matrix.rows.first, row.items[.pose]?.first?.state == .completed,
          row.items[.gemma]?.first?.node == "Studio", let face = row.items[.face]?.first else {
        throw fault("从 Gemma 卡片进入照片明细时应高亮该列、保留同一组白模和人脸状态")
    }
    page.inspect(face)
    guard matrix.columns == [.gemma] + TaskQueue.allCases.filter({ $0 != .gemma }) else {
        throw fault("明细列不应随队列忙闲增减")
    }
    page.previewPhoto = row.photo
    let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: 0, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
        isARepeat: false, keyCode: 53)!
    guard page.previewPhoto != nil, page.handle(escape), page.previewPhoto == nil,
          page.matrix?.focus == .gemma, page.inspected?.id == face.id else {
        throw fault("退出预览应保留原明细、聚焦列和展开项")
    }
    print("PASS · 空闲队列常驻、聚焦列固定，关闭照片预览返回原行")
    guard page.inspected?.state == .failed, page.inspected?.detail == "无法解码原片" else {
        throw fault("展开人脸检测应出现该项失败原因")
    }
    let other = Data(repeating: 8, count: 32).base64EncodedString()
    let frame = face.frame!
    device.queuePage = ["state": "ok", "policy": "9", "selectionWait": 89, "tasks": [
        ["queue": "gemma", "frame": frame, "state": "selection"],
        ["queue": "face", "frame": frame, "state": "node"],
        ["queue": "pose", "frame": other, "state": "held", "reason": "manual"]
    ]]
    page.perform(.retry, queue: .face, item: face)
    try waitUntil { page.inspected?.state == .node }
    guard device.requests.contains(where: { $0.0 == "jobs.control" && $0.1["action"] as? String == "retry" }) else { throw fault("单项重试未发送") }
    guard page.matrix?.rows.count == 1, let gemma = page.matrix?.rows.first?.items[.gemma]?.first,
          let until = gemma.selectionUntil, (85...90).contains(until.timeIntervalSinceNow) else {
        throw fault("刷新应保留已展开照片、过滤其他照片并更新选片倒计时")
    }
    page.inspect(gemma)
    device.queuePage = ["state": "ok", "policy": "9", "selectionWait": 0, "tasks": [
        ["queue": "gemma", "frame": frame, "state": "active", "node": "Studio", "transferred": 10, "inputBytes": 40],
        ["queue": "pose", "frame": other, "state": "held", "reason": "manual"]
    ]]
    page.refresh()
    try waitUntil { page.inspected?.state == .active }
    guard page.inspected?.detail == "读取 25%", page.inspected?.selectionUntil == nil else {
        throw fault("自动领取后进度应替换选片倒计时")
    }
    page.showPhotos()
    guard page.matrix?.focus == nil, page.matrix?.rows.count == 2, page.inspected == nil else {
        throw fault("全部照片不应继续聚焦某列")
    }
    let pending = Data(repeating: 9, count: 32).base64EncodedString()
    device.queuePage = ["state": "ok", "policy": "9", "selectionWait": 60, "tasks":
        ["pose", "gemma", "face"].map { ["queue": $0, "frame": pending, "state": "original"] }]
    page.refresh()
    try waitUntil { page.matrix?.rows.first?.photo == pending }
    guard let row = page.matrix?.rows.first, let task = row.items[.face]?.first,
          row.items[.upload]?.count == 1, page.prerequisite(task)?.state == .waiting,
          !page.canRunEarly(task) else { throw fault("其他 Mac 的未入库照片应显示同一个同步依赖，不得借用当前照片提前执行") }
    page.showOverview()
    guard page.matrix == nil else { throw fault("未返回总览") }
    print("PASS · 卡片聚焦与全部照片，展开同组任务的失败原因和实际节点")
    browser.toggleTasks()
    guard browser.workspace == nil, browser.current?.id == position, browser.filter == .three,
          browser.gridY == 37, browser.stripX == 19 else { throw fault("返回选片改变了筛选或位置") }
    browser.filter = .all
    browser.select(0, reset: true)
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    guard !device.activity else { throw fault("Background selection or tasks delayed analysis") }
    func observe(_ gesture: () -> Void, line: Int = #line) throws {
        device.activity = false
        gesture()
        do { try waitUntil { device.activity } }
        catch { throw fault("Missing paired activity at line \(line)") }
    }
    try observe { browser.select(1) }
    try observe { browser.toggleZoom() }
    try observe { browser.rate(4) }
    try observe { browser.rate(0) }
    try observe { browser.undo() }
    try observe { browser.applySearch(PhotoSearch()) }
    print("PASS · paired browser navigation, zoom, edits, undo and submitted search refresh selection")
}

func checkSingle(_ directory: URL) throws {
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let browser = Browser(db)
    let device = DispatchDevice()
    device.scenario = "missing"
    browser.root = device.root
    let library = try SharedLibrary(db.url)
    browser.sharedCheckpoint = try library.receive(device, root: browser.root)
    browser.list = try library.snapshot(root: browser.root)!.photos
    browser.inspectorMode = .tasks
    let panel = NASDispatchSession(browser, paired: { device })
    panel.showManual(true)
    panel.setVisible(true)
    try waitUntil { !panel.busy }
    guard panel.canEnqueue, panel.target == nil, panel.report?.tasks.first?.state == .missing else {
        throw fault("Current shared photo must support automatic dispatch")
    }
    panel.choose(.pose)
    try waitUntil { !panel.busy }
    panel.assign(device.worker)
    panel.enqueue()
    try waitUntil { !panel.busy }
    guard panel.report?.tasks.first?.target == device.worker, panel.report?.tasks.first?.state == .waiting,
          device.requests.last?.1["module"] as? String == "pose" else { throw fault("Missing SAM assignment") }
    guard let report = panel.report, report.progress(for: report.tasks[0]).contains("等待"),
          report.progress(for: report.tasks[0]).contains("Studio") else { throw fault("Missing queue target") }
    device.scenario = "completed"
    try waitUntil { panel.report?.tasks.first?.state == .completed }
    guard !panel.canEnqueue, panel.report?.tasks.first?.device == device.worker else { throw fault("Expected automatic completion update") }
    let previous = browser.current!
    device.scenario = "missing"
    panel.choose(.face)
    try waitUntil { !panel.busy }
    panel.assign(device.worker)
    panel.enqueue()
    try waitUntil { !panel.busy }
    guard panel.report?.tasks.first?.target == device.worker,
          device.requests.last?.0 == "jobs.enqueue",
          device.requests.last?.1["module"] as? String == "face" else {
        throw fault("One manual action should enqueue face detection for the chosen worker")
    }
    print("PASS · explicit manual face assignment uses the reviewed worker without a second prompt")
    let writes = device.requests.filter { $0.0 == "jobs.enqueue" }.count
    browser.list = []
    panel.enqueue()
    try waitUntil { !panel.busy }
    guard panel.report == nil, device.requests.filter({ $0.0 == "jobs.enqueue" }).count == writes else {
        throw fault("An old button submitted work after a selection change")
    }
    browser.list = [previous]
    let gate = DispatchSemaphore(value: 0)
    device.beforeResponse = {
        DispatchQueue.main.async {
            browser.localAIExcluded = [device.root]
            panel.update()
            gate.signal()
        }
        _ = gate.wait(timeout: .now() + 2)
    }
    panel.refresh()
    try waitUntil { !panel.busy && browser.localAIExcluded == [device.root] }
    device.beforeResponse = nil
    guard panel.report == nil, panel.options.isEmpty, !panel.canEnqueue else {
        throw fault("Late reply restored excluded work")
    }
    panel.stop()
    guard panel.report == nil, panel.checked.isEmpty else { throw fault("Stale inspector") }
    print("PASS · current single photo, choose SAM worker, auto-refresh completion and release on exit")
}

func checkPanel(_ directory: URL) throws {
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let browser = Browser(db)
    let device = DispatchDevice()
    browser.inspectorMode = nil
    browser.root = device.root
    let library = try SharedLibrary(db.url)
    browser.sharedCheckpoint = try library.receive(device, root: browser.root)
    browser.list = try library.snapshot(root: browser.root)!.photos
    browser.toggleTasks()
    browser.singlePhoto = true
    browser.showNASDispatch(paired: { device })
    guard browser.dispatchSession == nil else { throw fault("Offline single-file mode must stay local") }
    browser.singlePhoto = false
    browser.grid = true
    browser.showNASDispatch(paired: { device })
    guard let panel = browser.dispatchSession, browser.workspace?.title == "后台任务",
          browser.inspectorMode == nil
    else { throw fault("Expected integrated dispatch in background tasks") }
    panel.showManual(true)
    panel.setVisible(true)
    browser.setFrameSize(.init(width: 1050, height: 680))
    browser.layoutSubtreeIfNeeded()
    try waitUntil { !panel.busy }
    guard browser.workspace?.content.frame == browser.workspaceFrame,
          panel.report == nil, panel.checked.isEmpty, panel.options.count == 2 else {
        throw fault("Grid view must not auto-select a photo")
    }
    device.scenario = "missing"
    let options = panel.options
    panel.toggle(options[1])
    panel.toggle(options[0])
    try waitUntil { !panel.busy }
    guard panel.report?.tasks.map(\.revision) == ["73", "42"] else {
        throw fault("Grid must include both checked photos in review order and withhold the excluded copy")
    }
    panel.enqueue()
    try waitUntil { !panel.busy }
    guard let (op, fields) = device.requests.last, op == "jobs.enqueue",
          fields["target"] is NSNull, fields["revisions"] as? [String] == ["73", "42"] else {
        throw fault("Expected an explicit two-photo automatic assignment")
    }
    browser.toggleTasks()
    guard browser.workspace == nil, browser.dispatchSession == nil,
          panel.report == nil, browser.inspectorMode == nil else { throw fault("Closing tasks left a hidden session") }
    print("PASS · full task page, explicit grid selection, preserved single-file mode and return path")
}

do {
    try checkBrowsing(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkRated()
    try checkDefaultQueue(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkPanel(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkSingle(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkInspector(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkManualTIFF(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkDispatch(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkFolderAI(fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    try checkLocalFolderAnalysis()
} catch { print(error.localizedDescription); exit(1) }
