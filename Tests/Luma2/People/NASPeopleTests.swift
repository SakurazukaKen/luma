#if LUMA2
import AppKit
import Combine
import SwiftUI
import CryptoKit

// The paired device boundary mirrors face_groups.py. Use a real isolated
// shared index and synthetic digests, without any pairing or mounted volume.
private final class PeopleDevice: MacRatingDevice {
    let pairingID = "fixture"
    typealias JSON = [String: Any]
    let serviceID = "people-test"
    let root = "/Volumes/people-fixture"
    let first = "10000000-0000-4000-8000-000000000001"
    let second = "10000000-0000-4000-8000-000000000002"
    var copyFrame: String?
    var inventory = "snapshot"
    var peopleVersion: String?
    var onInventory: (() -> Void)?
    var queries = [JSON]()
    var operations = [String]()
    var response: (JSON) throws -> JSON = { _ in throw fault("意外的人物请求") }

    func frame(_ index: Int) -> String {
        if index == 1, let copyFrame { return copyFrame }
        return Data(repeating: UInt8(index), count: 32).base64EncodedString()
    }

    func member(_ index: Int) -> JSON {
        ["id": String(format: "20000000-0000-4000-8000-%012d", index),
         "revision": String(index), "box": [0.2, 0.1, 0.4, 0.6], "frame": frame(index)]
    }

    func group(_ index: Int) -> JSON {
        ["id": index == 1 ? first : second, "name": index == 1 ? "同场" : "", "count": 1, "cover": member(index)]
    }

    func directoryGroups() -> [JSON] {
        (1...49).map { index in
            var row = group(index)
            row["id"] = String(format: "10000000-0000-4000-8000-%012d", index)
            row["name"] = "同场 \(index)"
            return row
        }
    }

    func browser(_ library: PeopleLibrary, state: LibraryCheckpoint, local: [Shot] = []) throws -> (Browser, NSWindow) {
        let view = Browser(try Ratings(library.url))
        view.root = state.root
        view.ratingPeer = { self }
        view.unified = true
        view.firstOpen = false
        view.mac.photos = local
        view.showSharedInventory(state, photos: library.photos, groups: Dictionary(grouping: library.photos, by: \.date))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        return (view, window)
    }

    func call(_ operation: String, _ fields: JSON) throws -> JSON {
        if operation == "jobs.selection" { return ["accepted": true] }
        operations.append(operation)
        switch operation {
        case "protection.check":
            if let prior = fields["checkInventory"] as? String {
                var result: JSON = ["current": fields["token"] as? String == "policy", "inventoryCurrent": prior == inventory]
                if prior == inventory, fields["checkPeople"] as? Bool == true { result["peopleVersion"] = peopleVersion }
                return result
            }
            if fields["early"] as? Bool == true { return ["current":true, "early":[]] }
            return ["current":true, "faceExchange":1]
        case "protection.sync":
            return ["epoch": 2, "token": "policy", "folders": ["excluded"], "history": [:], "cleared": 0, "deletions": []]
        case "protection.ack": return ["accepted": true]
        case "library.sync":
            onInventory?()
            let groups: [JSON] = (1...81).map { i in
                ["revision": i, "location": "album/\(i)", "files": [["path": "album/\(i).jpg", "sha256": frame(i)]]]
            }
            return ["online": true, "reset": true, "count": groups.count, "groups": groups, "invalidate": [],
                    "complete": true, "cursor": inventory, "excluded": [], "aiExcluded": ["excluded"]]
        case "faces.groups", "faces.sync", "faces.apply":
            guard fields["token"] as? String == "policy", fields["inventory"] as? String == inventory
            else { throw fault("缺少 NAS 当前授权和清单") }
            queries.append(fields)
            return try response(fields)
        default: throw fault("不应请求其它 NAS 数据")
        }
    }
}

