import Foundation
import SQLite3

func checkSemanticProfiles(_ base: URL) throws {
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    let url = base.appendingPathComponent("semantic-settings.json")
    let retired = ["Siglip2-75de2d55-sRGB2560-v1", "Siglip2-3f9f96cb-sRGB2560-v1",
                   "Siglip2-787800c8-sRGB2560-v1"]
    for profile in [nil] + retired.map(Optional.some) {
        var old: [String: Any] = ["runtime": base.absoluteString, "mirrorLarge16": true, "paused": true,
                                  "allowBattery": false, "continueAfterExit": false]
        old["selected"] = profile
        try JSONSerialization.data(withJSONObject: old).write(to: url)
        let service = SemanticService(directory: base)
        guard service.settings == nil, (try? service.activeIndex()) == nil else {
            throw fault("旧设置不得激活模型或读取索引")
        }
    }
    let service = SemanticService(directory: base)
    try service.configure(SemanticSettings(runtime: base))
    guard let settings = service.settings, settings.profile == .gemma560,
          settings.profile.dimensions == 768, SemanticEncoder.bytes == 3072,
          try service.activeIndex().profile == .gemma560 else { throw fault("默认语义索引应为 Gemma 2 · 560") }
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
    let access = AnalysisAccess(folders: [])
    let index = try SemanticIndex(directory: base, cacheQueries: true)
    guard try settings.characterEncoder(resources: base, access: access).profile == .gemma560,
          (try? settings.characterEncoder(resources: base, access: AnalysisAccess(folders: [base.path]))) == nil
    else { throw fault("角色检索须遵守 AI 排除") }
    func shot(_ name: String) -> Shot {
        Shot(folder: base.path, stem: name, files: [name+".jpg"], raw: nil, jpg: name+".jpg",
             id: base.path+"/"+name, format: "JPG", date: "20251006",
             evidence: PhotoEvidence(digest: name, stamp: nil, changeSeconds: -1, changeNanos: -1))
    }
    let a = shot("a"), z = shot("z")
    let shots = [z,a]
    func edge(_ last: Float) -> SemanticVector {
        var values = [Float](repeating: 0, count: 768)
        values[767] = last
        return SemanticVector(profile: .gemma560, bytes: values.withUnsafeBytes { Data($0) })
    }
    let positive = edge(1), negative = edge(-1)
    let tooShort = SemanticVector(profile: .gemma560, bytes: Data(count: 3071))
    guard (try? index.rank(shots, query: tooShort, flag: StopFlag())) == nil,
          try index.rank(shots, query: positive, flag: StopFlag()).coverage == 0 else {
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
            INSERT INTO image_eg2_560 VALUES('\(name)',X'\(hex)');
            INSERT INTO frame_eg2_560 VALUES('\(name)','\(name)',X'00');
            """
        guard sqlite3_exec(store, sql, nil, nil, nil) == SQLITE_OK else { throw fault("写入本机索引样本失败") }
    }
    let legacyOnly = shot("retired")
    let old = """
        CREATE TABLE image_l16_256(pixel TEXT PRIMARY KEY,vector BLOB NOT NULL);
        CREATE TABLE frame_l16_256(source TEXT PRIMARY KEY,pixel TEXT,info BLOB);
        INSERT INTO image_l16_256 VALUES('retired',zeroblob(4092)||X'0000803F');
        INSERT INTO frame_l16_256 VALUES('retired','retired',X'00');
        """
    for _ in 0..<2 {
        guard sqlite3_exec(store, old, nil, nil, nil) == SQLITE_OK else { throw fault("旧索引未被清理") }
        for _ in 0..<2 {
            let reopened = try SemanticIndex(directory: base)
            let hits = try reopened.rank([legacyOnly] + shots, query: positive, flag: StopFlag())
            guard hits.coverage == 2, hits.photos.map(\.id) == [a.id,z.id],
                  try !reopened.contains("retired") else { throw fault("升级后只应保留 Gemma 覆盖") }
        }
    }
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let scope = SearchScope(Browser(db))
    for (query, order) in [(positive, [a.id,z.id]), (negative, [z.id,a.id]), (positive, [a.id,z.id])] {
        let cached = try scope.semanticResults(shots, access: access, index: index, vector: query,
                                               keep: nil, flag: StopFlag())
        guard cached.photos.map(\.id) == order, cached.counts.coverage == 2 else {
            throw fault("内存缓存和逐行取值须保留相同的 768 维评分")
        }
    }

    let excluded = AnalysisAccess(folders: [base.path])
    let filtered = try scope.semanticResults(shots, access: excluded, index: index, vector: positive,
                                             keep: nil, flag: StopFlag())
    guard filtered.photos.isEmpty, filtered.counts.coverage == 0,
          (try? index.reference(a, access: excluded)) == nil else {
        throw fault("缓存不得越过 AI 排除范围")
    }
    try index.commitPolicy("approved", epoch: 1)
    for recipe in retired + ["EmbeddingGemma2-f9972ac2-v560-sRGB2560-v2"] {
        let foreign = MirrorState(service: "test", root: base.path, profile: "semantic/" + recipe,
                                  policy: "approved", folders: [])
        let page = MirrorPage(token: "approved", profile: foreign.profile, reset: true, complete: true,
                              cursor: "1", rows: [.init(location: "a", frame: "a", vector: positive.bytes)])
        guard (try? index.apply(page, state: foreign, replacing: nil, allowed: [a.id: "a"])) == nil,
              try index.mirrorState() == nil else { throw fault("拒收同维度旧设备和其他版本回传结果") }
    }
    let current = MirrorState(service: "test", root: base.path, profile: "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1",
                              policy: "approved", folders: [], cursor: "next", complete: true)
    func update(_ bytes: Data, previous: MirrorState?) throws {
        let delta = MirrorPage(token: "approved", profile: current.profile, reset: true, complete: true,
                               cursor: "next", rows: [.init(location: "a", frame: "a", vector: bytes)])
        try index.apply(delta, state: current, replacing: previous, allowed: [a.id: "a"])
    }
    try update(Data(count: 3068) + Data([0, 0, 128, 191]), previous: nil)
    let approved = AnalysisAccess(folders: [], token: "approved")
    guard try index.mirrorState() == current, try index.reference(a, access: approved) == negative,
          try index.contains("a") else { throw fault("镜像应保留第 768 维") }
    for bytes in [Data([0, 0, 128, 63]) + Data(count: 4092), Data(count: 3072),
                  Data(count: 3068) + Data([0, 0, 192, 127])] {
        guard (try? update(bytes, previous: current)) == nil,
              try index.reference(a, access: approved) == negative, try index.mirrorState() == current else {
            throw fault("拒收短向量、零向量或非有限分量后须保留上一次已验证镜像")
        }
    }
    try AnalysisLifecycle(directory: base).reconcile([], access: AnalysisAccess(folders: ["/excluded"], token: "approved"))
    guard try index.mirrorState() == nil, try index.reference(a, access: approved) == positive
    else { throw fault("新的 AI 排除应使 Gemma 镜像失效") }
    guard try index.reference(a, access: approved) == positive else {
        throw fault("移除 NAS 镜像后，原有本机 Gemma 索引必须继续可查")
    }
    print("PASS · Gemma mirror, 768th float, atomic rejection and local fallback")
    try index.remove(frames: ["a"])
    guard try !index.contains("a"), try index.contains("z") else {
        throw fault("撤销授权时，各本机模型都须移除指定画面")
    }
    let sql = "UPDATE image_eg2_560 SET vector=zeroblob(4096) WHERE pixel='z'"
    guard sqlite3_exec(store, sql, nil, nil, nil) == SQLITE_OK,
          (try? index.rank(shots, query: positive, flag: StopFlag())) == nil,
          (try? index.reference(z, access: AnalysisAccess(folders: [], token: "approved"))) == nil else {
        throw fault("索引被部分替换后不能读取短向量")
    }
}

// Discovery is limited to the app's fixed support location. No Python, model,
// library job or download should run until the user selects the enable action.
private func checkSemanticSetup(_ base: URL) throws {
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    let service = SemanticService(directory: base, resources: base)
    let empty = SemanticSetup(current: nil, applicationSupport: base)
    guard empty.selection == nil, empty.profile == .gemma560, empty.profiles == [.gemma560] else {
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
    guard first.selection == nil, !fm.fileExists(atPath: marker.path), service.settings == nil,
          !SemanticIndex.exists(in: base), (try? service.progress()) == nil else {
        throw fault("不能自动发现 Large 256 或执行环境")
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
    guard manual.operation == nil, !fm.fileExists(atPath: marker.path) else { throw fault("缺少权重不可下载或运行") }
}
