import CoreGraphics
import Foundation
import ImageIO

// Run only with an explicitly chosen local runtime and disposable gallery.
private func modelSwatches(_ base: URL) -> [Shot] {
    ["blue", "red"].enumerated().map { i, name in
        let ctx = CGContext(data: nil, width: 320, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: CGFloat(i), green: 0, blue: CGFloat(1-i), alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 320))
        let url = base.appendingPathComponent(name + ".jpg")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(dest))
        return assemble([["", name + ".jpg"]], root: base.path)[0].identified(nil)
    }
}

// No existing SigLIP runtime, NAS, personal library or shared index is required.
func checkOfflineGemma560(_ base: URL, runtime: URL, resources: URL) throws {
    let shots = modelSwatches(base)
    let access = AnalysisAccess(folders: [])
    let support = runtime.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    var setup = SemanticSetup(current: nil, applicationSupport: support)
    if !runtime.path.hasSuffix("/LumaModels/embeddinggemma-2/f9972ac22e696a105c482202646979e33e4b5a1e") {
        setup.profile = .gemma560
        setup.select(root: runtime)
    }
    guard let operation = setup.operation, !operation.downloads, operation.target.profile == .gemma560,
          operation.target.runtime == runtime else { throw fault("无法发现独立的 Gemma 560 运行环境") }
    let service = SemanticService(directory: base, resources: resources)
    let trusted = try operation.verify(resources: resources, access: access)
    let denied = AnalysisAccess(folders: [runtime.path])
    guard service.settings == nil, (try? trusted.enable(service, access: denied)) == nil else {
        throw fault("启用时须再次核对当前授权")
    }
    try trusted.enable(service, access: access)
    guard var settings = service.settings, settings.profile == .gemma560, !settings.syncEnabled,
          settings.previous == nil, (try? service.progress()) == nil else { throw fault("Gemma 的独立启用失败") }
    settings.allowBattery = true
    settings.paused = true
    try service.configure(settings)
    guard (try? service.launch(shots, access: access, priority: [], offline: [])) == nil else {
        throw fault("暂停后不应启动后台任务")
    }
    settings.paused = false
    try service.configure(settings)
    for pass in 0...1 {
        let worker = try service.launch(shots, access: access, priority: [], offline: [])
        worker.waitUntilExit()
        let p = try service.progress()
        guard worker.terminationStatus == 0, p.finished, p.failed == 0, p.completed == 2,
              p.reused == pass*2, p.profile == .gemma560 else { throw fault("Gemma 后台任务失败 " + p.issue) }
    }
    print("PASS · local Gemma 560 enabled directly, pause, resume, background encoding and reuse")
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    try db.index(shots, receipts: [:])
    let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: true,
                            connected: false, filter: .all, search: PhotoSearch())
    let active = SemanticService(directory: base, resources: resources)
    try active.queries.sync {
        let index = try active.activeIndex()
        let blue = shots[0]
        for (intent, best) in [(SemanticQuery.similar("红色"), "red"), (.similar("一整张纯蓝色的图片"), "blue"),
                               (.reference(id: blue.id, frame: blue.frameVersion!), "blue"),
                               (.temporary(base.appendingPathComponent("red.jpg")), "red")] {
            guard let vector = try intent.vector(in: shots, service: active, access: access, index: index),
                  vector.profile == .gemma560, vector.bytes.count == 3072 else { throw fault("Gemma 检索向量有误") }
            let result = try scope.semanticResults(shots, access: access, index: index, vector: vector,
                                                   keep: nil, flag: StopFlag())
            guard result.photos.first?.stem == best, result.photos.count == 2, result.counts.coverage == 2 else {
                throw fault("Gemma 实际搜索未按相关性完整排序")
            }
        }
        for profile in [SemanticProfile.original, .large, .large16] {
            let other = try SemanticIndex(directory: base, profile: profile)
            guard try !other.contains(blue.frameVersion!) else { throw fault("Gemma 向量跨模型泄漏") }
        }
        guard try index.mirrorState() == nil else { throw fault("Gemma 不得使用共享镜像") }
    }
    print("PASS · persistent Gemma text, gallery reference, temporary image, full ranking and profile isolation")
    let character = try settings.characterEncoder(resources: resources, access: access)
    try checkCosCandidates(base.appendingPathComponent("character"), encoder: character)
    let excluded = AnalysisAccess(folders: [base.path])
    try AnalysisLifecycle(directory: base).reconcile(shots, access: excluded)
    let after = try active.activeIndex()
    guard try !after.contains(shots[0].frameVersion!), try !after.contains(shots[1].frameVersion!) else {
        throw fault("排除后必须清理 Gemma 索引")
    }
    print("PASS · scope changes remove Gemma frame features")
    // A stale installation may no longer exist. Only the new target may execute.
    let old = SemanticSettings(runtime: base.appendingPathComponent("removed"),
                               selected: .large16, paused: true, mirrorNAS: true, allowBattery: true)
    try service.configure(old)
    guard (try? trusted.enable(service, access: denied, replacing: old)) == nil, service.settings == old else {
        throw fault("访问变化时不能直接替换现有模型")
    }
    try trusted.enable(service, access: access, replacing: old)
    guard let replacement = service.settings, replacement.profile == .gemma560,
          replacement.runtime == runtime, replacement.previous == old.installation,
          replacement.paused, replacement.allowBattery, !replacement.syncEnabled,
          (try? trusted.enable(service, access: access, replacing: old)) == nil,
          (try? service.rollback(access: access)) == nil, service.settings == replacement else {
        throw fault("直接切换须独立于原有环境，保留暂停，在回退失败后继续使用 Gemma")
    }
    print("PASS · no dependency on the old installation, preservation of pause and safe failed rollback")
}