func runNASPeopleTests() throws {
    guard let media = ProcessInfo.processInfo.environment["LUMA_PEOPLE_MEDIA"] else { throw fault("缺少隔离临时目录") }
    let folder = dir(media).appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let url = folder.appendingPathComponent("ratings.sqlite")
    _ = try Ratings(url)
    let device = PeopleDevice(), flag = StopFlag()
    func copy(_ name: String) throws -> Shot {
        let directory = folder.appendingPathComponent(name)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent("a.jpg")
        try Data("synthetic".utf8).write(to: file)
        var shot = assemble([[name, "a.jpg"]], root: folder.path)[0]
        shot.evidence = try PhotoEvidence.read(file, cached: nil)
        return shot
    }
    let local = try copy("local")
    device.copyFrame = local.frameVersion
    let shared = try SharedLibrary(url)
    let state = try shared.receive(device, root: device.root, firstRatingMode: .off)
    let remote = try shared.snapshot(root: device.root)!.photos
    let access = try shared.protection()!.access(local: [])
    let input = PeopleLibrary(url: url, root: device.root, checkpoint: state, photos: [remote[0]],
                              corrections: .init(), access: access, exclusions: [])
    let nas = try NASPeople(library: input, device: device, flag: flag)
    device.response = { [unowned device] fields in
        guard Set(fields.keys) == ["action", "token", "inventory", "q", "limit", "offset"],
              fields["action"] as? String == "list", fields["q"] as? String == "同场",
              fields["offset"] as? Int == 0, fields["limit"] as? Int == 1
        else { throw fault("列表参数错误") }
        return ["state": "ok", "version": "v1", "total": 1, "groups": [device.group(1)]]
    }
    let page = try nas.list(q: "同场", offset: 0, limit: 1, version: nil, flag: flag)
    guard page.version == "v1", page.total == 1, let group = page.rows.first,
          group.name == "同场", group.id == device.first, group.count == 1,
          group.cover.box == [0.2, 0.1, 0.4, 0.6], group.cover.frame == device.frame(1),
          group.cover.shot?.cacheID == remote[0].cacheID, nas.previewAccess.token == "policy",
          device.operations == ["protection.sync", "protection.ack", "library.sync", "faces.groups"]
    else { throw fault("共享清单应直接绑定已核验封面") }
    print("PASS · NAS 人物列表绑定现有授权和已核验封面")

    let standalone = PeopleLibrary(url: url, root: device.root, checkpoint: nil, photos: [],
                                   corrections: .init(), access: access, exclusions: [])
    guard (try? NASPeople(library: standalone, device: device, flag: flag, refresh: false)) == nil,
          device.operations.count == 4 else { throw fault("打开既有人物筛选不应主动同步") }
    let directory = try NASPeople(library: standalone, device: device, flag: flag)
    device.response = { [unowned device] fields in
        guard fields["action"] as? String == "members", fields["version"] as? String == "v1",
              fields["group"] as? String == device.second else { throw fault("未按分组版本读取成员") }
        return ["state": "ok", "version": "v1", "total": 1, "group": device.group(2), "members": [device.member(2)]]
    }
    let members = try directory.members(group: device.second, offset: 0, limit: 48, version: "v1", flag: flag)
    _ = try NASPeople(library: standalone, device: device, flag: flag, refresh: false)
    guard members.total == 1, members.rows.count == 1, members.rows[0].shot?.sharedRevision == 2,
          members.rows[0].frame == device.frame(2), directory.previewAccess.exclusion(device.root + "/excluded") != nil,
          device.operations.suffix(4) == ["protection.sync", "protection.ack", "library.sync", "faces.groups"],
          try shared.checkpoint()?.cursor == state.cursor else { throw fault("轻清单不得覆盖共享浏览或假定原片已挂载") }
    var blockedAccess = access
    blockedAccess.browseOnly.insert(device.root + "/album/2")
    let blocked = PeopleLibrary(url: url, root: device.root, checkpoint: nil, photos: [],
                                corrections: .init(), access: blockedAccess, exclusions: [])
    let restricted = try NASPeople(library: blocked, device: device, flag: flag, refresh: false)
    let hidden = try restricted.members(group: device.second, offset: 0, limit: 48, version: "v1", flag: flag)
    guard hidden.rows.first?.shot == nil else { throw fault("清单不能绕过本地授权") }
    device.response = { [unowned device] _ in
        ["state": "ok", "version": "v1", "total": 1, "matches": [device.member(2)]]
    }
    let missing = try directory.search(groups: [device.second], mode: .any, version: "v1", flag: flag)
    guard missing.total == 1, missing.represented == 0, missing.cacheIDs.isEmpty
    else { throw fault("清单封面不等同于当前图库的原片") }
    print("PASS · 独立 NAS 轻清单可按授权预览，缺失原片不计入图库")

    device.response = { [unowned device] fields in
        let expected: [String: Any] = ["action": "similar", "group": device.second, "q": "同场",
             "offset": 0, "limit": 1, "version": "v1", "token": "policy", "inventory": "snapshot"]
        guard NSDictionary(dictionary: fields).isEqual(to: expected) else { throw fault("相似组请求字段错误") }
        return ["state": "ok", "version": "v1", "total": 1, "groups": [device.group(1)]]
    }
    let ranked = try nas.similar(group: device.second, q: "同场", offset: 0, limit: 1, version: "v1", flag: flag)
    guard ranked.total == 1, ranked.rows.first?.id == device.first,
          ranked.rows.first?.cover.shot?.cacheID == remote[0].cacheID else { throw fault("相似组封面应来自当前授权清单") }
    for (version, row) in [("v1", 2), ("v2", 1)] {
        device.response = { [unowned device] _ in
            ["state": "ok", "version": version, "total": 1, "groups": [device.group(row)]]
        }
        guard (try? nas.similar(group: device.second, q: "", offset: 0, limit: 1, version: "v1", flag: flag)) == nil
        else { throw fault("不能将保留组或过期结果作为合并候选") }
    }
    print("PASS · NAS 相似组授权、分页参数、封面与目标排除")

    let excluded = try copy("excluded"), previous = try copy("previous"), detached = try copy("detached")
    let replaced = try copy("replaced")
    try Data("replacement".utf8).write(to: file(replaced.path("a.jpg")), options: .atomic)
    var corrected = PhotoCorrections()
    corrected.apply(PhotoCorrection(date: Date(), copy: PhotoCopy(detached)!, action: .split("separate")))
    var stale = remote[0]
    stale.sharedRevision = 82
    var unverified = local
    unverified.evidence = nil
    var limited = try shared.protection()!.access(local: [excluded.folder])
    limited.browseOnly.insert(previous.id)
    let searchLibrary = PeopleLibrary(url: url, root: device.root, checkpoint: state,
                                      photos: [stale, remote[0], local, excluded, previous, detached, replaced, unverified, remote.last!],
                                      corrections: corrected, access: limited, exclusions: [])
    let search = try NASPeople(library: searchLibrary, device: device, flag: flag)
    device.response = { [unowned device] fields in
        guard fields["action"] as? String == "search", fields["version"] as? String == "v1",
              fields["groups"] as? [String] == [device.first, device.second], fields["mode"] as? String == "all",
              fields["limit"] as? Int == 80, let offset = fields["offset"] as? Int, [0, 80].contains(offset)
        else { throw fault("同框搜索的组、分页或版本错误") }
        return ["state": "ok", "version": "v1", "total": 81, "matches": ((offset + 1)...min(offset + 80, 81)).map(device.member)]
    }
    let matches = try search.search(groups: [device.first, device.second], mode: .all, version: "v1", flag: flag)
    guard matches.total == 81, matches.represented == 2,
          matches.cacheIDs == [local.cacheID, remote[0].cacheID, remote.last!.cacheID],
          device.queries.suffix(2).compactMap({ $0["offset"] as? Int }) == [0, 80]
    else { throw fault("同框命中按画面去重，并限定当前已核验、未排除、未拆分的副本") }
    device.response = { fields in
        guard fields["mode"] as? String == "any" else { throw fault("未保留任一匹配条件") }
        return ["state": "ok", "version": "v1", "total": 0, "matches": []]
    }
    let empty = try search.search(groups: [device.first], mode: .any, version: "v1", flag: flag)
    guard empty.total == 0, empty.represented == 0, empty.cacheIDs.isEmpty else { throw fault("空结果不能展示全部照片") }
    print("PASS · 跨页同框、任一、真实副本与空结果")

    let live = try NASPeople(library: input, device: device, flag: flag)
    device.response = { [unowned device] fields in
        switch fields["action"] as? String {
        case "list":
            return ["state":"ok", "liveReferences":true, "version":"opened", "total":2,
                    "groups":[device.group(1), device.group(2)]]
        case "references":
            guard fields["version"] == nil, fields["groups"] as? [String] == [device.first, device.second]
            else { throw fault("应在提交时按所选 ID 读取最新人物") }
            return ["state":"ok", "version":"submitted",
                    "groups":[["id":device.first, "name":"新名称"], ["id":device.second, "name":""]]]
        case "search":
            guard fields["version"] as? String == "submitted" else { throw fault("查询使用了打开时的旧版本") }
            let positive = fields["groups"] as? [String] == [device.first]
            return ["state":"ok", "version":"submitted", "total":positive ? 1 : 0,
                    "matches":positive ? [device.member(1)] : []]
        default: throw fault("不应重新同步清单")
        }
    }
    let opened = try live.list(q: "", offset: 0, limit: 2, version: nil, flag: flag)
    let submitted = try PeopleSelection(groups: opened.rows, excluded: [device.second]).resolve(
        in: live, version: opened.version, source: .nas, photos: remote, flag: flag)
    guard submitted.version == "submitted", submitted.selection.included.first?.name == "新名称",
          submitted.matches?.cacheIDs == [remote[0].cacheID],
          device.queries.suffix(3).compactMap({ $0["action"] as? String }) == ["references","search","search"]
    else { throw fault("人物筛选没有绑定到提交时的版本") }
    print("PASS · 旧列表提交时只解析已选 ID，包含和排除共用当前版本")

    try checkSearchRequests(device, url: url, state: state, photos: remote)

    device.response = { [unowned device] fields in
        guard fields["moveFrom"] as? String == device.first, fields["action"] as? String == "list",
              fields["q"] as? String == "同场", fields["version"] as? String == "v1"
        else { throw fault("迁移查找应带原组身份") }
        var row = device.group(2)
        row["sharedFrames"] = [device.frame(1)]
        row["count"] = 2
        return ["state":"ok", "version":"v1", "total":1, "groups":[row]]
    }
    let targets = try nas.targets(from: device.first, q: "同场", offset: 0, limit: 48, version: "v1", flag: flag)
    precondition(targets.rows.first?.frames == [device.frame(1)])
    let id = device.member(1)["id"] as! String
    let edits: [(PeopleChange, String, [String: Any], String)] = [
        (.rename(group: device.first, name: "  同场  "), "rename", ["group": device.first, "name": "同场"], device.first),
        (.cover(group: device.first, member: id), "cover", ["group": device.first, "member": id], device.first),
        (.split(group: device.first, members: [id]), "split", ["group": device.first, "members": [id]], device.second),
        (.split(group: device.first, members: [id], destination: .new(name: "晴天")), "split",
         ["group":device.first, "members":[id], "name":"晴天"], device.second),
        (.split(group: device.first, members: [id], destination: .existing(device.second)), "move",
         ["group":device.first, "members":[id], "target":device.second], device.second),
        (.visibility(group: device.first, members: [id], ignored: true), "ignore",
         ["group":device.first, "members":[id]], device.first),
        (.visibility(group: device.first, members: nil, ignored: false), "restore", ["group":device.first], device.first),
        (.deny(groups: [device.first, device.second]), "deny", ["groups":[device.first, device.second]], device.first),
        (.merge(groups: [device.first, device.second]), "merge", ["groups": [device.first, device.second]], device.first)
    ]
    var version = "v1"
    for (index, item) in edits.enumerated() {
        let (edit, action, attributes, target) = item
        var expected = attributes
        expected["action"] = action
        expected["version"] = version
        expected["token"] = "policy"
        expected["inventory"] = "snapshot"
        let next = "v\(index + 2)"
        device.response = { fields in
            guard NSDictionary(dictionary: fields).isEqual(to: expected) else { throw fault("编辑字段错误") }
            return ["state": "ok", "group": target, "version": next]
        }
        let updated = try nas.change(edit, version: version, flag: flag)
        guard updated.group == target, updated.version == next else { throw fault("编辑后未切到最新版本和目标组") }
        version = updated.version
    }
    for reason in ["frame", "models", "denied"] {
        device.response = { _ in ["state":"invalid", "reason":reason] }
        do {
            _ = try nas.change(.merge(groups: [device.first, device.second]), version: version, flag: flag)
            preconditionFailure("服务端冲突不可视作成功")
        } catch let conflict as PeopleConflict { precondition(conflict.rawValue == reason) }
    }
    func changed<T>(_ action: () throws -> T) throws {
        do { _ = try action(); throw fault("过期请求被当成有效结果") }
        catch PeopleDirectoryError.changed {}
    }
    for state in ["stale", "changed", "inventory"] {
        let before = device.queries.count
        device.response = { _ in ["state": state] }
        do {
            _ = try nas.change(.cover(group: device.first, member: id), version: version, flag: flag)
            throw fault("过期写入不可视作成功")
        } catch let reason as PeopleDirectoryError {
            precondition(reason == (state == "inventory" ? .inventory : state == "stale" ? .stale : .changed))
        }
        guard device.queries.count == before + 1 else { throw fault("不可重放过期写入") }
    }
    let stopped = StopFlag()
    stopped.stop()
    let before = device.queries.count
    guard (try? nas.change(edits[0].0, version: version, flag: stopped)) == nil, device.queries.count == before
    else { throw fault("用户取消后不应发出请求") }
    print("PASS · 改名、封面、拆分、合并和冲突不重放")
    let event = UUID().uuidString.lowercased()
    device.response = { fields in
        guard fields["action"] as? String == "history" else { throw fault("未查询跨端历史") }
        return ["state":"ok", "version":"history1", "more":false, "entries":[
            ["id":event, "action":"merge", "source":"Web", "name":"蓝", "undone":false, "canUndo":true]
        ]]
    }
    let log = try nas.history(offset: 0, version: nil, flag: flag)
    guard let merge = log.entries.first, merge.canUndo, merge.source == "Web" else { throw fault("跨端历史缺失") }
    device.response = { [unowned device] fields in
        guard fields["action"] as? String == "undo", fields["event"] as? String == event,
              fields["version"] as? String == "history1" else { throw fault("撤销未绑定已加载的历史版本") }
        return ["state":"ok", "group":device.first, "version":"history2"]
    }
    try nas.undo(merge, version: log.version, flag: flag)
    print("PASS · Mac 可按历史版本撤销已同步的 Web 合并")

    device.response = { [unowned device] _ in
        ["state": "ok", "version": "v1", "total": 2, "groups": [device.group(1), device.group(1)]]
    }
    guard (try? nas.list(q: "", offset: 0, limit: 48, version: "v1", flag: flag)) == nil
    else { throw fault("重复分组会破坏分页和选中状态") }
    device.response = { [unowned device] fields in
        let first = fields["offset"] as? Int == 0
        return ["state": "ok", "version": first ? "v1" : "v2", "total": 81,
                "matches": first ? (1...80).map(device.member) : [device.member(81)]]
    }
    try changed { try nas.search(groups: [device.first], mode: .all, version: "v1", flag: flag) }
    let paired = PeopleLibrary(url: url, root: device.root, checkpoint: state, photos: remote,
                               corrections: .init(), access: access, exclusions: [])
    try checkWallSnapshot(device, library: paired)
    try checkCoverRefresh(device, library: paired, state: state)
    try checkSearchInventory(device, library: paired, state: state)
    try checkQuietDirectory(device, library: paired, state: state)
    try checkChangingDirectory(device, library: paired, state: state)
    try checkOfflineTransfer(device, local: local, library: paired, snapshot: shared.snapshot(root: device.root)!)
    device.response = { [unowned device] _ in
        var policy = try shared.protection()!
        policy.pending = true
        try JSONEncoder().encode(policy).write(to: shared.policyURL, options: .atomic)
        return ["state": "ok", "version": "v1", "total": 1, "groups": [device.group(1)]]
    }
    try changed { try nas.list(q: "", offset: 0, limit: 48, version: "v1", flag: flag) }
    let afterRevocation = device.queries.count
    try changed { try nas.change(edits[0].0, version: "v1", flag: flag) }
    guard device.queries.count == afterRevocation else { throw fault("授权变更后不可发出编辑请求") }
    print("PASS · 分页版本漂移与请求途中授权变化整批失效")
}

