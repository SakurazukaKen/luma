import CryptoKit
import Foundation
import ImageIO
import SQLite3

// Old local indexes are an input format. Inspect results only through the
// authenticated device transport and normal local queries.
func checkPublication(_ directory: URL) throws {
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let root = "/Volumes/synthetic-nas"
    let frame = Data(repeating: 7, count: 32).base64EncodedString()
    let profile = "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"
    let vector = Data(count: 3068) + Data([0, 0, 128, 63])
    func shot(_ path: String, _ name: String, digest: String) -> Shot {
        var result = assemble([["", name + ".jpg"]], root: path)[0]
        result.evidence = PhotoEvidence(digest: digest, stamp: nil, changeSeconds: 0, changeNanos: 0)
        return result
    }
    let local = shot(directory.path, "private-name", digest: frame)
    var remote = shot(root + "/album", "a", digest: frame)
    remote.sharedDigests = ["a.jpg": frame]
    remote.sharedRevision = 12
    let token = "test-policy"
    let cursor = "test-cursor"
    let index = try SemanticIndex(directory: directory, profile: .gemma560)
    try index.commitPolicy(token, epoch: 1)
    _ = try index.origins([local])
    let path = directory.appendingPathComponent("Siglip2-75de2d55-sRGB2560-v1.sqlite")
    var db: OpaquePointer?
    guard sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else { throw fault("测试库不可用") }
    defer { sqlite3_close(db) }
    let hex = vector.map { String(format: "%02x", $0) }.joined()
    let seed = """
        INSERT INTO image_eg2_560 VALUES('synthetic',X'\(hex)');
        INSERT INTO frame_eg2_560 VALUES('\(frame)','synthetic',X'00');
        CREATE TABLE image(pixel TEXT PRIMARY KEY,vector BLOB NOT NULL);
        CREATE TABLE frame(source TEXT PRIMARY KEY,pixel TEXT,info BLOB);
        INSERT INTO image VALUES('synthetic',zeroblob(3072));
        INSERT INTO frame VALUES('\(frame)','synthetic',X'00');
        """
    guard sqlite3_exec(db, seed, nil, nil, nil) == SQLITE_OK else { throw fault("缺少旧索引样本") }
    let state = LibraryCheckpoint(root: root, cursor: cursor, total: 1, complete: true, lastSync: Date(),
                                  excluded: [], aiExcluded: [], protected: true, ratingService: "paired")
    let page = ProtectionPage(epoch: 1, token: token, folders: [], history: [:], cleared: 0, deletions: [])
    let policy = SharedProtection(root: root, service: "paired", page: page, pending: false)
    let snapshot = SharedSnapshot(state: state, photos: [remote])
    let transfer = SharedResults(directory: directory, snapshot: snapshot, policy: policy, local: [local],
                                 corrections: PhotoCorrections(), exclusions: [])
    var acknowledged = false
    func device(_ operation: String, _ input: [String: Any]) throws -> [String: Any] {
        guard input["token"] as? String == token else { throw fault("策略不匹配") }
        if operation == "protection.check", input["capabilities"] as? Bool == true {
            return ["current": true, "gemmaPublish": 1, "gemmaApproved": true]
        }
        guard input["inventory"] as? String == cursor, input["profile"] as? String == profile
        else { throw fault("不同游标或其他模型不应发送") }
        if operation == "semantic.sync" {
            let result: [[String: Any]] = acknowledged ? [["location": "album/a", "frame": frame,
                                                           "vector": vector.base64EncodedString()]] : []
            return ["state": "ok", "token": token, "profile": profile, "complete": true,
                    "reset": input["cursor"] == nil, "cursor": UUID().uuidString, "rows": result]
        }
        guard operation == "semantic.publish", !acknowledged,
              Set(input.keys) == ["profile", "token", "inventory", "rows"],
              let rows = input["rows"] as? [[String: String]],
              rows == [["location": "album/a", "frame": frame, "vector": vector.base64EncodedString()]]
        else { throw fault("只应上传匹配的本机 Gemma，不得夹带路径、上传镜像或重复发送") }
        acknowledged = true
        return ["state": "ok", "profile": profile, "token": token, "accepted": 1, "skipped": 0]
    }
    let selection = SharedResultSelection(gemma: true)
    try checkMissingOnly(transfer, selection: selection, localBytes: vector)
    let first = try transfer.run(selection, service: "paired", flag: StopFlag(), check: {}, call: device)
    guard acknowledged, first.vectors.accepted == 1, try index.mirrorState()?.complete == true,
          try index.reference(local, access: policy.access(local: [])).bytes == vector,
          try SemanticIndex(directory: directory).mirrorState()?.profile == profile else { throw fault("本机与 NAS 结果应分开") }
    let next = try transfer.run(selection, service: "paired", flag: StopFlag(), check: {}, call: device)
    guard next.vectors.present == 1 else { throw fault("只应补齐 NAS 缺少的画面") }
    print("PASS · paired Gemma 768 push/pull, no Base data or local path, no redundant upload")

    acknowledged = false
    var duplicate = shot(root + "/second", "b", digest: frame)
    duplicate.sharedRevision = 13
    duplicate.sharedDigests = ["b.jpg": frame]
    for (blocked, shots) in [([directory.path], [remote]), ([remote.folder], [remote]), ([], [remote, duplicate])] {
        let request = SharedResults(directory: directory, snapshot: SharedSnapshot(state: state, photos: shots),
                                    policy: policy, local: [local], corrections: PhotoCorrections(),
                                    exclusions: Set(blocked))
        try index.dropMirror()
        let result = try request.run(selection, service: "paired", flag: StopFlag(), check: {}, call: device)
        guard result.vectors.skipped == 1, !acknowledged else { throw fault("AI 排除和歧义匹配不得上传") }
    }
    let inactive = try transfer.run(SharedResultSelection(), service: "paired", flag: StopFlag(), check: {}) { _,_ in
        throw fault("未选择同步项目时不应发请求")
    }
    let legacy = try transfer.run(selection, service: "paired", flag: StopFlag(), check: {}) { op,_ in
        guard op == "protection.check" else { throw fault("不可向旧服务发送矢量") }
        return ["current": true]
    }
    guard inactive.issues.isEmpty, !legacy.issues.isEmpty else { throw fault("应明确报告不兼容的旧版") }
    print("PASS · local and NAS AI exclusions, ambiguity, old server and no consent")

    let access = policy.access(local: [])
    let digest = Data(repeating: 23, count: 32).base64EncodedString()
    let visual = VisualVersion(source: .jpeg, preprocessing: "sRGB-2560-v1", digest: digest,
                               orientation: 1, width: 512, height: 512)
    let cache = SAMPhotoCache(directory: directory, shot: local, visual: visual, focal35: 85,
                              epoch: try index.analysisGeneration(), access: access)
    var guide = ["nose": [0.5, 0.1, 1.0]]
    for side in ["left", "right"] {
        for (i, joint) in ["Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"].enumerated() {
            guide[side + joint] = [side == "left" ? 0.6 : 0.4, 0.2 + Double(i) * 0.13, 1.0]
        }
    }
    var person = PoseDetection(joints: guide.mapValues { PosePoint(x: $0[0], y: $0[1], confidence: 0.9) }, guide: guide)
    person.face = PoseFace(confidence: 0.5, yaw: nil, pitch: nil, roll: nil, eyes: [], lips: nil)
    let vertices: [Float] = Array(repeating: [0.5, 0.5, 1], count: 18439).flatMap { $0 }
    let faces = (0..<(36874 * 3)).map { UInt16($0 % 18439) }
    let surface: [String: Any] = ["format": "mhr-lod1-v1", "width": 512, "height": 512,
        "vertices": vertices.withUnsafeBytes { Data($0).base64EncodedString() },
        "faces": faces.withUnsafeBytes { Data($0).base64EncodedString() }]
    cache.store(detections: [person], guide: guide, surface: surface) { true }
    guard cache.surface(guide: guide) != nil else { throw fault("缺少单人测试网格") }
    var published = 0
    func meshDevice(_ operation: String, _ input: [String: Any]) throws -> [String: Any] {
        if operation == "protection.check" { return ["current": true, "surfacePublish": 1, "surfaceApproved": true] }
        guard operation == "surface.publish",
              Set(input.keys) == ["token", "inventory", "location", "frame", "profile", "pose", "guide", "mesh", "focal35"],
              input["token"] as? String == token, input["inventory"] as? String == cursor,
              input["location"] as? String == "album/a", input["frame"] as? String == frame,
              input["profile"] as? String == "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4",
              input["focal35"] as? Double == 85, input["guide"] as? [String: [Double]] == guide,
              let pose = input["pose"] as? [String: Any], Set(pose.keys) == ["width", "height", "digest", "bodies"],
              pose["digest"] as? String == digest, let bodies = pose["bodies"] as? [[String: Any]], bodies.count == 1,
              Set(bodies[0].keys) == ["joints", "guide"], bodies[0]["guide"] as? [String: [Double]] == guide,
              let mesh = input["mesh"] as? NSDictionary, mesh.isEqual(to: surface),
              !String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self).contains("private-name")
        else { throw fault("只应上传本人的 v4、引导和网格，不含额外人脸或路径") }
        published += 1
        return ["state": "accepted"]
    }
    let options = SharedResultSelection(meshes: true)
    let combined = SharedResultSelection(gemma: true, meshes: true)
    for approval in [[:], ["gemmaApproved": false, "surfaceApproved": false]] {
        let denied = try transfer.run(combined, service: "paired", flag: StopFlag(), check: {}) { op,_ in
            guard op == "protection.check" else { throw fault("能力不等于模块批准，禁止交换向量和网格") }
            var reply: [String: Any] = ["current": true, "gemmaPublish": 1, "surfacePublish": 1]
            reply.merge(approval) { current, _ in current }
            return reply
        }
        guard denied.issues.count == 2 else { throw fault("应分别提示两个模块尚未获批准") }
    }
    print("PASS · protocol capabilities alone cannot authorize Gemma or mesh data")
    let result = try transfer.run(options, service: "paired", flag: StopFlag(), check: {}, call: meshDevice)
    guard published == 1, result.meshes.accepted == 1, cache.surface(guide: guide) != nil else {
        throw fault("单人网格应无需原片即可上传，并能继续本机复用")
    }
    print("PASS · cached SAM mesh, exact guided v4 payload and camera, no face metadata or photo access")

    let cachePath = directory.appendingPathComponent("SAMPhotoCache.sqlite")
    var legacyDB: OpaquePointer?
    guard sqlite3_open_v2(cachePath.path, &legacyDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
        throw fault("旧缓存样本不可用")
    }
    defer { sqlite3_close(legacyDB) }
    func bytes(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    // Restore a legacy receipt keyed by the original wire array.
    let accepted = Data(#"["paired","test-policy","/Volumes/synthetic-nas/album/a","12"]"#.utf8)
    let receipt = "UPDATE sent SET target=X'\(bytes(Data(SHA256.hash(data: accepted))))'"
    guard sqlite3_exec(legacyDB, receipt, nil, nil, nil) == SQLITE_OK else { throw fault("旧网格回执写入失败") }
    let again = try transfer.run(combined, service: "paired", flag: StopFlag(), following: true,
                                 check: {}, call: meshDevice)
    guard published == 1, again.meshes.present == 1, again.issues.count == 1, again.issues[0].contains("Gemma")
    else { throw fault("仅批准姿态时仍应识别同一副本的旧网格回执") }
    print("PASS · following sync skips a prior mesh receipt even when Gemma is disabled")

    // A 39 payload has no reversible pixel/camera descriptor. The immutable
    // key still commits to *all* of the visual evidence and the focal length.
    var q: OpaquePointer?
    guard sqlite3_prepare_v2(legacyDB, "SELECT frame FROM recognition", -1, &q, nil) == SQLITE_OK,
          sqlite3_step(q) == SQLITE_ROW else { throw fault("缺少旧识别记录") }
    let identity = Data(bytes: sqlite3_column_blob(q, 0)!, count: 32)
    sqlite3_finalize(q)
    let recognition = RTMPose.Recognition(width: 512, height: 512,
                                         bodies: [.init(joints: person.joints, guide: guide, turn: nil)])
    let bytes39 = try JSONEncoder().encode(recognition)
    let seal39 = Data(SHA256.hash(data: identity + bytes39))
    let old = "UPDATE recognition SET payload=X'\(bytes(bytes39))',seal=X'\(bytes(seal39))'"
    guard sqlite3_exec(legacyDB, old, nil, nil, nil) == SQLITE_OK else { throw fault("旧缓存样本写入失败") }
    let saved = bytes(try JSONEncoder().encode(visual))
    guard sqlite3_exec(db, "UPDATE frame_eg2_560 SET version=X'\(saved)'", nil, nil, nil) == SQLITE_OK else {
        throw fault("旧画面版本写入失败")
    }
    var restored = remote
    for equivalent in [50.0, 85.0] {
        restored.evidence?.capture = Capture(equivalent: equivalent)
        let request = SharedResults(directory: directory, snapshot: SharedSnapshot(state: state, photos: [restored]),
                                    policy: policy, local: [local], corrections: PhotoCorrections(), exclusions: [])
        let response = try request.run(options, service: "paired", flag: StopFlag(), check: {}, call: meshDevice)
        guard response.meshes.accepted == (equivalent == 85 ? 1 : 0) else { throw fault("39 版只可按完整画面与焦距恢复") }
    }
    print("PASS · 39 cache recovers exact VisualVersion from local index, rejects wrong camera")

    // A manual local comparison can verify a photo without writing the
    // rating index. Its next browse snapshot then has stamps, no digest.
    let fixture = file(local.path(local.main))
    try Data("cache-only synthetic input".utf8).write(to: fixture)
    let listed = local.browsed(nil)
    var cachedOnly = listed
    cachedOnly.evidence = local.evidence
    let verified = SAMPhotoCache(directory: directory, shot: cachedOnly, visual: visual, focal35: 85,
                                 epoch: try index.analysisGeneration(), access: access)
    verified.store(detections: [person], guide: guide, surface: surface) { true }
    for changed in [false, true] {
        if changed { try Data("replacement".utf8).write(to: fixture) }
        let current = local.browsed(nil)
        let request = SharedResults(directory: directory, snapshot: snapshot, policy: policy, local: [current],
                                    corrections: PhotoCorrections(), exclusions: [])
        let response = try request.run(options, service: "paired", flag: StopFlag(), check: {}, call: meshDevice)
        guard current.frameVersion == nil, response.meshes.accepted == (changed ? 0 : 1) else {
            throw fault("手动核验过的只读副本应按缓存摘要和原始文件状态同步，替换文件必须跳过")
        }
    }
    print("PASS · read-only copy need not be inserted into ratings, replacement never uploads")

    let ratings = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    try index.dropMirror()
    acknowledged = false
    let before = published
    try checkFirstResultUpload(ratings, root: root, local: local, token: token, cursor: cursor) { operation, payload in
        if operation == "surface.publish" { return try meshDevice(operation, payload) }
        return try device(operation, payload)
    }
    guard acknowledged, published == before + 1 else { throw fault("必须接收且仅接收两份所选结果") }
    let shared = try SharedLibrary(ratings.url)
    try shared.prepare()
    var sharedDB: OpaquePointer?
    guard sqlite3_open_v2(ratings.url.path, &sharedDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
        throw fault("共享测试库不可用")
    }
    defer { sqlite3_close(sharedDB) }
    let seedCheckpoint = "INSERT INTO shared_checkpoint VALUES(1, X'\(bytes(try JSONEncoder().encode(state)))')"
    guard sqlite3_exec(sharedDB, seedCheckpoint, nil, nil, nil) == SQLITE_OK,
          try shared.checkpoint()?.resultSelection == nil else { throw fault("旧设置不得开启上行") }
    let both = SharedResultSelection(gemma: true, meshes: true)
    let configured = try shared.configureResults(both, for: state)
    var other = state
    other.ratingService = "another-pair"
    guard configured.resultSelection == both, (try? shared.configureResults(both, for: other)) == nil,
          try shared.configureRatings(.off, for: configured).resultSelection == both,
          try shared.configureResults(nil, for: configured).resultSelection == nil else {
        throw fault("同步选项须按服务和根目录保存，不能继承或影响评分设置")
    }
    let text = result.summary(options)
    guard text.contains("网格"), text.contains("已确认 1"), text.contains("跳过 0"), text.contains("失败 0"),
          !text.contains("Gemma"), !text.contains("private-name") else {
        throw fault("进度和结果应只显示选中的模块和汇总")
    }
    print("PASS · explicit paired-library consent, independent opt-out and scoped progress")

    // The 39 cache and the read-only listing must work together, including
    // a verified primary that is not the JPEG used for analysis.
    let image = CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 2048,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    let data = NSMutableData()
    let writer = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
    let exif = [kCGImagePropertyExifFocalLenIn35mmFilm: 85]
    CGImageDestinationAddImage(writer, image, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
    precondition(CGImageDestinationFinalize(writer))
    let jpeg = data as Data, raw = Data("original".utf8)
    let names = ["", "manual.nef", "manual.jpg"]
    let rawURL = directory.appendingPathComponent(names[1])
    try raw.write(to: rawURL)
    try jpeg.write(to: directory.appendingPathComponent(names[2]))
    let manual = assemble([names], root: directory.path)[0]
    let rawHash = Data(SHA256.hash(data: raw)).base64EncodedString()
    let jpgHash = Data(SHA256.hash(data: jpeg)).base64EncodedString()
    var target = assemble([names], root: root)[0]
    target.sharedRevision = 17
    target.sharedDigests = [names[1]: rawHash, names[2]: jpgHash]
    target.evidence = PhotoEvidence(digest: rawHash, stamp: nil, changeSeconds: -1, changeNanos: -1)
    let input = try AnalysisAccess.decodeInput(name: names[2], verified: jpeg, raw: false, jpeg: true, forPhotoPose: true)!
    guard input.focal35 == 85, let source = target.frameVersion else { throw fault("缺少旧网格的合成画面") }
    var original = manual.browsed(nil)
    original.evidence = target.evidence
    original.evidence?.companions = [names[2]: PhotoEvidence(digest: jpgHash, stamp: nil, changeSeconds: -1, changeNanos: -1)]
    func oldCache(_ lens: Double) throws {
        let copy = SAMPhotoCache(directory: directory, shot: original, visual: input.version, focal35: lens,
                                 epoch: try index.analysisGeneration(), access: access)
        copy.store(detections: [person], guide: guide, surface: surface) { true }
        var row: OpaquePointer?
        guard sqlite3_prepare_v2(legacyDB, "SELECT frame FROM recognition ORDER BY rowid DESC LIMIT 1", -1, &row, nil) == SQLITE_OK,
              sqlite3_step(row) == SQLITE_ROW else { throw fault("缺少只读网格") }
        let key = Data(bytes: sqlite3_column_blob(row, 0)!, count: 32)
        sqlite3_finalize(row)
        let seal = Data(SHA256.hash(data: key + bytes39))
        let sql = "UPDATE recognition SET payload=X'\(bytes(bytes39))',seal=X'\(bytes(seal))' WHERE frame=X'\(bytes(key))'"
        guard sqlite3_exec(legacyDB, sql, nil, nil, nil) == SQLITE_OK, copy.surface(guide: guide) != nil else {
            throw fault("缺少 39 版只读网格")
        }
    }
    func verify(_ permitted: Bool, follow: Bool = false, excluded: Set<String> = [], duplicate: Bool = false) throws -> Int {
        let listed = manual.browsed(nil)
        guard listed.frameVersion == nil, PhotoCorrections().previousCopies.frameVersion(listed) == nil else {
            throw fault("只读清单不应有文件摘要或传输回执")
        }
        let current = SharedSnapshot(state: state, photos: duplicate ? [target, target] : [target])
        let request = SharedResults(directory: directory, snapshot: current, policy: policy, local: [listed],
                                    corrections: PhotoCorrections(), exclusions: excluded)
        let response = try request.run(options, service: "paired", flag: StopFlag(), following: follow,
                                       verifyLegacy: permitted, check: {}) { op, fields in
            if op == "protection.check" { return ["current": true, "surfacePublish": 1, "surfaceApproved": true] }
            guard op == "surface.publish", fields["frame"] as? String == source, fields["focal35"] as? Double == 85,
                  (fields["pose"] as? [String: Any])?["digest"] as? String == input.version.digest,
                  fields["location"] as? String == "manual" else { throw fault("旧网格必须与当前完整画面和镜头一致") }
            return ["state": "accepted"]
        }
        return response.meshes.accepted
    }
    try oldCache(50)
    guard try verify(true) == 0 else { throw fault("不可按相同画面恢复不同焦距") }
    try oldCache(85)
    let stamps = try access.poseStamps(original)
    guard access.canCachePhotoPose(original), try access.verifiedInput(original, forPhotoPose: true).matchesPhotoPose(
        original, visual: input.version, focal35: 85), try access.stillShows(original, stamps: stamps)
    else { throw fault("只读合成照片核验失败") }
    guard try verify(false) == 0, try verify(true, follow: true) == 0 else { throw fault("未授权读取旧照片") }
    guard try verify(true, excluded: [directory.path]) == 0, try verify(true, duplicate: true) == 0 else {
        throw fault("排除或歧义仍发送了旧网格")
    }
    guard try verify(true) == 1 else { throw fault("需能手动核验无回执的 39 版只读网格") }
    // A previous visual in a different local index must not bypass reading
    // this particular copy when it has no independently verified identity.
    let known = bytes(try JSONEncoder().encode(input.version))
    let candidate = "INSERT INTO frame_eg2_560 VALUES('\(source)','synthetic',X'\(known)')"
    guard sqlite3_exec(db, candidate, nil, nil, nil) == SQLITE_OK else { throw fault("无法登记旧版画面") }
    target.evidence?.capture = Capture(equivalent: 85)
    try Data("replaced".utf8).write(to: rawURL)
    guard try verify(false) == 0, try verify(true) == 0 else { throw fault("仅替换 RAW 也必须拒绝") }
    print("PASS · 39 read-only cache without receipt needs one-shot consent, exact primary, JPEG and lens")
    try checkGemmaClear(ratings, root: root, local: local)

    // The second frame was not part of the Web clear. Only this copy
    // remains and the next protection page reports a soft deletion.
    let previous = try shared.protection()!
    guard (try? index.reference(target, access: previous.access(local: []))) != nil else {
        throw fault("其他画面不应受局部清理影响")
    }
    _ = try index.origins([target])
    try checkMissedGemmaDeletion(ratings, root: root, target: target)

    let sourceCopy = shot(directory.path + "/private", "a", digest: frame)
    var blocked = shot(directory.path + "/ordinary", "a", digest: frame)
    blocked.inheritedAIExclusion = true
    let current = try shared.protection()!
    let seedNew = "INSERT OR REPLACE INTO image_eg2_560 VALUES('synthetic',X'\(hex)'); INSERT INTO frame_eg2_560 VALUES('\(frame)','synthetic',X'00');"
    guard sqlite3_exec(db, seedNew, nil, nil, nil) == SQLITE_OK else { throw fault("无法准备新向量") }
    let lifecycle = AnalysisLifecycle(directory: directory)
    let open = current.access(local: [])
    try lifecycle.reconcile([sourceCopy, blocked], access: open, scanned: [directory.path])
    guard try index.reference(sourceCopy, access: open).bytes == vector else { throw fault("合规副本应保留向量") }
    try lifecycle.reconcile([sourceCopy], access: current.access(local: [sourceCopy.folder]))
    guard (try? SemanticIndex(directory: directory).reference(sourceCopy, access: open)) == nil else {
        throw fault("最后一份合规副本排除后不得恢复离线副本的向量")
    }
}

// No encoder or original is available. The Mac holds album/a, the NAS
// holds album/b. Lose the second page and reopen the same index offline.
private func checkMissingOnly(_ transfer: SharedResults, selection: SharedResultSelection, localBytes: Data) throws {
    let state = transfer.snapshot.state
    let remote = transfer.snapshot.photos[0]
    let source = Data(repeating: 8, count: 32).base64EncodedString()
    let bytes = Data([0, 0, 128, 63]) + Data(count: 3068)
    var second = assemble([["", "b.jpg"]], root: remote.folder)[0]
    second.evidence = PhotoEvidence(digest: source, stamp: nil, changeSeconds: 0, changeNanos: 0)
    second.sharedDigests = ["b.jpg": source]
    second.sharedRevision = 13
    func duplicate(_ shot: Shot, name: String, revision: Int) -> Shot {
        var copy = assemble([["", name + ".jpg"]], root: remote.folder)[0]
        copy.evidence = shot.evidence
        copy.sharedDigests = [name + ".jpg": shot.frameVersion!]
        copy.sharedRevision = revision
        return copy
    }
    let other = duplicate(second, name: "c", revision: 14)
    let photos = [remote, second, other, duplicate(remote, name: "d", revision: 15)]
    let request = SharedResults(directory: transfer.directory, snapshot: .init(state: state, photos: photos),
                                policy: transfer.policy, local: transfer.local, corrections: .init(), exclusions: [])
    let profile = "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"
    let token = transfer.policy.page!.token
    var offline = false, uploaded = false, exchanging = false
    func call(_ op: String, _ input: [String:Any]) throws -> [String:Any] {
        if op == "protection.check" {
            return ["current":true, "gemmaPublish":1, "gemmaManifest":1, "gemmaApproved":true, "gemmaPriority":1]
        }
        guard input["token"] as? String == token, input["inventory"] as? String == state.cursor,
              input["profile"] as? String == profile else { throw fault("未核对画面清单和授权") }
        if op == "semantic.publish" {
            guard exchanging, !uploaded, let rows = input["rows"] as? [[String:String]],
                  rows == [["location":"album/a", "frame":remote.frameVersion!, "vector":localBytes.base64EncodedString()]]
            else { throw fault("不能重复提交或上传 NAS 镜像") }
            uploaded = true
            return ["state":"ok", "profile":profile, "token":token, "accepted":1, "skipped":0]
        }
        guard op == "semantic.sync", input["dimensions"] as? Int == 768 else {
            throw fault("必须先核对 Gemma 维度和缺失画面")
        }
        var result: [String:Any] = ["state":"ok", "token":token, "profile":profile, "dimensions":768]
        if let requested = input["fetch"] as? [[String:String]] {
            guard requested == [["location":"album/b", "frame":source]], !offline else {
                throw fault("只应接收本机缺少的画面")
            }
            result["rows"] = [["location":"album/b", "frame":source, "vector":bytes.base64EncodedString()]]
            return result
        }
        if input["exchanging"] as? Bool == false {
            exchanging = false
            return ["state":"ok"]
        }
        guard input["manifest"] as? Bool == true, input["exchanging"] as? Bool == true else {
            throw fault("已有向量同步期间应先让全库补算等待")
        }
        exchanging = true
        let cursor = input["cursor"] as? String
        result["reset"] = cursor == nil
        result["complete"] = cursor != nil
        if cursor == nil {
            guard !offline else { throw fault("重连应从已接收页继续") }
            result["cursor"] = "next"
            result["rows"] = [["location":"album/b", "frame":source]]
        } else if !offline {
            offline = true
            throw DeviceFailure.connection
        } else {
            result["cursor"] = "done"
            result["rows"] = uploaded ? [["location":"album/a", "frame":remote.frameVersion!]]
                : [["location":"album/c", "frame":source]]
        }
        return result
    }
    func exchange() throws -> SharedResultReport {
        try request.run(selection, service: "paired", flag: StopFlag(), following: true, check: {}, call: call)
    }
    do { _ = try exchange(); throw fault("未模拟断线") } catch DeviceFailure.connection {}
    let reopened = try SemanticIndex(directory: transfer.directory)
    let query = SemanticVector(profile: .gemma560, bytes: bytes)
    let hits = try reopened.rank([remote, second], query: query, flag: StopFlag())
    guard hits.coverage == 2, hits.photos.map(\.id) == [second.id, remote.id], !uploaded else {
        throw fault("离线重启应能按向量检索已接收的未评分画面")
    }
    let absent = transfer.directory.appendingPathComponent("no-encoder")
    let encoder = SemanticEncoder(runtime: absent, resources: absent)
    let access = transfer.policy.access(local: [])
    try reopened.analyze(second, access: access, encoder: encoder, authorized: { true })
    guard try reopened.reference(second, access: access) == query else { throw fault("已同步结果不可重算") }
    let resumed = try exchange()
    let replay = try exchange()
    guard !exchanging, resumed.vectors.accepted == 1, resumed.received == 0, replay.vectors.present == 1,
          replay.received == 0, try reopened.reference(other, access: access) == query else {
        throw fault("只传缺项，重放不能重复计数")
    }
    try reopened.dropMirror()
    print("PASS · 本机与 NAS 各有部分未评分画面，断线离线检索，续传只补缺项")
}