func checkModelVersions(_ base: URL, runtime: URL, resources: URL, upgrade: URL) throws {
    let shots = modelSwatches(base)
    let access = AnalysisAccess(folders: [])
    let old = try SemanticIndex(directory: base, profile: .original)
    let next = try SemanticIndex(directory: base, profile: .large)
    let original = SemanticEncoder(runtime: runtime, resources: resources, profile: .original)
    precondition((try? SemanticEncoder(runtime: runtime, resources: resources, profile: .large).text("校验")) == nil)
    let candidate = SemanticEncoder(runtime: upgrade, resources: resources, profile: .large)
    for shot in shots { try old.analyze(shot, access: access, encoder: original, authorized: { true }) }
    let query = try original.text("红色背景")
    let revised = try candidate.text("红色背景")
    precondition(query.bytes != revised.bytes)
    precondition((try? next.rank(shots, query: query, flag: StopFlag())) == nil)
    precondition((try? next.analyze(shots[0], access: access, encoder: original, authorized: { true })) == nil)
    let before = try next.rank(shots, query: revised, flag: StopFlag())
    precondition(before.coverage == 0)
    try next.analyze(shots[1], access: access, encoder: candidate, authorized: { true })
    let after = try next.rank(shots, query: revised, flag: StopFlag())
    let unchanged = try old.rank(shots, query: query, flag: StopFlag())
    precondition(after.photos.map(\.stem) == ["red"] && unchanged.photos.map(\.stem) == ["red", "blue"])
    print("PASS · independent real encoder and index pairs, equal dimensions cannot mix")
    try checkSwitch(shots, base: base, runtime: runtime, upgrade: upgrade, resources: resources)
}