private func checkCoverRefresh(_ device: PeopleDevice, library: PeopleLibrary, state: LibraryCheckpoint) throws {
    let original = LibrarySettings()
    var settings = original
    settings.source = device.root
    settings.save()
    let (view, window) = try device.browser(library, state: state)
    defer { window.contentView = nil; original.save() }
    var version = "start", reject = "inventory", writes = 0, cover = 1
    var rotate = false
    device.response = { [unowned device] fields in
        var row = device.group(1)
        row["count"] = 2
        row["cover"] = device.member(cover)
        switch fields["action"] as? String {
        case "list":
            if rotate {
                rotate = false
                device.inventory = "snapshot"
                return ["state":"inventory"]
            }
            return ["state":"ok", "version":version, "total":1, "groups":[row]]
        case "members":
            guard fields["version"] as? String == version else { return ["state":"stale"] }
            return ["state":"ok", "version":version, "group":row, "total":2, "members":[device.member(1),device.member(2)]]
        case "cover":
            writes += 1
            guard fields["version"] as? String == version else { throw fault("不应沿用旧版本") }
            if reject == "inventory" { device.inventory = "new" }
            version += "x"
            if !reject.isEmpty { return ["state":reject] }
            cover = 2
            return ["state":"ok", "version":version, "group":device.first]
        default: throw fault("意外的人物请求")
        }
    }
    view.showFaceManagement()
    let manager = view.workspace!.tool as! PeopleSession
    settle(manager)
    manager.open(manager.groups[0])
    settle(manager)
    let chosen = manager.members[1]
    for reason in ["inventory", "stale"] {
        reject = reason
        let before = writes
        manager.cover(chosen)
        settle(manager)
        guard writes == before + 1, manager.focusedFace == chosen.id, manager.detail?.id == device.first,
              manager.detail?.cover.id != chosen.id, manager.issue.contains("未保存") else {
            throw fault("换封面后应更新清单并保留待确认的照片 · " + manager.issue)
        }
    }
    reject = ""
    manager.cover(chosen)
    settle(manager)
    guard writes == 3, manager.detail?.cover.id == chosen.id, manager.groups.first?.cover.id == chosen.id,
          manager.issue.isEmpty else { throw fault("重新确认封面失败") }
    manager.back()
    rotate = true
    manager.reload()
    settle(manager)
    guard manager.issue.isEmpty, manager.groups.first?.cover.id == chosen.id, writes == 3,
          view.sharedCheckpoint?.cursor == "snapshot" else { throw fault("刷新必须主动获取新清单 · " + manager.issue) }
    let upload = TransferJob(route: .backup, source: view.target.path, destination: view.root, items: [])
    view.copying = StopFlag()
    view.transfers.jobs = [upload]
    view.transfers.active = upload.id
    let transfer = view.copying
    var rejected = 0
    let normal = device.response
    device.response = { [unowned device] fields in
        if fields["action"] as? String == "list" && rejected < 2 {
            rejected += 1
            device.inventory = "during-upload-\(rejected)"
            return ["state":"inventory"]
        }
        return try normal(fields)
    }
    manager.reload()
    settle(manager)
    guard rejected == 2, manager.issue.isEmpty, manager.groups.first?.cover.id == chosen.id, writes == 3,
          view.sharedCheckpoint?.cursor == "during-upload-2", view.copying === transfer, view.transfers.active == upload.id
    else { throw fault("手动上传时人物刷新仍在用旧清单 · " + manager.issue) }
    device.response = normal
    view.copying = nil
    view.transfers.active = nil
    view.transfers.jobs = []
    rotate = true
    manager.reload()
    settle(manager)
    print("PASS · 传输期间按需更新被拒绝的清单，只重试人物读取，上传和改名均不重放")
    manager.open(manager.groups[0])
    settle(manager)
    reject = "changed"
    manager.cover(manager.members[0])
    settle(manager)
    guard manager.groups.isEmpty, manager.detail == nil, writes == 4 else { throw fault("真实授权变化必须停止") }
    print("PASS · 清单变化主动刷新，换封面保留原照片待确认，授权变化不重试")
}

