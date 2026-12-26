import AppKit
import ImageIO
import SQLite3

func checkSemanticPhotoSets(_ base: URL) throws {
    _ = NSApplication.shared
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let access = AnalysisAccess(folders: [])
    let person = try db.saveProfile(ModelProfile(cn: "拍摄对象甲"))
    let other = try db.saveProfile(ModelProfile(cn: "拍摄对象乙"))

    func subject(_ name: String, _ model: PeopleEdit, look: String = "造型一",
                 session: String = "场次甲", folder: String? = nil, time: String? = "2025:10:06 12:00:01") throws -> Shot {
        let proof = PhotoEvidence(digest: name, stamp: nil, changeSeconds: -1, changeNanos: -1,
                                  capture: Capture(captured: time))
        let path = folder.map { base.path + "/" + $0 } ?? base.path
        let shot = Shot(folder: path, stem: name, files: [name+".jpg"], raw: nil, jpg: name+".jpg",
                        id: path+"/"+name, format: "JPG", date: "20251006", evidence: proof, sharedRevision: 1)
        try db.index([shot], receipts: [:])
        _ = try db.savePerson(.init(frame: db.annotationFrame(shot)!, box: [0,0,1,1], role: .primary,
                                    model: model.id.uuidString, look: look, session: session), on: shot)
        return shot
    }

    func browse(_ photos: [Shot], matching search: PhotoSearch = PhotoSearch(), local: [Shot] = [],
                excluded: Set<String> = [], root: String? = nil, startup: String? = nil) throws -> [SemanticPhotoSet] {
        let browser = try Browser(Ratings(db.url))
        browser.root = root ?? base.path
        browser.mac.photos = local
        browser.localAIExcluded = excluded
        browser.library = photos
        browser.recount()
        browser.applySearch(search)
        let deadline = Date().addingTimeInterval(3)
        while browser.searching && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        let start = ProcessInfo.processInfo.systemUptime
        browser.showPhotoSets()
        guard let session = browser.workspace?.tool as? PhotoSetSession else { throw fault("套图未打开") }
        defer { session.leave() }
        while session.groups == nil && session.issue.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
        }
        guard let groups = session.catalog?.groups else { throw fault("套图未加载 · " + session.issue) }
        if let startup {
            let duration = (ProcessInfo.processInfo.systemUptime - start) * 1_000
            print(String(format: "套图 · %@ · %d 张 · 首屏可操作 %.1f ms", startup, photos.count, duration))
        }
        guard !browser.semantic.computing, browser.semanticTask == nil else { throw fault("浏览套图不得触发模型任务") }
        return groups
    }

    let a = try subject("a", person)
    let b = try subject("b", person)
    let c = try subject("c", other)
    let d = try subject("d", person, look: "造型二")
    let e = try subject("e", person, session: "场次乙", folder: "公园", time: "2025:10:06 23:59:59")
    try db.mark(a, "tag:背景：棚拍", true)
    try db.mark(e, "tag:背景：湖畔", true)
    let ranked = [b, c, a, d, e]
    let sets = try browse(ranked)
    guard sets.count == 3, sets.contains(where: { Set($0.photos.map(\.stem)) == ["a","b","e"] }),
          try db.people(on: e).first?.person?.session == "场次乙"
    else { throw fault("同日同人同装跨场次归回，保留原场次，异人或换装另成套") }

    let limitedSearch = try browse(ranked.reversed(), matching: PhotoSearch(include: [.filename("e.jpg")]))
    guard limitedSearch.count == 1,
          limitedSearch[0].photos.map(\.stem) == ["a", "b", "e"],
          limitedSearch[0].id == sets.first(where: { $0.photos.count == 3 })?.id else {
        throw fault("重新打开后搜索只命中一张，仍展示同一套图的全部成员和稳定标识")
    }

    let otherLibrary = try browse([a, b], root: base.path + "/另一图库")
    guard let id = otherLibrary.first?.id, !sets.contains(where: { $0.id == id }) else {
        throw fault("切换图库不能共用套图标识")
    }

    let midnight = try subject("night", person, session: "场次乙", time: "2025:10:07 00:00:00")
    let unknown = try subject("unknown", person, time: nil)
    let noLook = try subject("uncertain", person, look: "")
    let days = try browse([e, midnight, unknown, noLook])
    guard days.map(\.day) == ["2025-10-07", "2025-10-06", "2025-10-06", nil],
          days.filter(\.isPending).flatMap(\.photos).map(\.stem) == ["uncertain", "unknown"],
          days.filter({ !$0.isPending }).flatMap(\.photos).map(\.stem) == ["night", "e"] else {
        throw fault("跨午夜按相机当地日期分套，缺失日期单列，服装不明待整理")
    }

    let hidden = Shot(folder: base.path+"/private", stem: a.stem, files: a.files, raw: nil, jpg: a.jpg,
                  id: base.path+"/private/a", format: a.format, date: a.date,
                  evidence: a.evidence, sharedRevision: a.sharedRevision)
    let combined = try browse([hidden, b], local: [a])
    guard combined.count == 1, combined[0].photos.map(\.id) == [a.id, b.id] else {
        throw fault("已核验的同身份 Mac 与 NAS 副本只能出现一次，优先浏览本机副本")
    }
    var limited = AnalysisAccess(folders: [], browseOnly: [hidden.id])
    limited.deleted = [c.id: [c.frameVersion!: 1]]
    let visible = try db.semanticPhotoSets([hidden, b, b, c, a], access: limited)
    guard visible.count == 1, visible[0].photos.map(\.id) == [a.id, b.id]
    else { throw fault("排除与已删除副本不得占封面或进入展开结果，重复路径只保留一次") }

    guard try browse([a, e], excluded: [base.path]).first?.photos.map(\.stem) == ["a", "e"] else {
        throw fault("AI 排除不影响浏览及人工标注归属")
    }

    let stopped = StopFlag()
    stopped.stop()
    guard (try? db.semanticPhotoSets([], access: access, flag: stopped)) == nil,
          (try? db.semanticPhotoSets([b], access: AnalysisAccess(folders: [], token: "stale"))) == nil
    else { throw fault("取消或授权已变化时不得发布套图") }

    // No confirmed person. Compare cached clear faces against a fixed anchor in capture order.
    // a→b and b→c are similar but a→c is not. The middle photo must not bridge two people.
    let index = try SemanticIndex(directory: base)
    func cached(_ id: Int, _ direction: [Float]?, minute: Int = 0) throws -> Shot {
        let name = "frame-\(id).jpg"
        let bits = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                             space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bits.setFillColor(gray: CGFloat(id) / 10, alpha: 1)
        bits.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let out = CGImageDestinationCreateWithURL(base.appendingPathComponent(name) as CFURL,
                                                  "public.jpeg" as CFString, 1, nil)!
        let stamp = String(format: "2025:10:06 15:%02d:%02d", minute, id)
        CGImageDestinationAddImage(out, bits.makeImage()!, [kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: stamp
        ]] as CFDictionary)
        precondition(CGImageDestinationFinalize(out))
        let shot = assemble([["", name]], root: base.path)[0].identified(nil)
        try db.index([shot], receipts: [:])
        if let direction {
            var vector = [Float](repeating: 0, count: 512)
            vector[0] = direction[0]; vector[1] = direction[1]
            let face = FaceDetection(box: [0.1,0.1,0.8,0.8], eyes: [[0.2,0.2],[0.6,0.2]],
                                     confidence: 0.98, vector: vector)
            try index.analyzeFaces(shot, access: access, detect: { _ in [face] }, authorized: { true })
        }
        return shot
    }
    let first = try cached(1,[1,0]), mid = try cached(2,[0.8,0.6]), last = try cached(3,[0,1])
    let missing = try cached(4,nil), later = try cached(5,[1,0],minute: 32)
    func scene(_ components: [Float]) -> SemanticVector {
        var bytes = components.withUnsafeBytes { Data($0) }
        bytes.append(Data(count: SemanticEncoder.bytes - bytes.count))
        return SemanticVector(profile: .gemma560, bytes: bytes)
    }
    // No people or outfit edits. A returns after B's turn. The other person's
    // whole-frame vectors even match A's studio pictures exactly.
    let studio = [first, try cached(8, [1,0])]
    let garden = try [cached(9, [1,0], minute: 9), cached(10, [1,0], minute: 9)]
    let guest = try [cached(11, [0,1], minute: 12), cached(12, [0,1], minute: 12), cached(13, [0,1], minute: 12)]
    let back = [later, try cached(14, [1,0], minute: 32)]
    let white = try [cached(15, [1,0], minute: 40), cached(16, [1,0], minute: 40), cached(17, [1,0], minute: 40)]
    let red = studio + garden + back
    let shoot = red + guest + white
    var views = [String: SemanticVector]()
    for shot in studio + guest + back { views[shot.frameVersion!] = scene([1,0,0]) }
    for shot in garden { views[shot.frameVersion!] = scene([0.9, sqrt(0.19), 0]) }
    for shot in white { views[shot.frameVersion!] = scene([0,0,1]) }
    try seedOldFrames(base, images: views)
    let suggestions = try browse(shoot.reversed())
    guard suggestions.filter({ !$0.isPending }).map({ $0.photos.map(\.id) }) ==
          [red, guest, white].map({ $0.map(\.id) }), try db.people(on: back[0]).isEmpty else {
        throw fault("仅凭已有人脸和整图索引，换景后红裙归回，穿插的乙与甲换白裙各自成套，不写入人物确认")
    }

    // The earliest clear face is a plausible match to both subjects. It
    // must not become an anchor capable of joining the two sets.
    let rival = try cached(0, [sqrt(0.5), sqrt(0.5)])
    try seedOldFrames(base, images: [rival.frameVersion!: scene([1,0,0])])
    let competing = try browse([rival] + shoot)
    guard competing.filter(\.isPending).flatMap(\.photos).map(\.id) == [rival.id],
          competing.filter({ !$0.isPending }).map({ $0.photos.map(\.id) }) ==
            [red, guest, white].map({ $0.map(\.id) }) else {
        throw fault("最早的清晰人脸同时接近甲乙，须待整理，不得作为中间人脸串联不同主体")
    }

    let noHat = try cached(18, [1,0], minute: 8)
    let noCoat = try cached(19, [1,0], minute: 8)
    try seedOldFrames(base, images: [noHat.frameVersion!: scene([0.83, sqrt(1 - 0.83 * 0.83), 0]),
                                     noCoat.frameVersion!: scene([0.92, sqrt(1 - 0.92 * 0.92), 0])])
    let changes = try browse(studio + [noHat, noCoat] + back)
    guard changes.count == 1, !changes[0].isPending,
          changes[0].photos.map(\.id) == (studio + [noHat, noCoat] + back).map(\.id),
          let typical = changes[0].evidence[first.cacheID], let edge = changes[0].evidence[noHat.cacheID],
          typical.basis == .direct, typical.quality > 0, typical.representativeness > edge.representativeness else {
        throw fault("同段内摘帽、脱外搭不凭单张画面变化拆套，保留主体清晰度和在整套中的代表性")
    }
    func pair(_ directory: String, raw: Data, jpg: Shot) throws -> Shot {
        let folder = base.appendingPathComponent(directory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try raw.write(to: folder.appendingPathComponent("pair.ARW"))
        try Data(contentsOf: file(jpg.path(jpg.main))).write(to: folder.appendingPathComponent("pair.JPG"))
        let shot = assemble([["", "pair.ARW", "pair.JPG"]], root: folder.path)[0].identified(nil)
        try db.index([shot], receipts: [:])
        return shot
    }
    let raw = try Data(contentsOf: file(first.path(first.main)))
    let local = try pair("mac", raw: raw, jpg: last)
    _ = try db.savePerson(.init(frame: db.annotationFrame(local)!, box: [0,0,1,1], role: .primary,
                                model: person.id.uuidString, look: "红裙"), on: local)
    try db.mark(local, "album:样片", true)
    try db.mark(local, "album:精选", true)
    let archive = try pair("nas", raw: raw, jpg: last)
    let localSets = try browse([local])
    let archivedSets = try browse([archive])
    guard localSets.first?.id == archivedSets.first?.id, archivedSets.first?.isPending == false,
          archivedSets.first?.photos.first?.capture?.captured == "2025:10:06 15:00:01",
          try browse([archive], local: [local]).flatMap(\.photos).count == 1 else {
        throw fault("配对按 RAW 拍摄时间计一张，移至已核验副本后仍在同一套")
    }
    let replaced = try pair("mac", raw: raw, jpg: mid)
    let replacedSets = try browse([replaced])
    guard replacedSets.first?.isPending == true, db.collections(replaced) == ["album:样片", "album:精选"] else {
        throw fault("只换配对 JPG 保留照片身份及相册，旧画面标注不能沿用")
    }
    _ = try db.savePerson(.init(frame: db.annotationFrame(replaced)!, box: [0,0,1,1], role: .primary,
                                model: other.id.uuidString, look: "红裙"), on: replaced)
    let disputed = try browse([archive], local: [replaced])
    guard disputed.count == 1, disputed.first?.isPending == true, disputed.first?.photos.count == 1 else {
        throw fault("同一身份两份副本的当前画面标注明确冲突，应只出现一次且待整理")
    }
    let newPhoto = try pair("mac", raw: Data("changed".utf8), jpg: mid)
    let changed = try browse([newPhoto])
    guard changed.first?.isPending == true, changed.first?.day == "2025-10-06",
          db.collections(newPhoto).isEmpty else {
        throw fault("同名换图不继承旧归属或普通相册，RAW 无时间时用 JPG 补缺")
    }
    let tentative = try browse([mid, last, missing, first, later])
    guard tentative.flatMap(\.photos).count == 5,
          tentative.filter(\.isPending).flatMap(\.photos).contains(where: { $0.id == missing.id }),
          !tentative.contains(where: { group in
              let ids = Set(group.photos.map(\.id))
              return !group.isPending && ids.contains(first.id) && ids.contains(last.id)
          })
    else { throw fault("缺少证据应待整理，不能由中间帧串联异人") }

    func mark(_ photo: Shot, _ hair: String, _ clothing: [String]) throws {
        let edit = try db.people(on: photo).first!
        var p = edit.person!
        p.colors = ManualColors(subject: edit.id, hair: [hair], clothing: clothing, iris: [])
        _ = try db.savePerson(p, on: photo, replacing: edit)
    }
    let f = try subject("f", person, look: ""), g = try subject("g", person, look: "蓝衣")
    try mark(a, "银色", ["白","黑"])
    try mark(b, "银", ["黑","白色"])
    try mark(f, "红", ["白","黑"])
    try mark(g, "银", ["蓝"])
    let colored = try browse([b, f, a, g])
    guard colored.filter({ !$0.isPending }).map({ $0.photos.map(\.stem) }) == [["a","b"],["g"]],
          colored.filter(\.isPending).flatMap(\.photos).map(\.stem) == ["f"]
    else { throw fault("颜色顺序和颜色后缀不影响归组，同色不能证明同一主服装") }

    // Simulate a pending revision made for another service, awaiting review.
    let unowned = try db.people(on: a).first!
    try db.peopleSQL("UPDATE people_owner SET service=? WHERE version=?", ["foreign", unowned.version.uuidString])
    guard try db.peopleNeedsReview(unowned),
          try browse([b,a]).filter(\.isPending).flatMap(\.photos).map(\.id) == [a.id] else {
        throw fault("待核对人物记录不能作为同人证据")
    }

    let h = try subject("h", other)
    try db.mark(c, "tag:背景：棚拍", true)
    try db.mark(h, "tag:背景：湖畔", true)
    try db.mark(mid, "tag:背景：湖畔", true)
    guard try browse([c,h,mid,first]).contains(where: { $0.photos.map(\.stem) == ["c","h"] && !$0.isPending })
    else { throw fault("同人同装换景仍归回") }

    let copy = Shot(folder: base.path+"/copy", stem: missing.stem, files: missing.files,
                    raw: nil, jpg: missing.jpg, id: base.path+"/copy/"+missing.stem,
                    format: missing.format, date: missing.date, evidence: missing.evidence)
    guard try browse([missing,copy]).flatMap(\.photos).count == 1 else { throw fault("同身份多份副本只计一次") }
    try db.identities.record(PhotoCorrection(date: Date(), copy: PhotoCopy(copy)!, action: .split("independent")))
    guard try browse([missing,copy]).flatMap(\.photos).count == 2
    else { throw fault("手动拆分的副本不能按相同摘要并回原身份") }

    var remote = try cached(6,[1,0])
    let old = remote.evidence!
    remote.evidence = PhotoEvidence(digest: old.digest, stamp: nil, changeSeconds: -1, changeNanos: -1,
                                    capture: old.capture)
    remote.sharedRevision = 1
    guard try browse([first,remote]).filter(\.isPending).flatMap(\.photos).contains(where: { $0.id == remote.id }) else {
        throw fault("仅有清单摘要时不得因分组读取整张原图来核验人脸缓存")
    }

    let near = try cached(7,[1,0])
    try seedOldFrames(base, images: [near.frameVersion!: scene([1,0,0])])
    guard try browse([near,first]).first?.isPending == false else { throw fault("拆分前应有直接人脸建议") }
    let selected = try db.faceReview([near], access: access).groups[0].members
    try db.correctFaces(selected, action: .split, access: access)
    guard try !browse([near,first]).contains(where: { !$0.isPending && $0.photos.count == 2 })
    else { throw fault("人工拆分后，不能再沿相似人脸将该照片并回") }
    let two = try subject("two", person)
    let single = try subject("single", person)
    _ = try db.savePerson(.init(frame: db.annotationFrame(two)!, box: [0,0,0.4,0.7], role: .secondary,
                               model: other.id.uuidString, look: "造型一", session: "场次甲"), on: two)
    guard try browse([two,single]).filter(\.isPending).flatMap(\.photos).map(\.id) == [two.id]
    else { throw fault("多人照不能靠其中一个人物的标注与单人照合并") }

    var restricted = guest[0]
    restricted.inheritedAIExclusion = true
    _ = try index.origins([restricted])
    let blocked = try browse(guest)
    guard blocked.first(where: \.isPending)?.photos.map(\.id) == [guest[0].id],
          blocked.first(where: \.isPending)?.evidence[guest[0].cacheID]?.basis == .missing,
          blocked.first(where: { !$0.isPending })?.photos.count == 2 else {
        throw fault("索引仍记录副本继承排除时不能使用旧建议，仍可在待整理浏览")
    }
    restricted.inheritedAIExclusion = false
    _ = try index.origins([restricted])
    guard try browse(guest).first?.photos.count == 3 else { throw fault("重新核验副本后可使用已有结果") }

    let edgePerson = try cached(20, [1,0], minute: 40)
    try seedOldFrames(base, images: [edgePerson.frameVersion!: scene([0,0,1])])
    _ = try db.savePerson(.init(frame: db.annotationFrame(edgePerson)!, box: [0.85,0.85,1,1], role: .primary,
                                model: other.id.uuidString, look: "白裙"), on: edgePerson)
    let separate = try browse([edgePerson] + white)
    guard separate.map({ $0.photos.count }) == [3, 1] else {
        throw fault("标注人物框以外的人脸不能代表这个模特，不能据此把同场的甲合并到乙的白裙")
    }

    func confirm(_ shot: Shot, _ model: PeopleEdit, _ outfit: String) throws {
        _ = try db.savePerson(.init(frame: db.annotationFrame(shot)!, box: [0,0,1,1], role: .primary,
                                    model: model.id.uuidString, look: outfit), on: shot)
    }
    try confirm(studio[0], person, "红裙")
    let assisted = try browse(red + white)
    guard assisted.count == 2, assisted[0].photos.map(\.id) == red.map(\.id),
          assisted[0].evidence[first.cacheID]?.basis == .annotation,
          assisted[0].evidence[first.cacheID]?.quality ?? 0 > 0,
          assisted[0].evidence[later.cacheID]?.basis == .direct, try db.people(on: later).isEmpty else {
        throw fault("人工确认的红裙可与直接命中的红裙同套，建议不得变成人工标注")
    }

    try confirm(studio[1], other, "红裙")
    let disputedFaces = try browse(red)
    guard disputedFaces.filter({ !$0.isPending }).map({ $0.photos.map(\.id) }) == [[studio[0].id], [studio[1].id]],
          let unresolved = disputedFaces.first(where: \.isPending),
          unresolved.photos.map(\.id) == (garden + back).map(\.id),
          unresolved.evidence[later.cacheID]?.basis == .conflict else {
        throw fault("两位人工确认的不同模特人脸很接近时，不能强行把其余画面归给一方")
    }

    try confirm(back[0], person, "红色西装")
    let disputedLooks = try browse([studio[0], back[0], back[1], garden[1]])
    guard disputedLooks.filter({ !$0.isPending }).count == 2,
          disputedLooks.first(where: \.isPending)?.photos.map(\.id) == [garden[1].id, back[1].id] else {
        throw fault("同色不同款人工主服装不能互相覆盖，近似两套的画面待整理")
    }

    // The shared inventory and matching mirror are available, but there is
    // no mounted original, preview, worker or model at the shared root.
    let root = base.path + "/未挂载"
    let offline = guest.map { shot -> Shot in
        let proof = PhotoEvidence(digest: shot.evidence!.digest, stamp: nil, changeSeconds: -1, changeNanos: -1,
                                  capture: shot.capture)
        var item = Shot(folder: root, stem: shot.stem, files: shot.files, raw: nil, jpg: shot.jpg,
                        id: root + "/" + shot.stem, format: shot.format, date: shot.date, evidence: proof, sharedRevision: 1)
        item.sharedDigests = [shot.jpg!: proof.digest]
        return item
    }
    try index.remove(.semantic, sources: Set(guest.compactMap(\.frameVersion)))
    let page = ProtectionPage(epoch: 1, token: "paired", folders: [], history: [:], cleared: 0, deletions: [])
    let grant = SharedProtection(root: root, service: "nas", page: page, pending: false)
    try JSONEncoder().encode(grant).write(to: SharedLibrary(db.url).policyURL)
    try index.commitPolicy(page.token, epoch: page.epoch)
    let mirror = MirrorState(service: grant.service, root: root, profile: index.profile.remoteID,
                             policy: page.token, folders: [], cursor: "1", complete: true)
    let rows = offline.map { MirrorPage.Row(location: $0.stem, frame: $0.frameVersion, vector: scene([1,0,0]).bytes) }
    let delta = MirrorPage(token: page.token, profile: mirror.profile, reset: true, complete: true, cursor: "1", rows: rows)
    try index.apply(delta, state: mirror, replacing: nil,
                    allowed: Dictionary(uniqueKeysWithValues: offline.map { ($0.id, $0.frameVersion!) }))
    let sharedSets = try browse(offline, root: root, startup: "冷启动")
    guard sharedSets.count == 1, !sharedSets[0].isPending, sharedSets[0].photos.count == 3,
          !fm.fileExists(atPath: root) else { throw fault("离线时仍可浏览获准的共享人脸和整图建议，无需原片") }

    let reopened = try browse(offline, root: root, startup: "热启动")
    guard reopened.first?.id == sharedSets.first?.id else { throw fault("重开套图应保留同一标识") }
    try index.remove(.face, sources: [offline[0].frameVersion!])
    let cleaned = try browse(offline, root: root)
    guard cleaned.first(where: \.isPending)?.photos.map(\.id) == [offline[0].id],
          cleaned.first(where: { !$0.isPending })?.id == sharedSets.first?.id,
          cleaned.first(where: { !$0.isPending })?.photos.count == 2 else {
        throw fault("清理首张人脸结果后不能展示旧建议，其余直接命中仍在原套")
    }
}

func seedOldFrames(_ base: URL, images: [String: SemanticVector]) throws {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    let url = base.appendingPathComponent(SemanticIndex.namespace + ".sqlite")
    guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
        throw fault("无法打开旧索引样本")
    }
    for (key, vector) in images {
        let hex = vector.bytes.map { String(format: "%02x", $0) }.joined()
        let sql = "INSERT INTO image_eg2_560 VALUES('\(key)',X'\(hex)'); INSERT INTO frame_eg2_560 VALUES('\(key)','\(key)',X'00')"
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw fault("旧索引样本写入失败") }
    }
}