private func checkSwitch(_ shots: [Shot], base: URL, runtime: URL, upgrade: URL, resources: URL) throws {
    let access = AnalysisAccess(folders: [])
    let service = SemanticService(directory: base, resources: resources)
    try service.configure(SemanticSettings(runtime: runtime, selected: .original, mirrorNAS: true, allowBattery: true))
    let db = try Ratings(base.appendingPathComponent("manual.sqlite"))
    try db.index(shots, receipts: [:])
    let person = try db.savePerson(Occurrence(frame: db.annotationFrame(shots[0])!, box: [0,0,1,1], role: .primary), on: shots[0])
    try db.confirmPoseTags([], for: person, on: shots[0])
    let album = SavedView(name: "人物", search: PhotoSearch(include: [.filename("blue")]))
    try db.saveView(album)
    let text = "红色背景"
    let old = try service.query(text)
    let stop = StopFlag()
    stop.stop()
    precondition((try? service.compare(shots, query: text, runtime: upgrade, profile: .large, access: access, flag: stop)) == nil)
    let same = try service.query(text)
    precondition(old == same)
    let trial = try service.compare(shots, query: text, runtime: upgrade, profile: .large, access: access)
    let reopened = SemanticService(directory: base, resources: resources)
    let active = try reopened.query(text)
    precondition(active == old && trial.current.photos.map(\.stem) == ["red","blue"])
    precondition(trial.candidate.photos.map(\.stem) == ["red","blue"])
    precondition((try? service.activate(trial, access: AnalysisAccess(folders: [base.path]))) == nil)
    precondition(service.settings?.runtime == runtime)
    try service.activate(trial, access: access)
    let switched = SemanticService(directory: base, resources: resources)
    let new = try switched.query(text)
    precondition(old.profile != new.profile && switched.settings?.syncEnabled == false)
    let hits = try switched.activeIndex().rank(shots, query: new, flag: StopFlag())
    precondition(hits.photos.map(\.stem) == ["red","blue"])
    let worker = try switched.launch(shots, access: access, priority: [], offline: [])
    worker.waitUntilExit()
    let progress = try switched.progress()
    precondition(progress.reused == shots.count && progress.finished)
    let foreign = MirrorState(service: "other", root: base.path, profile: "semantic/" + old.profile.rawValue,
                              policy: "other", folders: [])
    let delta = MirrorPage(token: "other", profile: foreign.profile, reset: true, complete: true, cursor: "0", rows: [])
    let separate = base.appendingPathComponent("mirror")
    try fm.createDirectory(at: separate, withIntermediateDirectories: false)
    let local = try SemanticIndex(directory: separate, profile: new.profile)
    try local.commitPolicy("other", epoch: 0)
    precondition((try? local.apply(delta, state: foreign, replacing: nil, allowed: [:])) == nil)
    try switched.rollback(access: access)
    let restored = SemanticService(directory: base, resources: resources)
    let again = try restored.query(text)
    let prior = try restored.activeIndex().rank(shots, query: again, flag: StopFlag())
    precondition(again == old && restored.settings?.syncEnabled == false && prior.coverage == 2)
    try AnalysisLifecycle(directory: base).reconcile(shots, access: AnalysisAccess(folders: [base.path]))
    let baseline = try restored.activeIndex().rank(shots, query: old, flag: StopFlag())
    let other = try SemanticIndex(directory: base, profile: new.profile).rank(shots, query: new, flag: StopFlag())
    precondition(baseline.coverage == 0 && other.coverage == 0)
    let manual = try Ratings(db.url)
    let saved = try manual.people(on: shots[0])
    let tags = try manual.subjectPoses(on: shots[0], access: access)
    let views = try manual.savedViews()
    precondition(saved == [person] && tags.first?.manualTags == [] && views.first?.search == album.search)
    print("PASS · no incompatible NAS imports, exclusions purge both indexes and preserve human decisions")
    print("PASS · interrupted validation, paired cutover, restart and offline rollback")
}