private func checkSearchInventory(_ device: PeopleDevice, library: PeopleLibrary, state: LibraryCheckpoint) throws {
    let original = LibrarySettings()
    var settings = original
    settings.source = device.root
    settings.save()
    let (view, window) = try device.browser(library, state: state)
    defer { window.contentView = nil; original.save() }
    let upload = TransferJob(route: .backup, source: view.target.path, destination: view.root, items: [])
    let transfer = StopFlag()
    view.copying = transfer
    view.transfers.jobs = [upload]
    view.transfers.active = upload.id
    let rows = device.directoryGroups()
    var rotations = ["first", "second", "third", "fourth"]
    var staleAction = "list"
    var version = "v0"
    device.response = { [unowned device] fields in
        let action = fields["action"] as? String
        if action == staleAction, !rotations.isEmpty {
            device.inventory = rotations.removeFirst()
            version += "x"
            return ["state":"inventory"]
        }
        if let expected = fields["version"] as? String, expected != version { return ["state":"stale"] }
        switch action {
        case "list":
            let offset = fields["offset"] as! Int, limit = fields["limit"] as! Int
            return ["state":"ok", "version":version, "total":rows.count, "groups":Array(rows.dropFirst(offset).prefix(limit))]
        case "members":
            return ["state":"ok", "version":version, "group":rows[0], "total":1, "members":[device.member(1)]]
        case "references":
            return ["state":"ok", "version":version, "groups":[["id":device.first, "name":"同场 1"]]]
        case "search":
            return ["state":"ok", "version":version, "total":1, "matches":[device.member(1)]]
        default: throw fault("人物搜索不应重放写操作")
        }
    }
    view.search()
    let draft = view.searchSession!.people
    draft.start()
    settle(draft)
    guard draft.groups.count == 48, rotations.isEmpty, draft.issue.isEmpty else {
        throw fault("传输中搜索人物首页应自动追上连续发布的清单 · " + draft.issue)
    }
    draft.query = "同"
    settle(draft)
    draft.toggle(draft.groups[0])
    draft.toggle(draft.groups[1])
    draft.toggle(draft.groups[1])
    var emptied = false
    let watch = draft.$groups.sink { if $0.isEmpty { emptied = true } }
    defer { watch.cancel() }
    func finishPage(_ ready: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while (!ready() || draft.busy || draft.paging) && draft.issue.isEmpty && Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
    rotations = ["page"]
    view.showPeopleDirectory()
    draft.more()
    finishPage { draft.groups.count == 49 }
    guard draft.groups.count == 49, draft.query == "同", draft.selection.excluded == [device.second],
          draft.issue.isEmpty else { throw fault("清单更新丢失全部人物的页码或搜索草稿 · " + draft.issue) }
    staleAction = "members"
    rotations = ["detail"]
    draft.open(draft.groups[0])
    finishPage { draft.members.count == 1 }
    guard draft.detail?.id == device.first, draft.members.count == 1, draft.issue.isEmpty else {
        throw fault("打开人物时应仅重试成员页 · " + draft.issue)
    }
    draft.back()
    view.closeWorkspace()
    draft.removeFromSelection(device.second)
    staleAction = "search"
    rotations = ["snapshot"]
    var results = [PeopleFilter]()
    draft.resolve { if let result = $0 { results.append(result) } }
    settle(draft)
    guard results.count == 1, results.first?.matches?.represented == 1, !emptied,
          draft.issue.isEmpty, view.sharedCheckpoint?.cursor == "snapshot",
          view.copying === transfer, view.transfers.active == upload.id else {
        throw fault("搜索应保留已有列表、只提交一次并保持原传输 · " + draft.issue)
    }
    print("PASS · 传输期间搜索人物连续清单变化，保留选中、排除、列表、成员和单次提交")
}

private func checkWallSnapshot(_ device: PeopleDevice, library: PeopleLibrary) throws {
    let recent = NASPeople.Wall(), flag = StopFlag()
    var version = "wall1"
    var offsets = [Int]()
    device.response = { [unowned device] fields in
        guard fields["action"] as? String == "list", let offset = fields["offset"] as? Int,
              fields["limit"] as? Int == 80 else { throw fault("人物墙应按 80 组读取") }
        offsets.append(offset)
        let rows = ((offset + 1)...min(81, offset + 80)).map { i -> PeopleDevice.JSON in
            var row = device.group(i)
            row["id"] = String(format: "10000000-0000-4000-8000-%012d", i)
            return row
        }
        return ["state":"ok", "version":version, "total":81, "groups":rows]
    }
    func read(_ offset: Int) throws -> [PeopleGroup] {
        let directory = try NASPeople(library: library, device: device, flag: flag)
        return try directory.wall(recent, offset: offset, version: offset == 0 ? nil : version, flag: flag).rows
    }
    let first = try read(0), last = try read(80), restored = try read(0)
    guard first.count == 80, last.count == 1, restored.map(\.id) == (first + last).map(\.id),
          restored.last?.cover.shot?.sharedRevision == 81, offsets == [0, 80, 0] else {
        throw fault("重新进入应核对首屏后复用同版本已读页")
    }
    version = "wall2"
    guard try read(0).count == 80 else { throw fault("版本改变后应丢弃已读页") }
    print("PASS · NAS 人物墙复用同版本的已读页，变更后重新分页")
}

private func checkChangingDirectory(_ device: PeopleDevice, library: PeopleLibrary, state: LibraryCheckpoint) throws {
    let (view, window) = try device.browser(library, state: state)
    let original = LibrarySettings()
    defer { original.save(); device.peopleVersion = nil }
    var settings = original
    settings.source = device.root
    settings.save()
    var groups = device.directoryGroups()
    var duringList: (() -> Void)?
    var renamedID: String?
    var hits = Array(1...32)
    groups[0]["membership"] = "a"
    groups[0]["count"] = hits.count
    device.peopleVersion = "v1"
    device.response = { [unowned device] fields in
        if fields["action"] as? String == "search" {
            guard fields["groups"] as? [String] == [device.first] else { throw fault("提交了未选定的人物") }
            return ["state":"ok", "version":device.peopleVersion!, "matches":hits.map(device.member), "total":hits.count]
        }
        if fields["action"] as? String == "references", let ids = fields["groups"] as? [String] {
            if ids == [device.first] {
                let current = ["id":device.first, "name":groups[0]["name"]!, "membership":groups[0]["membership"]!]
                return ["state":"ok","version":device.peopleVersion!,"groups":[current]]
            }
            if let renamedID, ids == [renamedID] {
                return ["state":"ok","version":device.peopleVersion!,"groups":[["id":renamedID, "name":"远山"]]]
            }
            guard ids == [device.second] else { return ["state":"stale"] }
            let references = ids.map { id in ["id":id == device.second ? device.first : id, "name":"同场 云"] }
            return ["state":"ok","version":device.peopleVersion!,"groups":references]
        }
        guard fields["action"] as? String == "list", let offset = fields["offset"] as? Int,
              let limit = fields["limit"] as? Int else { throw fault("草稿不应自动提交") }
        if let version = fields["version"] as? String, version != device.peopleVersion { return ["state":"stale"] }
        duringList?()
        return ["state":"ok", "version":device.peopleVersion!, "total":groups.count,
                "groups":Array(groups.dropFirst(offset).prefix(limit))]
    }
    view.search()
    let draft = view.searchSession!.people
    draft.start()
    settle(draft)
    draft.query = "同"
    settle(draft)
    draft.toggle(draft.groups[0])
    view.searchSession!.parse(applyNow: true)
    settle(draft)
    view.search()
    groups[0]["name"] = "同场 晨云"
    device.peopleVersion = "v1a"
    var pages = [Int]()
    let paging = draft.$groups.dropFirst().sink { pages.append($0.count) }
    draft.more()
    settle(draft)
    let deadline = Date().addingTimeInterval(3)
    while draft.issue.isEmpty && draft.groups.count != 49 && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    paging.cancel()
    guard pages == [49], draft.selection.groups.first?.name == "同场 晨云",
          draft.issue.isEmpty, view.list.count == hits.count, view.peopleFilter?.matches != nil else {
        throw fault("翻页先遇到目录版本变化须原地接续，保留勾选和已提交命中 · \(pages) · " + draft.issue)
    }
    print("PASS · 翻页先于版本通知时原地接续新目录，不清空已提交命中")
    draft.toggle(draft.groups[1])
    draft.mode = .any
    let responder = window.firstResponder
    var changes = [Int]()
    let rows = draft.$groups.dropFirst().sink { changes.append($0.count) }
    defer { rows.cancel() }
    func poll(until ready: () -> Bool) {
        view.pollPairedLibrary()
        let deadline = Date().addingTimeInterval(4)
        while (view.checkingProtection || view.searching || !ready()) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
    groups[0]["name"] = "同场 云"
    groups[48]["name"] = "同场 雨"
    device.peopleVersion = "v2"
    poll { draft.groups.last?.name == "同场 雨" }
    let before = device.queries.count
    poll { true }
    guard changes == [49], draft.groups.first?.name == "同场 云", draft.groups.last?.name == "同场 雨",
          draft.selection.groups.map(\.name) == ["同场 云","同场 2"], draft.mode == .any,
          draft.query == "同", window.firstResponder === responder, draft.issue.isEmpty,
          device.queries.count == before else {
        throw fault("NAS 改名应原地更新勾选和第二页，重复通知无变化 · \(changes) · " + draft.issue)
    }
    print("PASS · NAS 轮询更新选中和未选中名称，保留第二页和找人草稿")

    groups.remove(at: 1)
    hits.append(33)
    groups[0]["count"] = hits.count
    groups[0]["membership"] = "b"
    device.peopleVersion = "v3"
    poll { draft.total == 48 }
    guard draft.selection.groups.map(\.id) == [device.first], draft.mode == .any, draft.issue.isEmpty,
          draft.query == "同", changes == [49,48] else {
        throw fault("任意一人中已选组应跟随 NAS 合并并去重 · \(draft.selection.groups.map(\.id))")
    }
    print("PASS · 归属唯一的 NAS 合并保留草稿勾选并去重")

    let lost = draft.groups[12]
    draft.toggle(lost)
    draft.toggle(lost)
    groups.remove(at: 12)
    device.peopleVersion = "v4"
    poll { draft.total == 47 }
    draft.toggle(draft.groups[1])
    let prior = device.queries.count
    view.searchSession!.parse(applyNow: true)
    settle(draft)
    guard draft.blocked, draft.issue.contains(lost.name), draft.selection.excluded == [lost.id],
          draft.groups.count == 47, device.queries.count == prior else {
        throw fault("无法确认排除组时应只提示该组，其他勾选不能跳过核对 · " + draft.issue)
    }
    draft.removeFromSelection(lost.id)
    guard !draft.blocked, draft.issue.isEmpty, draft.selection.groups.count == 2 else {
        throw fault("移除失效条件后应能继续使用其他勾选")
    }
    print("PASS · 移除缺少唯一归属的排除组前拒绝扩大筛选范围")

    let pane = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 260),
                        styleMask: [.borderless], backing: .buffered, defer: false)
    let host = NSHostingView(rootView: PeopleSearchSection(session: draft).frame(width: 360))
    pane.contentView = host
    func render() {
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    func scroll(_ view: NSView) -> NSScrollView? {
        if let value = view as? NSScrollView, (value.documentView?.frame.width ?? 0) > 1000 { return value }
        return view.subviews.lazy.compactMap(scroll).first
    }
    render()
    guard let wall = scroll(host) else { throw fault("应能滚动找人候选项") }
    wall.contentView.scroll(to: NSPoint(x: 733, y: 0))
    wall.reflectScrolledClipView(wall.contentView)
    render()
    let x = wall.documentVisibleRect.minX
    let pinned = draft.groups[10].id
    var added = device.group(50)
    added["id"] = "10000000-0000-4000-8000-000000000050"
    added["name"] = "同场 新"
    groups.insert(added, at: 0)
    device.peopleVersion = "v5"
    poll { draft.total == 48 }
    render()
    guard x > 700, draft.groups[11].id == pinned, scroll(host) === wall,
          abs(wall.documentVisibleRect.minX - x - 72) < 1 else {
        throw fault("组前新增应保留首个可见项与相对偏移 · \(x) → \(wall.documentVisibleRect.minX)")
    }
    groups.remove(at: 11)
    groups.remove(at: 0)
    device.peopleVersion = "v6"
    poll { draft.total == 46 }
    render()
    guard abs(wall.documentVisibleRect.minX - x) < 1 else {
        throw fault("可见首项与前项同时移除后应就近定位 · \(wall.documentVisibleRect.minX)")
    }
    print("PASS · SwiftUI 横排首项前插与移除保留邻近项和相对位置")

    draft.clearSelection()
    draft.toggle(draft.groups[0])
    view.searchSession!.parse(applyNow: true)
    settle(draft)
    guard view.list.count == 33, let chosen = view.list.last else { throw fault("应已提交 33 张人物命中") }
    view.select(32)
    view.checkedPhotos = [chosen.cacheID]
    view.search()
    draft.toggle(draft.groups[1])
    let sent = device.queries.count
    groups[0]["name"] = "同场 晚云"
    device.peopleVersion = "v7"
    poll { view.query.contains("晚云") }
    guard view.query.contains("晚云"), view.peopleFilter?.selection.groups.count == 1,
          draft.selection.groups.count == 2, view.checkedPhotos == [chosen.cacheID],
          !device.queries.dropFirst(sent).contains(where: { $0["action"] as? String == "search" }) else {
        throw fault("只改名时应原地更新已提交筛选，不重跑照片搜索 · " + view.query)
    }
    print("PASS · 已提交的 NAS 人物改名只更新名称，不提交草稿或重跑命中")

    let removed = view.list[10]
    view.checkedPhotos.insert(removed.cacheID)
    hits.removeAll { $0 == removed.sharedRevision! }
    hits.append(68)
    groups[0]["membership"] = "c"
    device.peopleVersion = "v8"
    poll { view.list.contains(where: { $0.sharedRevision == 68 }) }
    poll { true }
    guard view.list.count == 33, !view.list.contains(where: { $0.cacheID == removed.cacheID }),
          view.current?.cacheID == chosen.cacheID, view.checkedPhotos == [chosen.cacheID],
          draft.selection.groups.count == 2, view.peopleFilter?.selection.groups.count == 1,
          device.queries.dropFirst(sent).filter({ $0["action"] as? String == "search" }).count == 1 else {
        throw fault("命中一增一减后应只核对已提交组并保留当前照片和有效勾选 · " + view.query)
    }
    print("PASS · 命中总量不变仍能核对已提交的增减，保留当前照片和有效勾选")

    view.switchMode(false)
    view.select(16)
    view.stripX = 13 * 112 + 9
    let neighbor = view.list[17]
    let removedIDs = [view.list[1], view.list[2], view.list[16]].compactMap(\.sharedRevision)
    hits.removeAll { removedIDs.contains($0) }
    groups[0]["count"] = hits.count
    groups[0]["membership"] = "d"
    device.peopleVersion = "v9"
    poll { view.list.count == 30 }
    guard view.current?.cacheID == neighbor.cacheID, view.stripX == 11 * 112 + 9,
          view.checkedPhotos == [chosen.cacheID] else {
        throw fault("当前照片消失后应就近定位并保留胶片首项偏移 · \(view.current?.main ?? "-") · \(view.stripX)")
    }
    print("PASS · 已提交结果同时移除当前照片和此前的命中，胶片与当前照片各自定位")

    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 410),
                         styleMask: [.borderless], backing: .buffered, defer: false)
    let grid = NSHostingView(rootView: PeopleManager(session: draft).frame(width: 680, height: 410))
    panel.contentView = grid
    grid.layoutSubtreeIfNeeded()
    render()
    func vertical(_ view: NSView) -> NSScrollView? {
        if let value = view as? NSScrollView, (value.documentView?.frame.height ?? 0) > 500 { return value }
        return view.subviews.lazy.compactMap(vertical).first
    }
    guard let tiles = vertical(grid) else { throw fault("找人展开后应显示可滚动的人脸墙") }
    tiles.contentView.scroll(to: NSPoint(x: 0, y: 192))
    tiles.reflectScrolledClipView(tiles.contentView)
    render()
    let top = tiles.documentVisibleRect.minY
    groups.removeSubrange(2..<9)
    device.peopleVersion = "v10"
    poll { draft.total == 39 }
    render()
    guard vertical(grid) === tiles, top > 170, abs(tiles.documentVisibleRect.minY - top + 87) < 1 else {
        throw fault("展开人脸墙应保留第一可见行的相对位置 · \(top) → \(tiles.documentVisibleRect.minY)")
    }
    print("PASS · SwiftUI 人脸墙在前排移除后保留非首屏偏移")

    groups[0]["name"] = "同场 夜云"
    device.peopleVersion = "v11"
    duringList = {
        DispatchQueue.main.sync { view.sharedSync = StopFlag() }
    }
    poll { view.sharedSync != nil }
    render()
    guard view.sharedSync != nil, draft.groups.first?.name == "同场 晚云" else {
        throw fault("正在核对清单时不应发布旧授权的回包")
    }
    duringList = nil
    view.sharedSync = nil
    poll { view.query.contains("夜云") }
    guard view.query.contains("夜云"), draft.groups.first?.name == "同场 夜云" else {
        throw fault("目录回包遇到清单核对后，后续相同的版本通知仍应生效")
    }
    print("PASS · 目录回包与下一次清单核对重叠时不会漏掉实际改名")

    let moved = draft.groups.last!
    renamedID = moved.id
    groups.removeLast()
    device.peopleVersion = "v12"
    duringList = {
        DispatchQueue.main.sync {
            if !draft.selection.groups.contains(where: { $0.id == moved.id }) { draft.toggle(moved) }
        }
    }
    var blocked = false
    let block = draft.$blocked.sink { if $0 { blocked = true } }
    poll { draft.total == 38 }
    block.cancel()
    duringList = nil
    guard draft.total == 38, !blocked, draft.issue.isEmpty, draft.selection.groups.last?.name == "远山",
          draft.selection.groups.last?.id == moved.id, view.peopleFilter?.selection.groups.count == 1 else {
        throw fault("新版列表返回前新选的组改名后不再匹配，应核对并保留勾选 · " + draft.issue)
    }
    print("PASS · 回包期间新选人物移出搜索范围时核对有效归属")

    let saved = SavedView(name: "云", search: PhotoSearch(), people: SavedPeople(view.peopleFilter!))
    view.openView(saved)
    poll { view.list.count == hits.count }
    guard view.searchSession == nil, view.list.count == hits.count else { throw fault("应已打开保存的找人视图") }
    let initial = device.queries.count
    groups[2]["name"] = "另一人"
    device.peopleVersion = "v13"
    poll { view.peopleFilter?.version == "v13" }
    let actions = device.queries.dropFirst(initial).compactMap { $0["action"] as? String }
    guard actions.contains("references"), !actions.contains("search"), view.list.count == hits.count,
          view.peopleFilter?.version == "v13" else {
        throw fault("保存视图遇到无关改名时不应重跑照片搜索 · \(actions)")
    }
    hits.removeLast()
    groups[0]["membership"] = "e"
    groups[0]["count"] = hits.count
    device.peopleVersion = "v14"
    poll { view.list.count == hits.count }
    guard view.list.count == hits.count, device.queries.dropFirst(initial).filter({ $0["action"] as? String == "search" }).count == 1
    else { throw fault("保存视图所选组成员变化时仍应更新一次命中") }
    print("PASS · 保存的找人视图只在所选组成员变化时重查照片")
}

