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
        setup.select(root: runtime)
    }
    guard let operation = setup.operation, operation.target.profile == .gemma560,
          operation.target.runtime == runtime else { throw fault("无法发现独立的 Gemma 560 运行环境") }
    let service = SemanticService(directory: base, resources: resources)
    let trusted = try operation.verify(resources: resources, access: access)
    let denied = AnalysisAccess(folders: [runtime.path])
    guard service.settings == nil, (try? trusted.enable(service, access: denied)) == nil else {
        throw fault("启用时须再次核对当前授权")
    }
    try trusted.enable(service, access: access)
    guard var settings = service.settings, settings.profile == .gemma560, !settings.syncEnabled,
          (try? service.progress()) == nil else { throw fault("Gemma 的独立启用失败") }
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
}
