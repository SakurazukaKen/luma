import Foundation
import SQLite3

func checkSemanticProfiles(_ base: URL) throws {
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    // Old profiles may carry a Base 224 mirror preference even after a local model switch.
    let url = base.appendingPathComponent("semantic-settings.json")
    for profile in [nil, SemanticProfile.original, .large, .large16] {
        var old: [String: Any] = ["runtime": base.absoluteString, "mirrorNAS": true, "paused": true,
                                  "allowBattery": false, "continueAfterExit": false]
        old["selected"] = profile?.rawValue
        try JSONSerialization.data(withJSONObject: old).write(to: url)
        let service = SemanticService(directory: base)
        guard let saved = service.settings, saved.profile == (profile ?? .original),
              saved.paused, !saved.syncEnabled, !SemanticIndex.exists(in: base),
              (try? service.launch([], access: AnalysisAccess(folders: []), priority: [], offline: [])) == nil else {
            throw fault("旧设置须保留本机版本和暂停状态，不能沿用 Base 224 镜像许可")
        }
    }
    let service = SemanticService(directory: base)
    try service.configure(SemanticSettings(runtime: base, mirrorNAS: true))
    guard let settings = service.settings, settings.profile == .large16, settings.syncEnabled,
          settings.profile.rawValue == "Siglip2-787800c8-sRGB2560-v1",
          settings.profile.dimensions == 1024, settings.profile.byteCount == 4096,
          SemanticEncoder.bytes == 4096, SemanticEncoder(runtime: base, resources: base).profile == .large16,
          try service.activeIndex().profile == .large16,
          !SemanticSettings(runtime: base, selected: .original, mirrorNAS: true).syncEnabled,
          !SemanticSettings(runtime: base, selected: .large, mirrorNAS: true).syncEnabled else {
        throw fault("只有默认 Large 256 型号可开启 1024 维 NAS 镜像")
    }
    print("PASS · explicit 1024-D sync, old profiles and opt-in preserved separately")
    try checkSemanticSetup(base.appendingPathComponent("setup"))
    let parser = URL(fileURLWithPath: "deploy/web/conditions.js")
    let search = PhotoSearch(include: [.filename("A")], exclude: [.filename("B")])
    var draft = SearchDraft(search)
    let sentence = "金发、黑白裙、背景是花丛"
    let original = try draft.parse(sentence, parser: parser, wholeDescription: true)
    guard original == sentence, try draft.search() == search else {
        throw fault("整句检索应保留描述及原有严格条件")
    }
    let words = try draft.parse("金发、黑白裙、花丛", parser: parser)
    guard words == "金发、黑白裙、花丛", try draft.search() == search else {
        throw fault("多项短词不应被改写为结构化筛选")
    }
    let remainder = try draft.parse(sentence, parser: parser)
    guard remainder != sentence, try draft.search().include.count == 2, try draft.search().exclude == search.exclude else {
        throw fault("原有条件拆分和排除应继续适用")
    }
    try checkLargeDownload(base.appendingPathComponent("download"))
    // Distinguish two photos only by a coordinate beyond the old 768-wide prefix.
    let access = AnalysisAccess(folders: [])
    let large = try SemanticIndex(directory: base, profile: .large16, cacheQueries: true)
    let small = try SemanticIndex(directory: base, profile: .original)
    let middle = try SemanticIndex(directory: base, profile: .large)
    guard let gemma = SemanticProfile(rawValue: "EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"),
          gemma.dimensions == 768, gemma.byteCount == 3072, gemma.supportsMirror,
          !SemanticSettings(runtime: base, selected: gemma, mirrorNAS: true).syncEnabled else {
        throw fault("Gemma 560 必须使用独立的本机 768 维配置")
    }
    let localGemma = try SemanticIndex(directory: base, profile: gemma)
    var localSettings = SemanticSettings(runtime: base, selected: gemma)
    guard try localSettings.characterEncoder(resources: base, access: access).profile == gemma else {
        throw fault("Gemma 的角色检索不能要求先启用 SigLIP")
    }
    let known = base.appendingPathComponent("trusted-siglip")
    localSettings.previous = SemanticInstallation(profile: .large16, runtime: known)
    let characterModel = try localSettings.characterEncoder(resources: base, access: AnalysisAccess(folders: [known.path]))
    guard characterModel.profile == gemma, characterModel.runtime == base,
          (try? localSettings.characterEncoder(resources: base, access: AnalysisAccess(folders: [base.path]))) == nil else {
        throw fault("角色检索应仅使用当前 Gemma 运行环境并重新检查排除")
    }
    let baseVector = SemanticVector(profile: .original, bytes: Data(count: 3072))
    guard (try? localGemma.rank([], query: baseVector, flag: StopFlag())) == nil,
          (try? small.rank([], query: SemanticVector(profile: gemma, bytes: baseVector.bytes), flag: StopFlag())) == nil
    else { throw fault("即使向量同为 768 维也不允许跨模型检索") }
    func shot(_ name: String) -> Shot {
        Shot(folder: base.path, stem: name, files: [name+".jpg"], raw: nil, jpg: name+".jpg",
             id: base.path+"/"+name, format: "JPG", date: "20251006",
             evidence: PhotoEvidence(digest: name, stamp: nil, changeSeconds: -1, changeNanos: -1))
    }
    let a = shot("a"), z = shot("z")
    let shots = [z,a]
    func edge(_ last: Float) -> SemanticVector {
        var values = [Float](repeating: 0, count: 1024)
        values[1023] = last
        return SemanticVector(profile: .large16, bytes: values.withUnsafeBytes { Data($0) })
    }
    let positive = edge(1), negative = edge(-1)
    let tooShort = SemanticVector(profile: .large16, bytes: Data(count: 3072))
    guard (try? large.rank(shots, query: tooShort, flag: StopFlag())) == nil,
          (try? small.rank(shots, query: positive, flag: StopFlag())) == nil,
          (try? middle.rank(shots, query: positive, flag: StopFlag())) == nil,
          try large.rank(shots, query: positive, flag: StopFlag()).coverage == 0 else {
        throw fault("不能接受错误长度或其他模型的查询")
    }

    let path = base.appendingPathComponent("Siglip2-75de2d55-sRGB2560-v1.sqlite")
    var store: OpaquePointer?
    guard sqlite3_open_v2(path.path, &store, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
        throw fault("无法打开本机索引样本")
    }
    defer { sqlite3_close(store) }
    for (name, vector) in [("a",positive), ("z",negative)] {
        let hex = vector.bytes.map { String(format: "%02x", $0) }.joined()
        let sql = """
            INSERT INTO image_l16_256 VALUES('\(name)',X'\(hex)');
            INSERT INTO frame_l16_256 VALUES('\(name)','\(name)',X'00');
            """
        guard sqlite3_exec(store, sql, nil, nil, nil) == SQLITE_OK else { throw fault("写入本机索引样本失败") }
    }
    // Reopen an existing Large local index alongside a persisted Base 224 mirror.
    let legacy = MirrorState(service: "test", root: base.path, profile: "semantic/Siglip2-75de2d55-sRGB2560-v1",
                             policy: "approved", folders: [], cursor: "old", complete: true)
    let checkpoint = try JSONEncoder().encode(legacy).map { String(format: "%02x", $0) }.joined()
    let oldMirror = """
        CREATE TABLE IF NOT EXISTS mirror(path TEXT PRIMARY KEY, source TEXT NOT NULL, vector BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS mirror_checkpoint(id INTEGER PRIMARY KEY, state BLOB NOT NULL);
        INSERT INTO mirror VALUES('\(a.id)','a',zeroblob(3072));
        INSERT INTO mirror_checkpoint VALUES(1,X'\(checkpoint)');
        """
    guard sqlite3_exec(store, oldMirror, nil, nil, nil) == SQLITE_OK else { throw fault("写入旧镜像样本失败") }
    let reopened = try SemanticIndex(directory: base)
    guard try reopened.mirrorState() == nil, try reopened.reference(a, access: access) == positive,
          (try? small.reference(a, access: access)) == nil else {
        throw fault("默认索引须复用本机 Large 256，不能让旧镜像或游标覆盖已有向量")
    }
    print("PASS · existing 1024-D local index reused without old mirror or cursor")
    guard try large.reference(a, access: access) == positive,
          try large.rank(shots, query: positive, flag: StopFlag()).photos.map(\.id) == [a.id,z.id],
          try !small.contains("a"), try !middle.contains("a") else {
        throw fault("本机 1024 维索引必须在末维仍能得分，且对两个旧模型不可见")
    }
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false, connected: false,
                            filter: .all, search: PhotoSearch())
    for (query, order) in [(positive, [a.id,z.id]), (negative, [z.id,a.id]), (positive, [a.id,z.id])] {
        let cached = try scope.semanticResults(shots, access: access, index: large, vector: query,
                                               keep: nil, flag: StopFlag())
        guard cached.photos.map(\.id) == order, cached.counts.coverage == 2 else {
            throw fault("内存缓存和逐行取值须保留相同的 1024 维评分")
        }
    }

    let excluded = AnalysisAccess(folders: [base.path])
    let filtered = try scope.semanticResults(shots, access: excluded, index: large, vector: positive,
                                             keep: nil, flag: StopFlag())
    guard filtered.photos.isEmpty, filtered.counts.coverage == 0,
          (try? large.reference(a, access: excluded)) == nil else {
        throw fault("缓存不得越过 AI 排除范围")
    }
    try small.commitPolicy("approved", epoch: 1)
    let foreign = MirrorState(service: "test", root: base.path, profile: "semantic/Siglip2-75de2d55-sRGB2560-v1",
                              policy: "approved", folders: [])
    let page = MirrorPage(token: "approved", profile: foreign.profile, reset: true, complete: true,
                          cursor: "1", rows: [.init(location: "a", frame: "a", vector: positive.bytes)])
    guard (try? large.apply(page, state: foreign, replacing: nil, allowed: [a.id: "a"])) == nil,
          try small.mirrorState() == nil, (try? large.reference(a, access: access)) == nil else {
        throw fault("本机配置不能接收共享索引或沿用旧授权")
    }
    let current = MirrorState(service: "test", root: base.path, profile: "semantic/Siglip2-787800c8-sRGB2560-v1",
                              policy: "approved", folders: [], cursor: "next", complete: true)
    func update(_ bytes: Data, previous: MirrorState?) throws {
        let delta = MirrorPage(token: "approved", profile: current.profile, reset: true, complete: true,
                               cursor: "next", rows: [.init(location: "a", frame: "a", vector: bytes)])
        try large.apply(delta, state: current, replacing: previous, allowed: [a.id: "a"])
    }
    try update(Data(count: 4092) + Data([0, 0, 128, 191]), previous: nil)
    let approved = AnalysisAccess(folders: [], token: "approved")
    guard try small.mirrorState() == nil, try middle.mirrorState() == nil,
          try large.mirrorState() == current, try large.reference(a, access: approved) == negative,
          try large.contains("a"), (try? small.reference(a, access: approved)) == nil else {
        throw fault("共享镜像须严格属于 Large，并按小端格式保留第 1024 维")
    }
    for bytes in [Data([0, 0, 128, 63]) + Data(count: 3068), Data(count: 4096),
                  Data(count: 4092) + Data([0, 0, 192, 127])] {
        guard (try? update(bytes, previous: current)) == nil,
              try large.reference(a, access: approved) == negative, try large.mirrorState() == current else {
            throw fault("拒收短向量、零向量或非有限分量后须保留上一次已验证镜像")
        }
    }
    let second = MirrorState(service: "test", root: base.path, profile: "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1",
                             policy: "approved", folders: [], cursor: "gemma", complete: true)
    let unit = Data(count: 3068) + Data([0, 0, 128, 63])
    let gemmaPage = MirrorPage(token: "approved", profile: second.profile, reset: true, complete: true,
                               cursor: "gemma", rows: [.init(location: "a", frame: "a", vector: unit)])
    try localGemma.apply(gemmaPage, state: second, replacing: nil, allowed: [a.id: "a"])
    guard try localGemma.mirrorState() == second,
          try localGemma.reference(a, access: approved) == SemanticVector(profile: gemma, bytes: unit),
          try large.mirrorState() == current, try large.reference(a, access: approved) == negative,
          (try? small.apply(gemmaPage, state: second, replacing: nil, allowed: [a.id: "a"])) == nil,
          (try? large.apply(gemmaPage, state: second, replacing: current, allowed: [a.id: "a"])) == nil
    else { throw fault("Gemma 下载应独立于 Large 和同维数的 Base，不能串用向量或游标") }
    try large.dropMirror()
    guard try localGemma.mirrorState() == second else { throw fault("停用 Large 不应撤销其他模型") }
    try AnalysisLifecycle(directory: base).reconcile([], access: AnalysisAccess(folders: ["/excluded"], token: "approved"))
    guard try localGemma.mirrorState() == nil, (try? localGemma.reference(a, access: approved)) == nil
    else { throw fault("新的 AI 排除应使 Gemma 镜像失效") }
    print("PASS · independent Gemma 768 mirror, Base/Large separation and revocation")
    guard try large.reference(a, access: approved) == positive else {
        throw fault("移除 NAS 镜像后，原有本机 Large 索引必须继续可查")
    }
    print("PASS · Large-only mirror, 1024th float, atomic rejection and local fallback")
    try small.remove(frames: ["a"])
    guard try !large.contains("a"), try large.contains("z") else {
        throw fault("撤销授权时，各本机模型都须移除指定画面")
    }
    let sql = "UPDATE image_l16_256 SET vector=zeroblob(3072) WHERE pixel='z'"
    guard sqlite3_exec(store, sql, nil, nil, nil) == SQLITE_OK,
          (try? large.rank(shots, query: positive, flag: StopFlag())) == nil,
          (try? large.reference(z, access: AnalysisAccess(folders: [], token: "approved"))) == nil else {
        throw fault("索引被部分替换后不能读取短向量")
    }
}