private func checkQuietDirectory(_ device: PeopleDevice, library: PeopleLibrary, state: LibraryCheckpoint) throws {
    let other = assemble([["other", "outside.jpg"]], root: "/test-library")[0]
    let (view, window) = try device.browser(library, state: state, local: [other])
    let sections = Dictionary(grouping: library.photos, by: \.date)
    let groups = device.directoryGroups()
    device.response = { [unowned device] fields in
        if fields["action"] as? String == "search" {
            return ["state":"ok", "version":"v1", "total":1, "matches":[device.member(1)]]
        }
        if fields["action"] as? String == "references" {
            return ["state":"ok", "version":"v1", "groups":[["id":device.first, "name":"同场 1"]]]
        }
        guard fields["action"] as? String == "list", let offset = fields["offset"] as? Int,
              let limit = fields["limit"] as? Int else { throw fault("草稿不应自动提交") }
        return ["state":"ok", "version":"v1", "total":groups.count,
                "groups":Array(groups.dropFirst(offset).prefix(limit))]
    }
    view.search()
    let draft = view.searchSession!.people
    draft.start()
    settle(draft)
    draft.query = "同"
    settle(draft)
    guard draft.groups.count == 48 else { throw fault("找人没有显示第一页 · " + draft.issue) }
    func check(_ phase: String) throws {
        let before = device.queries.count, ids = draft.groups.map(\.id), responder = window.firstResponder
        var flicker = [String]()
        let rows = draft.$groups.sink { if $0.map(\.id) != ids { flicker.append("剩 \($0.count) 组") } }
        let progress = draft.$progress.sink { if !$0.isEmpty { flicker.append($0) } }
        let issues = draft.$issue.sink { if !$0.isEmpty { flicker.append($0) } }
        defer { rows.cancel(); progress.cancel(); issues.cancel() }
        for _ in 0..<2 {
            view.sharedSync = StopFlag()
            view.sharedSync = nil
            view.showSharedInventory(state, photos: library.photos, groups: sections)
            settle(draft)
        }
        let requests = device.queries.dropFirst(before).compactMap { $0["action"] as? String }
        guard flicker.isEmpty, requests.isEmpty, draft.query == "同", window.firstResponder === responder else {
            throw fault("\(phase)时核对相同清单 · \(flicker) · \(requests)")
        }
    }
    let original = LibrarySettings()
    defer { original.save() }
    var settings = original
    settings.source = device.root
    settings.save()
    let operations = device.operations.count, beforePoll = device.queries.count
    view.pollPairedLibrary()
    let deadline = Date().addingTimeInterval(5)
    while view.checkingProtection && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    let observed = device.operations.dropFirst(operations)
    guard !view.checkingProtection, observed.contains("protection.check"), !observed.contains("library.sync"),
          device.queries.count == beforePoll, draft.groups.count == 48, draft.issue.isEmpty else {
        throw fault("无变化轮询不应重新读取清单与人脸 · \(observed)")
    }
    try check("输入")
    draft.more()
    settle(draft)
    guard draft.groups.count == 49 else { throw fault("找人没有显示第二页") }
    try check("翻页")
    draft.toggle(draft.groups[0])
    draft.toggle(draft.groups[1])
    draft.toggle(draft.groups[48])
    draft.toggle(draft.groups[48])
    try check("勾选")
    guard draft.selection.included.map(\.id) == [device.first, device.second], draft.mode == .all,
          draft.selection.excluded == [draft.groups[48].id] else { throw fault("未保留同框及排除条件") }
    print("PASS · 核对相同清单保留找人输入、翻页、同框和排除草稿")

    draft.clearSelection()
    draft.toggle(draft.groups[0])
    view.searchSession!.parse(applyNow: true)
    settle(draft)
    guard let photo = view.current, view.list.map(\.main) == ["1.jpg"] else { throw fault("未提交找人 · " + draft.issue) }
    view.checkedPhotos = [photo.cacheID]
    view.gridY = 92
    view.search()
    draft.toggle(draft.groups[1])
    draft.mode = .any
    let before = device.queries.count
    for event in ["评分", "相同清单"] {
        if event == "评分" {
            try view.db.set(other.id, 4)
            view.recount()
            view.rebuild(photo.id, preserveView: true)
        } else {
            view.showSharedInventory(state, photos: library.photos, groups: sections)
        }
        let deadline = Date().addingTimeInterval(4)
        while view.searching && Date() < deadline {
            guard view.list.count == 1 else { throw fault("\(event)期间命中被清空") }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        settle(draft)
        let requests = device.queries.dropFirst(before).compactMap { $0["action"] as? String }
        guard requests.isEmpty, view.current?.cacheID == photo.cacheID, view.checkedPhotos == [photo.cacheID],
              view.gridY == 92, draft.groups.count == 49, draft.selection.groups.count == 2, draft.mode == .any,
              view.peopleFilter?.selection.groups.map(\.id) == [device.first] else {
            throw fault("\(event)打断已提交找人或改变待提交条件 · \(requests) · \(draft.groups.count) 组")
        }
    }
    print("PASS · 无关目录评分与相同清单保留已提交结果和不同的待提交条件")

    let shared = try SharedLibrary(library.url)
    var flicker = [String]()
    let rows = draft.$groups.sink { if $0.count != 49 { flicker.append("剩 \($0.count) 组") } }
    let progress = draft.$progress.sink { if !$0.isEmpty { flicker.append($0) } }
    defer { rows.cancel(); progress.cancel() }
    device.inventory = "republished"
    view.sharedSync = StopFlag()
    _ = try shared.receive(device, root: device.root)
    view.sharedSync = nil
    let updated = try shared.snapshot(root: device.root)!
    view.showSharedInventory(updated.state, photos: updated.photos, groups: sections)
    settle(draft)
    guard flicker.isEmpty, device.queries.count == before, draft.issue.isEmpty,
          view.current?.cacheID == photo.cacheID, view.checkedPhotos == [photo.cacheID] else {
        throw fault("相同内容重新发布不应打断找人 · \(flicker) · \(draft.issue)")
    }
    view.searchSession!.parse(applyNow: true)
    settle(draft)
    let sent = device.queries.dropFirst(before)
    guard sent.count == 1, sent.first?["inventory"] as? String == "republished",
          sent.first?["action"] as? String == "search", view.peopleFilter?.selection.groups.count == 2 else {
        throw fault("新提交应使用已核对的新清单 · " + draft.issue)
    }
    print("PASS · 相同内容重新发布不刷新找人，下一次提交使用新清单")

    view.search()
    draft.toggle(draft.groups[2])
    let sentBefore = device.queries.count
    device.inventory = "snapshot"
    device.onInventory = {
        DispatchQueue.main.sync { view.searchSession!.parse(applyNow: true) }
    }
    defer { device.onInventory = nil }
    view.pollPairedLibrary()
    let end = Date().addingTimeInterval(5)
    while (view.checkingProtection || view.scanning != nil || view.searching || draft.busy ||
           view.peopleFilter?.selection.groups.count != 3) && Date() < end {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    let resumed = device.queries.dropFirst(sentBefore)
    guard resumed.count == 1, resumed.first?["inventory"] as? String == "snapshot",
          resumed.first?["action"] as? String == "search", view.peopleFilter?.selection.groups.count == 3 else {
        throw fault("共享清单发布前的提交应等新内容载入 · \(resumed.compactMap { $0["action"] as? String }) · \(draft.issue) · \(view.searchSummary)")
    }
    print("PASS · 配对核对与清单发布重叠时，提交只使用最新清单一次")

    view.search()
    let submitted = device.queries.count
    view.sharedSync = StopFlag()
    view.searchSession!.parse(applyNow: true)
    draft.mode = .all
    draft.removeFromSelection(device.first)
    view.sharedSync = nil
    settle(draft)
    guard device.queries.count == submitted, view.peopleFilter?.selection.groups.count == 3,
          draft.selection.groups.count == 2, draft.mode == .all, view.searchPanel != nil else {
        throw fault("核对期间修改条件后不得自动提交新草稿")
    }
    print("PASS · 等待核对时修改同框或移除人物，旧提交不自动套用新草稿")

    let editor = view.searchSession!
    for changeStars in [true, false] {
        editor.minimumStars = 3
        view.sharedSync = StopFlag()
        editor.parse(applyNow: true)
        if changeStars { editor.minimumStars = 5 }
        else {
            view.searchField.stringValue = "山"
            view.searchField.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }
        view.sharedSync = nil
        settle(draft)
        guard view.searchPanel != nil, device.queries.count == submitted,
              view.peopleFilter?.selection.groups.count == 3,
              changeStars ? editor.minimumStars == 5 : view.searchField.stringValue == "山" else {
            throw fault("等待清单时继续编辑星级或关键词，不应自动提交旧条件或关闭窗口")
        }
    }
    print("PASS · 等待期间改星级或继续输入关键词，取消旧提交并保留编辑器")
}

// Reopen the client after the first receipt is lost. Only the authorized
// NAS handles should appear in the outbox, even after consecutive edits.
private func checkOfflineTransfer(_ device: PeopleDevice, local: Shot, library: PeopleLibrary, snapshot: SharedSnapshot) throws {
    let flag = StopFlag()
    func directory() throws -> LocalPeople { try LocalPeople(library: library, flag: flag) }
    func exchange() throws {
        _ = try directory().exchange(device: device, snapshot: snapshot, flag: flag, verify: {})
    }
    var group = Array(repeating: device.first, count: 7) + [device.second]
    var covers = Set([1, 8])
    var third: String?
    var receipt: String?
    var originalTime: Int64?
    var hidden = false
    var veto = false
    var linked: String?
    var visibilityVersion = "before"
    var sourceName = "原组"
    func handle(_ i: Int) -> String { device.member(i)["id"] as! String }
    let detection: [String:Any] = ["box":[0.2,0.1,0.4,0.6], "eyes":[], "confidence":0.95,
                                   "vector":[1.0] + Array(repeating: 0.0, count: 511)]
    device.response = { fields in
        if fields["action"] as? String == "list" {
            let names = [device.first: sourceName, device.second: "目标", third!: "独立"]
            let rows = [8, 6, 4].map { i -> PeopleDevice.JSON in
                let id = group[i-1]
                return ["id": id, "name": names[id]!, "count": group.filter { $0 == id }.count, "cover":device.member(i)]
            }
            return ["state":"ok", "version":visibilityVersion, "total":rows.count, "groups":rows]
        }
        guard let change = fields["change"] as? [String:Any] else {
            var rows = [[String:Any]]()
            for i in 1...8 {
                let name = group[i-1] == device.first ? sourceName : group[i-1] == device.second ? "目标" : "独立"
                var member: [String:Any] = ["id":handle(i), "box":detection["box"]!, "name":name,
                    "group":group[i-1], "aliases":[], "cover":covers.contains(i), "previousCover":false]
                if group[i-1] == device.second {
                    member["groupIgnored"] = hidden
                    member["profile"] = linked
                    member["denied"] = veto ? [device.first] : []
                }
                let faces: [String:Any] = ["width":16, "height":16, "digest":device.frame(i), "detections":[detection]]
                rows.append(["frame":device.frame(i), "revision":String(i), "faces":faces, "members":[member]])
            }
            return ["state":"ok", "version":visibilityVersion == "before" ? (third ?? "before") : visibilityVersion, "complete":true, "profile":fields["profile"]!,
                    "token":"policy", "rows":rows, "head":37]
        }
        if let action = change["action"] as? String, ["deny", "ignore", "link", "restore"].contains(action) {
            if action == "deny" {
                precondition(change["groups"] as? [String] == [device.second, device.first])
                veto = true
            } else {
                precondition(change["group"] as? String == device.second)
                if action == "link" {
                    linked = change["model"] as? String
                } else {
                    precondition(change["members"] == nil)
                    hidden = action == "ignore"
                }
            }
            visibilityVersion = action
            return ["state":"ok", "group":device.second]
        }
        guard let ids = change["members"] as? [String], change["group"] as? String == device.first,
              let id = fields["id"] as? String else { throw fault("缺少出站身份") }
        if change["action"] as? String == "move" {
            precondition(change["target"] as? String == device.second && Set(ids) == Set([1,2,3].map(handle)))
            for i in 0..<3 { group[i] = device.second }
            covers = [4,8]
            precondition(change["replacement"] as? String == handle(4))
            guard let stamp = fields["at"] as? Int64, fields["base"] as? Int64 == 37,
                  let sent = fields["sentAt"] as? Int64, sent >= stamp else { throw fault("离线操作缺少原始时间或已知版本") }
            guard let receipt else { receipt = id; originalTime = stamp; throw DeviceFailure.connection }
            precondition(originalTime == stamp)
            precondition(id == receipt)
            return ["state":"ok", "group":device.second]
        }
        guard let newID = change["newGroup"] as? String, change["name"] as? String == "独立",
              Set(ids) == Set([6,7].map(handle)) else { throw fault("新组名称或成员不一致") }
        third = newID
        group[5] = newID
        group[6] = newID
        covers.insert(6)
        return ["state":"ok", "group":newID]
    }
    defer { device.response = { _ in throw fault("意外的人物请求") } }
    try exchange()
    do {
        let original = device.response
        defer { device.response = original }
        var generation = "before", requested = [String]()
        device.response = { fields in
            var reply = try original(fields)
            reply["version"] = generation
            if fields["manifest"] as? Bool == true {
                reply["rows"] = nil
                reply["stamps"] = (1...8).map { i in
                    let key = Data(SHA256.hash(data: Data(device.frame(i).utf8)).prefix(16)).base64EncodedString()
                    return [key, String(repeating: "a", count: 63) + (i == 8 && generation != "before" ? "b" : "a")]
                }
            } else {
                requested += fields["frames"] as? [String] ?? []
                guard requested == [device.frame(8)], (fields["cached"] as? [String: String])?[device.frame(8)] != nil
                else { throw fault("增量同步重复下载了未变化的画面") }
                var row = (reply["rows"] as! [PeopleDevice.JSON])[7]
                row["faces"] = nil
                reply["rows"] = [row]
            }
            return reply
        }
        let first = try directory().exchange(device: device, snapshot: snapshot, flag: flag, incremental: true, verify: {})
        guard first.frames.isEmpty, requested.isEmpty else { throw fault("同版本不应重新传输人脸特征") }
        generation = "after"
        let next = try directory().exchange(device: device, snapshot: snapshot, flag: flag, incremental: true, verify: {})
        guard next.frames == [device.frame(8)] else { throw fault("增量同步应只接收变化的归属") }
        print("PASS · 同版本直接建立基线，八张仅一张变化时只读该画面的归属，复用原特征")
    }
    let offline = try directory()
    let page = try offline.list(q: "", offset: 0, limit: 48, version: nil, flag: flag)
    let members = try offline.members(group: device.first, offset: 0, limit: 48, version: page.version, flag: flag).rows
    func selected(_ ids: [Int]) -> [String] {
        ids.map { i in members.first { $0.frame == device.frame(i) }!.id }
    }
    let change = try offline.change(.split(group: device.first, members: selected([1,2,3]),
                                           destination: .existing(device.second)), version: page.version, flag: flag)
    let result = try offline.change(.split(group: device.first, members: selected([6,7]),
                                           destination: .new(name: "独立")), version: change.version, flag: flag)
    do { try exchange(); preconditionFailure("应模拟首条回执丢失") } catch DeviceFailure.connection {}
    try exchange()
    let updated = try directory().list(q: "", offset: 0, limit: 48, version: nil, flag: flag)
    precondition(updated.rows.map(\.count) == [4,2,2] && result.group == third)
    precondition(updated.rows.first { $0.id == device.first }?.cover.frame == device.frame(4))
    precondition(updated.rows.first { $0.id == device.second }?.cover.frame == device.frame(8))
    print("PASS · 配对图库离线迁移三张再拆两张，丢回执重连后保留成员、封面和新组身份")
    let edits = try directory()
    let denied = try edits.change(.deny(groups: [device.second, device.first]), version: updated.version, flag: flag)
    let assigned = try edits.change(.link(group: device.second, profile: .new("蓝")), version: denied.version, flag: flag)
    let profile = try Ratings(library.url).profiles().first { $0.profile?.cn == "蓝" }!
    _ = try edits.change(.visibility(group: device.second, members: nil, ignored: true), version: assigned.version, flag: flag)
    try exchange()
    let paired = try directory()
    let hiddenPage = try paired.ignored(q: "", offset: 0, limit: 48, version: nil, flag: flag)
    guard veto, hidden, linked == profile.id.uuidString.lowercased(), hiddenPage.rows.map(\.id) == [device.second],
          hiddenPage.rows[0].profile == profile.id else { throw fault("离线人工约束没有随组同步") }
    let hiddenSearch = try paired.search(groups: [device.second], mode: .all, version: hiddenPage.version, flag: flag)
    precondition(hiddenSearch.cacheIDs.isEmpty)
    _ = try paired.change(.visibility(group: device.second, members: nil, ignored: false), version: hiddenPage.version, flag: flag)
    try exchange()
    let restored = try directory()
    let wall = try restored.list(q: "", offset: 0, limit: 48, version: nil, flag: flag)
    let ranked = try restored.similar(group: device.second, q: "", offset: 0, limit: 48, version: wall.version, flag: flag)
    let restoredFaces = try restored.members(group: device.second, offset: 0, limit: 48, version: wall.version, flag: flag)
    precondition(!hidden && ranked.rows.map(\.id) == [third!] && restoredFaces.total == 4)
    precondition(restoredFaces.rows.allSatisfy { $0.candidate == profile.id })
    print("PASS · 配对图库重开同步否决、忽略、恢复和模特关联，默认搜索及推荐遵守人工记录")

    // The first shared rendering has a stamped local twin. Keep the
    // inspected NAS copy until the mount disappears.
    let viewer = Browser(try Ratings(library.url))
    viewer.root = device.root
    viewer.sharedCheckpoint = snapshot.state
    viewer.online = true
    viewer.unified = true
    viewer.firstOpen = false
    viewer.library = library.photos
    viewer.recount()
    viewer.rebuild()
    viewer.search()
    let editor = viewer.searchSession!
    editor.people.start()
    settle(editor.people)
    guard let target = editor.people.groups.first(where: { $0.id == device.second }) else {
        throw fault("配对图库缺少已同步组 · " + editor.people.issue)
    }
    editor.people.toggle(target)
    editor.parse(applyNow: true)
    settle(editor.people)
    guard viewer.list.count == 4, let remoteIndex = viewer.list.firstIndex(where: { $0.sharedRevision == 1 }) else {
        throw fault("应命中来自目标组的四张照片 · " + editor.people.issue)
    }
    viewer.select(remoteIndex)
    viewer.checkedPhotos = [viewer.current!.cacheID]
    viewer.zoom = true
    viewer.offset = NSPoint(x: 4, y: 5)
    func waitUntilReady() {
        let deadline = Date().addingTimeInterval(5)
        while viewer.searching && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }
    viewer.mac.photos = [local]
    viewer.db.present = [local.id]
    let sections = Dictionary(grouping: library.photos, by: \.date)
    viewer.showSharedInventory(snapshot.state, photos: library.photos, groups: sections)
    waitUntilReady()
    viewer.sourceUnavailable("SMB 断开")
    waitUntilReady()
    guard viewer.current?.id == local.id, viewer.checkedPhotos == [local.cacheID],
          viewer.zoom, viewer.offset == NSPoint(x: 4, y: 5), viewer.offlineCount == 3 else {
        throw fault("人物搜索断开原片应切换到同画面副本并保留勾选与位置，实际 \(viewer.current?.main ?? "-")")
    }
    viewer.search()
    editor.people.start()
    settle(editor.people)
    editor.people.toggle(editor.people.groups.first { $0.id == device.first }!)
    var counts = [Int]()
    let visible = editor.people.$groups.dropFirst().sink { counts.append($0.count) }
    defer { visible.cancel() }
    viewer.sharedSync = StopFlag()
    guard viewer.list.count == 4 else { throw fault("核对开始时应保持已验证的人物命中") }
    group[4] = device.second
    visibilityVersion = "received"
    let store = try SharedLibrary(library.url)
    viewer.pairedSync = viewer.sharedSync
    try viewer.exchangeFaces(store, device: device, snapshot: snapshot, policy: store.protection()!, flag: viewer.pairedSync!)
    viewer.pairedSync = nil
    viewer.sharedSync = nil
    viewer.sharedSourceConnected()
    viewer.showSharedInventory(snapshot.state, photos: library.photos, groups: sections)
    waitUntilReady()
    guard viewer.current?.id == local.id, viewer.list.count == 5, viewer.checkedPhotos == [local.cacheID],
          viewer.zoom, viewer.offset == NSPoint(x: 4, y: 5) else {
        throw fault("重连应新增一个人物命中且不扩大已有勾选 · " + viewer.searchSummary)
    }
    let deadline = Date().addingTimeInterval(4)
    while editor.people.groups.first(where: { $0.id == device.second })?.count != 5 && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    guard counts == [3], editor.people.selection.groups.count == 2, viewer.peopleFilter?.selection.groups.count == 1 else {
        throw fault("重连交换应保持找人草稿和候选项，原地变更目标组 · \(counts)")
    }
    print("PASS · 配对人物检索按同画面切换可用副本，重连增加命中且保留勾选与位置")
    let legacy = Browser(try Ratings(library.url))
    legacy.root = device.root
    legacy.ratingPeer = { device }
    legacy.unified = true
    legacy.firstOpen = false
    legacy.showSharedInventory(snapshot.state, photos: library.photos, groups: sections)
    legacy.search()
    let choices = legacy.searchSession!.people
    choices.start()
    settle(choices)
    guard let picked = choices.groups.last else { throw fault("旧 NAS 首次载入失败 · " + choices.issue) }
    choices.toggle(picked)
    visibilityVersion = "legacy-change"
    sourceName = "旧版改名"
    legacy.pairedSync = StopFlag()
    try legacy.exchangeFaces(store, device: device, snapshot: snapshot, policy: store.protection()!, flag: legacy.pairedSync!)
    legacy.pairedSync = nil
    let limit = Date().addingTimeInterval(3)
    while choices.groups.last?.name != sourceName && Date() < limit {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    guard choices.selection.groups.first?.name == sourceName, legacy.peopleFilter == nil else {
        throw fault("没有版本回执的 NAS 应通过自动人脸交换通知尚未提交的找人草稿")
    }
    print("PASS · 旧 NAS 通过自动人脸交换更新尚未提交的找人草稿")
    try checkLiveDirectory(device, library: library, state: snapshot.state)
}

private func checkLiveDirectory(_ device: PeopleDevice, library: PeopleLibrary, state: LibraryCheckpoint) throws {
    let view = Browser(try Ratings(library.url))
    view.root = state.root
    view.ratingPeer = { device }
    view.library = library.photos
    view.unified = true
    view.recount()
    view.rebuild()
    let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    var version = "online1", reject = false, listings = 0, disconnect = false
    let submitted = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    var searches = 0
    device.response = { [unowned device] fields in
        switch fields["action"] as? String {
        case "list":
            listings += 1
            if disconnect { disconnect = false; throw DeviceFailure.connection }
            if listings == 1 { return ["state":"inventory"] }
            return ["state":"ok", "version":version, "total":1, "groups":[device.group(1)]]
        case "references":
            return ["state":"ok", "version":version, "groups":[["id":device.first, "name":"同场"]]]
        case "search":
            searches += 1
            if searches == 1 {
                submitted.signal()
                guard release.wait(timeout: .now() + 4) == .success else { throw fault("等待清单更新超时") }
            }
            if reject { return ["state":"changed"] }
            if fields["version"] as? String != version { return ["state":"stale"] }
            return ["state":"ok", "version":version, "total":1, "matches":[device.member(1)]]
        default: throw fault("只读人物检索不应发出其他操作")
        }
    }
    view.sharedSync = StopFlag()
    view.search()
    let draft = view.searchSession!.people
    draft.start()
    view.sharedCheckpoint = state
    view.sharedSync = nil
    settle(draft)
    guard listings == 2, draft.source == .nas, draft.groups.map(\.name) == ["同场"] else {
        throw fault("启动时应等待配对完成，优先显示 NAS 当前分组 · " + draft.issue)
    }
    draft.reload()
    settle(draft)
    guard listings == 3, draft.groups.count == 1, draft.issue.isEmpty else {
        throw fault("用户主动刷新应重新读取人物列表")
    }
    draft.toggle(draft.groups[0])
    var results = [PeopleFilter]()
    func submit() { draft.resolve { if let filter = $0 { results.append(filter) } } }
    submit()
    guard submitted.wait(timeout: .now() + 3) == .success else { throw fault("未提交 NAS 人物查询") }
    view.sharedSync = StopFlag()
    release.signal()
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    guard results.isEmpty, draft.groups.count == 1, draft.issue.isEmpty else {
        throw fault("提交途中核对应保留列表、暂缓交付 · \(draft.groups.count) 组 · " + draft.issue)
    }
    view.sharedSync = nil
    settle(draft)
    guard results.count == 1, results.first?.matches?.represented == 1, searches == 1, listings == 3 else {
        throw fault("核对通过后应只交付一次，无需重读列表或重复搜索 · " + draft.issue)
    }
    view.sharedSync = StopFlag()
    submit()
    guard results.count == 1, searches == 1, draft.issue.isEmpty else { throw fault("核对期间提交应静默等待") }
    view.sharedSync = nil
    view.sharedSync = nil
    settle(draft)
    guard results.count == 2, searches == 2, listings == 3 else { throw fault("等待中的提交应自动继续一次") }
    version = "online2"
    var empty = false
    let visible = draft.$groups.sink { if $0.isEmpty { empty = true } }
    defer { visible.cancel() }
    submit()
    settle(draft)
    guard !empty, results.count == 3, results.last?.version == version, searches == 4 else {
        throw fault("分组更新后仅重试一次只读检索 · " + draft.issue)
    }
    reject = true
    submit()
    settle(draft)
    guard results.count == 3, searches == 5, !draft.issue.isEmpty, draft.blocked else {
        throw fault("权限失效不得重试或显示本机替代结果")
    }
    print("PASS · 已有离线索引优先查在线人物，轮询后重验提交，目录过期仅重试读，授权变化拒绝")
    let (managerView, host) = try device.browser(library, state: state)
    defer { host.contentView = nil }
    let sync = StopFlag()
    managerView.pairedSync = sync
    managerView.sharedSync = sync
    managerView.showFaceManagement()
    let manager = managerView.workspace!.tool as! PeopleSession
    guard manager.groups.isEmpty, !manager.progress.isEmpty else { throw fault("核对前不得显示旧清单") }
    let policy = try SharedLibrary(library.url).protection()!
    managerView.publishPeopleInventory(SharedSnapshot(state: state, photos: library.photos), policy: policy, flag: sync)
    settle(manager)
    guard manager.groups.count == 1 else { throw fault("同步期间应能读取在线分组 " + manager.issue) }
    manager.reload()
    guard manager.groups.count == 1 else { throw fault("刷新不应清空现有头像墙") }
    settle(manager)
    guard manager.groups.count == 1, manager.issue.isEmpty, managerView.sharedSync === sync else {
        throw fault("刷新不应等待离线索引下载或中断同步 " + manager.issue)
    }
    managerView.pairedSync = nil
    managerView.sharedSync = nil
    let start = listings
    disconnect = true
    manager.reload()
    settle(manager)
    guard manager.groups.count == 1, manager.source == .nas else { throw fault("掉线清空了人物墙") }
    let limit = Date().addingTimeInterval(4)
    while listings < start + 2 && Date() < limit {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    settle(manager)
    guard listings == start + 2, manager.issue.isEmpty, manager.groups.count == 1 else {
        throw fault("掉线后没有自动恢复人物墙")
    }
    print("PASS · 短暂断网保留已显示分组，自动恢复只读列表")
    print("PASS · 完整清单核对后，后台下载人脸特征期间可直接浏览并刷新在线分组")
    let (searchView, searchHost) = try device.browser(library, state: state)
    defer { searchHost.contentView = nil }
    let download = StopFlag()
    searchView.pairedSync = download
    searchView.sharedSync = download
    searchView.search()
    let search = searchView.searchSession!.people
    search.start()
    guard search.groups.isEmpty else { throw fault("核对前搜索不能使用旧清单") }
    searchView.publishPeopleInventory(SharedSnapshot(state: state, photos: library.photos), policy: policy, flag: download)
    settle(search)
    guard search.groups.count == 1, search.issue.isEmpty, searchView.sharedSync === download else {
        throw fault("已核对清单后搜索不应继续等离线索引 · " + search.issue)
    }
    search.reload()
    guard search.groups.count == 1 else { throw fault("搜索刷新期间不应清空可用人物") }
    settle(search)
    reject = false
    search.toggle(search.groups[0])
    var delivered: PeopleFilter?
    search.resolve { delivered = $0 }
    settle(search)
    guard delivered?.matches?.represented == 1, searchView.sharedSync === download else {
        throw fault("搜索提交也应使用在线人物，不等离线索引 · " + search.issue)
    }
    searchView.pairedSync = nil
    searchView.sharedSync = nil
    print("PASS · 搜索使用已核验的在线人物清单，刷新保留已有头像，不等待离线特征下载")
}

private func checkSearchRequests(_ device: PeopleDevice, url: URL, state: LibraryCheckpoint, photos: [Shot]) throws {
    let view = Browser(try Ratings(url))
    view.root = state.root
    view.ratingPeer = { device }
    view.sharedCheckpoint = state
    view.library = photos
    view.unified = true
    view.recount()
    view.rebuild()
    let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    let received = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    device.response = { [unowned device] fields in
        if fields["action"] as? String == "list" {
            return ["state": "ok", "version": "v1", "total": 1, "groups": [device.group(1)]]
        }
        guard fields["action"] as? String == "search", fields["groups"] as? [String] == [device.first]
        else { throw fault("提交的分组有误") }
        received.signal()
        guard release.wait(timeout: .now() + 4) == .success else { throw fault("未释放测试请求") }
        return ["state": "ok", "version": "v1", "total": 1, "matches": [device.member(1)]]
    }
    view.search()
    let draft = view.searchSession!
    draft.people.start()
    view.sharedCheckpoint?.revoked = true
    guard !draft.people.issue.isEmpty, draft.people.groups.isEmpty, !draft.people.busy else {
        throw fault("清单游标不变时，撤销授权也应中止人物请求")
    }
    view.sharedCheckpoint = state
    draft.people.reload()
    view.stopBackgroundAnalysis()
    settle(draft.people)
    guard let group = draft.people.groups.first else { throw fault(draft.people.issue) }
    draft.people.toggle(group)
    var ongoing: PeopleFilter?
    draft.people.resolve { ongoing = $0 }
    guard received.wait(timeout: .now() + 3) == .success else { throw fault("未提交人物查询") }
    view.stopBackgroundAnalysis()
    release.signal()
    settle(draft.people)
    guard ongoing?.matches?.represented == 1, draft.people.issue.isEmpty, !draft.people.blocked else {
        throw fault("历史补齐引发的分析重排不应使人物分组和查询失效")
    }
    print("PASS · 人物列表和查询可跨越后台原片接收触发的语义分析重排")
    view.searchField.stringValue = "未提交"
    draft.minimumStars = 3
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    guard received.wait(timeout: .now()) == .timedOut, view.list.count == 81,
          view.accessibilityLabel()!.contains("人物 同场") else { throw fault("编辑人物、文字和星级时不检索") }
    draft.minimumStars = 0
    view.searchField.stringValue = ""
    draft.parse(applyNow: true)
    guard received.wait(timeout: .now() + 3) == .success else { throw fault("提交人物未检索") }
    draft.clear()
    draft.draft.rows.append(.init(.filename("81.jpg")))
    draft.parse(applyNow: true)
    release.signal()
    settle(draft.people)
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    guard view.list.map(\.main) == ["81.jpg"] else { throw fault("晚到的人物请求覆盖了新条件") }
    view.search()
    draft.clear()
    draft.people.toggle(group)
    draft.parse(applyNow: true)
    guard received.wait(timeout: .now() + 3) == .success else { throw fault("再次提交人物未检索") }
    let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
        isARepeat: false, keyCode: 53)!
    window.firstResponder?.interpretKeyEvents([esc])
    release.signal()
    settle(draft.people)
    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
    guard view.list.count == 81, view.query.isEmpty else { throw fault("Esc 后晚到的请求改变了已恢复的图库") }
    print("PASS · 配对图库的搜索草稿不发请求，迟到的人物请求不覆盖新条件和 Esc 后的图库")

    var version = "before"
    device.response = { [unowned device] fields in
        let action = fields["action"] as? String
        let ids = [device.first, device.second]
        if action == "list" {
            let rows = version == "before" ? [device.group(1), device.group(2)] : [device.group(1)]
            let limit = fields["limit"] as! Int
            return ["state":"ok", "version":version, "total":rows.count, "groups":Array(rows.prefix(limit))]
        }
        guard fields["groups"] as? [String] == ids else { throw fault("相册应保留原有两个人物引用") }
        if action == "references" {
            let row = ["id":device.first, "name":"新名称"]
            return ["state":"ok", "version":version, "groups":[row, row]]
        }
        return ["state":"ok", "version":version, "matches":[device.member(1)], "total":1]
    }
    view.search()
    let form = view.searchSession!
    form.people.start()
    settle(form.people)
    form.people.groups.forEach(form.people.toggle)
    form.parse(applyNow: true)
    settle(form.people)
    view.showSavedViews()
    guard let albums = view.albums, var saved = albums.current else { throw fault("无法保存 NAS 人物相册") }
    saved.name = "NAS 人物"
    saved.photo = nil
    try albums.store(saved, sharePoseTerms: false)
    version = "after"
    view.showSavedViews()
    view.albums!.choose(view.albums!.saved.first { $0.name == "NAS 人物" }!)
    let deadline = Date().addingTimeInterval(5)
    while view.searching && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    guard view.list.isEmpty, view.searchSummary.contains("同框"), view.searchSummary.contains("修正") else {
        throw fault("未下载人脸索引时也应识别 NAS 合并后的同框折叠 · " + view.searchSummary)
    }
    print("PASS · 首次人脸索引同步前，NAS 同框相册重开检查组引用")
}
#endif
