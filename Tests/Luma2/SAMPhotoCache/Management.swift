import AppKit
import Combine

#if !LUMA_TESTING
#error("Use test.sh to isolate preferences, credentials and the library")
#endif

func checkManagement() throws {
    let environment = ProcessInfo.processInfo.environment
    guard let home = environment["CFFIXED_USER_HOME"], environment["HOME"] == home,
          home.hasPrefix("/private/tmp/"), support.path.hasPrefix(home + "/") ||
            support.path.hasPrefix(String(home.dropFirst(8)) + "/") else { throw fault("请使用独立临时目录") }
    NSApplication.shared.setActivationPolicy(.prohibited)
    let folder = fm.temporaryDirectory.appendingPathComponent("management")
    let browser = try Browser(Ratings(folder.appendingPathComponent("ratings.sqlite")))
    let window = NSWindow(contentRect: R(x: 0, y: 0, width: 1010, height: 640),
                          styleMask: [.titled], backing: .buffered, defer: true)
    window.contentView = browser
    browser.list = [photo]
    browser.showPhotoPose(detect: { _ in [] })
    guard browser.convertingPose else { throw fault("应已开始转换") }
    browser.semanticPanel()
    guard browser.convertingPose, browser.workspace == nil, browser.notice.contains("白模") else {
        print("FAIL · 进入管理页不能打断正在转换的照片")
        exit(1)
    }
    browser.cancelPhotoPose()
    print("PASS · 转换中保留选片与任务，提示稍后进入管理页")

    browser.list = []
    let local = cache(library: folder)
    local.store(detections: detections, guide: selected, surface: original) { true }
    local.store(detections: detections, guide: right.guide!, surface: other) { true }
    browser.semanticPanel()
    guard let page = browser.workspace?.tool as? SemanticWorkspace else { throw fault("无图也应能打开管理页") }
    func waitForUsage(_ page: SemanticWorkspace) throws {
        let deadline = Date().addingTimeInterval(3)
        while page.poseCache == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        guard page.poseCache != nil else { throw fault("等待白模用量超时") }
    }
    precondition(page.poseCache == nil, "容量应在后台读取")
    try waitForUsage(page)
    let size = ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .file)
    guard page.poseCache?.summary == "2 份人物网格 · " + size, page.poseCache?.canClear == true,
          browser.current == nil, browser.semantic.settings == nil, !SemanticIndex.exists(in: folder) else {
        throw fault("同图的两份网格应按实际占用显示，无需图像选择或语义索引")
    }
    print("PASS · 空图库未配置语义模型也能按人物查看白模容量")

    var obsolete = false
    let changes = page.$poseCache.sink { if $0?.canClear == false { obsolete = true } }
    page.refreshPoseCache(in: folder.appendingPathComponent("empty"))
    page.refreshPoseCache(in: folder)
    try waitForUsage(page)
    changes.cancel()
    guard !obsolete, page.poseCache?.canClear == true else {
        print("FAIL · 更新期间不能短暂发布过期用量")
        exit(1)
    }
    print("PASS · 重叠查询只显示最后一次用量")

    // The confirmation dialog runs a nested event loop. Recheck on acceptance.
    browser.list = [photo]
    browser.showPhotoPose(detect: { _ in [] })
    var conflict: Result<Void, Error>?
    page.clearPoseCache(in: browser) { conflict = $0 }
    guard case .failure? = conflict, browser.convertingPose, local.detections() == detections else {
        print("FAIL · 确认期间已开始转换，不能清除其白模缓存")
        exit(1)
    }
    browser.cancelPhotoPose()
    browser.list = []
    print("PASS · 二次核对转换状态，忙时拒绝清理")

    let running = StopFlag()
    browser.semanticTask = running
    let generation = browser.analysisGeneration
    try browser.db.set(photo.id, 4)
    let marker = folder.appendingPathComponent("kept.jpg")
    let contents = Data("synthetic original".utf8)
    try contents.write(to: marker)
    var result: Result<Void, Error>?
    page.clearPoseCache(in: browser) { result = $0 }
    browser.list = [photo]
    browser.showPhotoPose(detect: { _ in [] })
    guard result == nil, page.poseCache == nil, !browser.convertingPose, browser.notice.contains("清除白模缓存") else {
        throw fault("清理应在后台完成，期间不能开始新转换")
    }
    try waitForUsage(page)
    guard let result else { throw fault("清理完成后应显示结果") }
    try result.get()
    let saved = try Ratings(browser.db.url)
    guard page.poseCache?.summary == "0 份人物网格 · 0 B", page.poseCache?.canClear == false,
          local.detections() == nil, saved.stars[photo.id] == 4, try Data(contentsOf: marker) == contents,
          browser.analysisGeneration == generation, browser.semanticTask === running, !running.value,
          browser.semantic.settings == nil, !SemanticIndex.exists(in: folder) else {
        throw fault("清除白模后应更新容量，保留原片、评分和其他分析任务")
    }
    print("PASS · 单独清除白模缓存，其他任务与数据保持原样")

    cache(library: folder).store(detections: detections, guide: selected, surface: original) { true }
    browser.semanticPanel()
    let stale = browser.workspace!.tool as! SemanticWorkspace
    try waitForUsage(stale)
    browser.closeWorkspace()
    stale.clearPoseCache(in: browser) { _ in }
    browser.semanticPanel()
    let current = browser.workspace!.tool as! SemanticWorkspace
    try waitForUsage(current)
    guard current.poseCache?.canClear == true, cache(library: folder).detections() == detections else {
        print("FAIL · 退出页面后不能接受旧清理确认")
        exit(1)
    }
    print("PASS · 旧页面清理确认不会影响新页面")

    var outdated = false, duplicate: Result<Void, Error>?
    current.clearPoseCache(in: browser) { _ in outdated = true }
    current.clearPoseCache(in: browser) { duplicate = $0 }
    browser.closeWorkspace()
    browser.semanticPanel()
    let reopened = browser.workspace!.tool as! SemanticWorkspace
    try waitForUsage(reopened)
    guard case .failure? = duplicate, !outdated, reopened.poseCache?.canClear == false else {
        print("FAIL · 重复清理或已关闭工作区的回调不能更新用量")
        exit(1)
    }
    browser.closeWorkspace()
    browser.showPhotoPose(detect: { _ in [] })
    precondition(browser.convertingPose, "已确认清理后离开管理页，完成后应能重新转换")
    browser.cancelPhotoPose()
    print("PASS · 清理中重开管理页时只读新容量，完成后可重新转换")

    cache(library: folder).store(detections: detections, guide: selected, surface: original) { true }
    browser.semanticPanel()
    let all = browser.workspace!.tool as! SemanticWorkspace
    try waitForUsage(all)
    precondition(all.poseCache?.canClear == true)
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
    var failed: Result<Void, Error>?
    all.clearPoseCache(in: browser) { failed = $0 }
    try waitForUsage(all)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    guard case .failure? = failed, all.poseCache?.canClear == true, !browser.clearingPoseCache else {
        throw fault("清理失败应保留实际容量，解除占用并允许重试")
    }
    print("PASS · 只读目录清理失败，保留用量和重试入口")
    var cleanup: Result<Void, Error>?
    browser.clearLocalAnalysis { cleanup = $0 }
    let deadline = Date().addingTimeInterval(3)
    while cleanup == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard let cleanup else { throw fault("等待本机清理超时") }
    try cleanup.get()
    try waitForUsage(all)
    guard all.poseCache?.canClear == false else {
        print("FAIL · 清除本机分析后白模用量未更新")
        exit(1)
    }
    browser.closeWorkspace()
    print("PASS · 原有本机分析清理也刷新白模容量")
}