// Discovery is limited to the app's fixed support location. No Python, model,
// library job or download should run until the user selects the enable action.
private func checkSemanticSetup(_ base: URL) throws {
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    let service = SemanticService(directory: base, resources: base)
    let empty = SemanticSetup(current: nil, applicationSupport: base)
    guard empty.selection == nil, empty.profile == .gemma560, empty.profiles == [.gemma560, .large16] else {
        throw fault("初次使用时应先展示 Gemma，不得下载或自动启用")
    }
    let local = base.appendingPathComponent("LumaModels/multilingual-v1/l16-mac", isDirectory: true)
    let model = local.appendingPathComponent("model")
    let bin = local.appendingPathComponent(".venv/bin")
    let marker = base.appendingPathComponent("unexpected")
    for folder in [bin, model] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let python = bin.appendingPathComponent("python")
    try Data("#!/bin/sh\n/usr/bin/touch '\(marker.path)'\nexit 1\n".utf8).write(to: python)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
    for name in ["config.json","preprocessor_config.json","special_tokens_map.json",
                 "tokenizer.json","tokenizer_config.json","model.safetensors"] {
        try Data("unchecked".utf8).write(to: model.appendingPathComponent(name))
    }
    let first = SemanticSetup(current: service.settings, applicationSupport: base)
    guard first.profile == .large16, first.selection == SemanticInstallation(profile: .large16, runtime: local),
          first.profiles == [.gemma560, .large16], !fm.fileExists(atPath: marker.path), service.settings == nil,
          !SemanticIndex.exists(in: base), (try? service.progress()) == nil else {
        throw fault("首次使用须可直接选择本机 Large 256，发现过程不得执行环境、写入配置或启动分析")
    }

    let weights = model.appendingPathComponent("model.safetensors")
    let backup = base.appendingPathComponent("weights")
    try fm.moveItem(at: weights, to: backup)
    let partial = SemanticSetup(current: nil, applicationSupport: base)
    try fm.createSymbolicLink(at: weights, withDestinationURL: backup)
    let linked = SemanticSetup(current: nil, applicationSupport: base)
    guard partial.selection == nil, linked.selection == nil else {
        throw fault("缺失或链接到其它位置的权重不能自动推荐")
    }
    try fm.moveItem(at: weights, to: base.appendingPathComponent("alias"))
    try fm.moveItem(at: backup, to: weights)
    try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: local.path)
    guard SemanticSetup(current: nil, applicationSupport: base).selection == nil else {
        throw fault("其他用户可写的目录不能自动推荐")
    }
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: local.path)

    let oldRoot = base.appendingPathComponent("older", isDirectory: true)
    try fm.createDirectory(at: oldRoot.appendingPathComponent(".venv/bin"), withIntermediateDirectories: true)
    try fm.copyItem(at: python, to: oldRoot.appendingPathComponent(".venv/bin/python"))
    var manual = first
    manual.select(root: oldRoot)
    guard let download = manual.operation, download.downloads, download.target.profile == .large16,
          download.target.runtime == oldRoot, service.settings == nil, !fm.fileExists(atPath: marker.path) else {
        throw fault("手动选择空环境后须能明确补齐 Large 256，不得自动调用解释器或写入设置")
    }
    manual.profile = .original
    guard manual.selection == nil else { throw fault("更换模型时不能沿用另一版本的目录") }
    manual.select(root: oldRoot)
    guard manual.operation == nil else { throw fault("Base 224 不能下载共享模型") }
    manual.profile = .large
    manual.select(root: oldRoot)
    guard manual.operation == nil else { throw fault("Base 256 不能下载共享模型") }
    try fm.createDirectory(at: oldRoot.appendingPathComponent("model"), withIntermediateDirectories: true)
    let prior = SemanticInstallation(profile: .large, runtime: oldRoot)
    manual.select(root: oldRoot)
    let active = SemanticSettings(runtime: local, selected: .large16, previous: prior)
    let alternatives = SemanticSetup(current: active, applicationSupport: base)
    let fromBase = SemanticSetup(current: SemanticSettings(runtime: oldRoot, selected: .original), applicationSupport: base)
    guard manual.operation == nil, alternatives.profiles == [.original, .large, .gemma560],
          alternatives.operation == .local(prior), !fromBase.profiles.contains(.original),
          fromBase.operation == .local(first.selection!), !fm.fileExists(atPath: marker.path) else {
        throw fault("比较候选须排除活动版本，保留手选目录、上一版本和发现的 Large 256")
    }

    print("PASS · explicit NAS download targets only Large 256")
    let gemma = base.appendingPathComponent(
        "LumaModels/embeddinggemma-2/f9972ac22e696a105c482202646979e33e4b5a1e", isDirectory: true)
    try fm.createDirectory(at: gemma.appendingPathComponent(".venv/bin"), withIntermediateDirectories: true)
    try fm.copyItem(at: python, to: gemma.appendingPathComponent(".venv/bin/python"))
    var picked = empty
    picked.profile = .gemma560
    picked.select(root: gemma)
    guard picked.operation == nil else { throw fault("Gemma 缺少权重时不能下载共享模型") }
    for name in ["model.safetensors", "tokenizer.json", "tokenizer.model", "tokenizer_config.json",
                 "config.json", "config_sentence_transformers.json", "processor_config.json",
                 "preprocessor_config.json", "modules.json", "1_Pooling/config.json", "2_Normalize/config.json",
                 "sentence_bert_config.json", "chat_template.jinja", "README.md"] {
        let path = gemma.appendingPathComponent("model/" + name)
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not verified".utf8).write(to: path)
    }
    let fresh = SemanticSetup(current: nil, applicationSupport: base)
    let existing = SemanticSetup(current: SemanticSettings(runtime: local), applicationSupport: base)
    let unavailable = SemanticInstallation(profile: .gemma560, runtime: base.appendingPathComponent("missing"))
    let returned = SemanticSetup(current: SemanticSettings(runtime: local, previous: unavailable), applicationSupport: base)
    let offered = SemanticSetup.Operation.local(SemanticInstallation(profile: .gemma560, runtime: gemma))
    guard fresh.operation == offered, existing.operation == offered, returned.operation == offered, service.settings == nil,
          (try? offered.verify(resources: base, access: AnalysisAccess(folders: [gemma.path]))) == nil,
          !fm.fileExists(atPath: marker.path) else { throw fault("发现 Gemma 不能执行代码、启用分析或越过排除") }
    let nested = gemma.appendingPathComponent("model/1_Pooling")
    let external = base.appendingPathComponent("untrusted")
    try fm.moveItem(at: nested, to: external)
    try fm.createSymbolicLink(at: nested, withDestinationURL: external)
    var unsafe = SemanticSetup(current: nil, applicationSupport: base)
    unsafe.profile = .gemma560
    guard unsafe.selection == nil else { throw fault("不应发现带有外部目录链接的 Gemma") }
    print("PASS · local-only Gemma discovery, excluded and redirected runtimes rejected before loading")
    let denied = AnalysisAccess(folders: [local.path])
    let choice = first.operation!
    guard (try? choice.verify(resources: base, access: denied)) == nil,
          !fm.fileExists(atPath: marker.path), service.settings == nil else {
        throw fault("用户选择启用后也要先核对排除目录，不能调用其中的解释器")
    }

    var returns = 0
    let page = SemanticWorkspace { _ in returns += 1 }
    let oldTask = try page.begin()
    page.cancel()
    let currentTask = try page.begin()
    guard oldTask.value, !page.finish(oldTask), !currentTask.value else {
        throw fault("取消旧校验不能发布结果或取消后一次校验")
    }
    page.stop()
    page.stop()
    guard returns == 1, currentTask.value, !page.finish(currentTask), (try? page.begin()) == nil else {
        throw fault("返回选片时取消未完成校验，不能在其他工作区启用模型或重复刷新")
    }
}