// Opt in with --semantic-large16. No production settings, gallery or network are used.
func checkOfflineLarge16(_ base: URL, runtime: URL, resources: URL, upgrade: URL) throws {
    let shots = modelSwatches(base)
    let access = AnalysisAccess(folders: [])
    let service = SemanticService(directory: base, resources: resources)
    let applicationSupport = upgrade.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    var choice = SemanticSetup(current: nil, applicationSupport: applicationSupport)
    choice.profile = .large16
    if !upgrade.path.hasSuffix("/LumaModels/multilingual-v1/l16-mac") {
        choice.select(root: upgrade)
    }
    guard let first = choice.operation, !first.downloads, first.target.profile == .large16,
          first.target.runtime == upgrade else { throw fault("发现或选择的本机 Large 256 环境错误") }
    let ready = try first.verify(resources: resources, access: access)
    guard service.settings == nil,
          (try? ready.enable(service, access: AnalysisAccess(folders: [base.path]))) == nil,
          service.settings == nil else { throw fault("启用前排除范围已变化，不能发布旧许可的配置") }
    try ready.enable(service, access: access)
    guard var direct = service.settings, direct.profile == .large16, !direct.syncEnabled,
          direct.previous == nil, direct.runtime == upgrade, (try? service.progress()) == nil,
          (try? ready.enable(service, access: access)) == nil else {
        throw fault("直接启用不应依赖旧版、启动下载或覆盖其他已发布配置")
    }
    direct.paused = true
    try service.configure(direct)
    guard service.settings?.paused == true, service.settings?.profile == .large16,
          (try? service.launch(shots, access: access, priority: [], offline: [])) == nil else {
        throw fault("暂停时 Large 256 不得启动分析任务")
    }
    print("PASS · explicit first-use Large 256, stale permission rejection and pause")
    let old = SemanticSettings(runtime: runtime, selected: .original, mirrorNAS: true, allowBattery: true)
    try service.configure(old)
    let text = "红色背景"
    let trial = try service.compare(shots, query: text, runtime: upgrade, access: access)
    guard trial.candidate.installation.profile == .large16, service.settings == old,
          trial.candidate.photos.map(\.stem) == ["red","blue"] else {
        throw fault("本机 Large 256 离线试用不应覆盖原模型，且须能按中文查询召回")
    }
    print("PASS · local Large 256 text and image comparison, old settings unchanged")
    let denied = AnalysisAccess(folders: [base.path])
    guard (try? service.activate(trial, access: denied)) == nil, service.settings == old else {
        throw fault("比较后的排除范围发生变化时不能切换模型")
    }
    guard (try? service.activate(trial, access: access, authorized: { false })) == nil, service.settings == old else {
        throw fault("离开工作区后不能切换模型")
    }
    try service.activate(trial, access: access)
    let active = SemanticService(directory: base, resources: resources)
    guard active.settings?.profile == .large16, active.settings?.syncEnabled == false,
          active.settings?.previous == old.installation else { throw fault("离线模型切换或上一版本保存失败") }
    let db = try Ratings(base.appendingPathComponent("test.sqlite"))
    try db.index(shots, receipts: [:])
    let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: true,
                            connected: false, filter: .all, search: PhotoSearch())
    let blue = shots[0]
    try active.queries.sync {
        let index = try active.activeIndex()
        func run(_ query: SemanticQuery, first: String) throws {
            guard let vector = try query.vector(in: shots, service: active, access: access, index: index),
                  vector.bytes.count == 4096, vector.profile == .large16 else {
                throw fault("本机离线模型返回错误版本或维度")
            }
            let result = try scope.semanticResults(shots, access: access, index: index, vector: vector,
                                                   keep: nil, flag: StopFlag())
            guard result.counts.coverage == 2, result.photos.first?.stem == first else {
                throw fault("通过实际检索入口的离线排序错误")
            }
        }
        try run(.similar(text), first: "red")
        try run(.reference(id: blue.id, frame: blue.frameVersion!), first: "blue")
        try run(.temporary(base.appendingPathComponent("blue.jpg")), first: "blue")
        let foreign = try SemanticIndex(directory: base, profile: .large)
        guard try !foreign.contains(blue.frameVersion!) else { throw fault("新模型不得写入旧的 256 索引") }
    }
    print("PASS · restarted 1024-D text, stored image and temporary image search")
    var sharing = active.settings!
    sharing.mirrorNAS = true
    try active.configure(sharing)
    guard active.settings?.syncEnabled == true else { throw fault("应能为本机 Large 单独启用同步") }
    let worker = try active.launch(shots, access: access, priority: [], offline: [])
    worker.waitUntilExit()
    let progress = try active.progress()
    guard progress.finished, progress.profile == .large16, progress.reused == shots.count else {
        throw fault("本机分析任务未复用候选模型自己的索引")
    }
    var checks = 0
    guard (try? active.rollback(access: access, authorized: {
        checks += 1
        return checks == 1
    })) == nil, checks == 2, active.settings?.profile == .large16 else {
        throw fault("校验期间取消的回退不能覆盖活动模型")
    }
    try active.rollback(access: access)
    guard let restored = active.settings, restored.profile == .original, !restored.syncEnabled,
          restored.runtime == runtime, restored.previous == trial.candidate.installation else {
        throw fault("回退须恢复本机 Base 224 并停用 NAS 同步")
    }
    try active.queries.sync {
        let index = try active.activeIndex()
        let reference = try index.reference(blue, access: access)
        guard reference.bytes.count == 3072, reference.profile == .original,
              try index.rank(shots, query: reference, flag: StopFlag()).photos.first?.id == blue.id else {
            throw fault("回退后的索引或参考图检索不正确")
        }
    }
    print("PASS · enabling sync reuses local Large 256 rows, rollback restores offline 768-D search")
}