// A synthetic NAS advertises the exact Large weight length, then disconnects.
// Only a small prefix crosses the boundary, so no model or device is needed.
private func checkLargeDownload(_ root: URL) throws {
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    enum Interruption: Error { case disconnected }
    let flag = StopFlag()
    func fetch(_ operation: String, _ data: [String: Any]) throws -> [String: Any] {
        guard operation == "semantic.model", data["profile"] as? String == "semantic/Siglip2-787800c8-sRGB2560-v1",
              let name = data["name"] as? String, let offset = data["offset"] as? Int else {
            throw fault("NAS 模型请求使用了旧协议")
        }
        let weights = name == "model.safetensors"
        if weights && offset == 4 { throw Interruption.disconnected }
        guard offset == 0 else { throw fault("下载偏移量错误") }
        return ["state": "ok", "size": weights ? 3_526_204_360 : 4, "data": "YWJjZA=="]
    }
    do {
        try SemanticEncoder.installModel(fetch, runtime: root, resources: root, flag: flag)
        throw fault("中断后仍发布了模型")
    } catch Interruption.disconnected {}
    guard try fm.contentsOfDirectory(atPath: root.path).isEmpty else { throw fault("下载中断后留下了半成品") }
    print("PASS · NAS Large weight size and interrupted model download cleanup")
}
