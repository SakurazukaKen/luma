import AppKit
import WebKit

// Run as a fresh application process against the original isolated HOME.
// No worker is installed, and no in-memory comparison can survive the launch.
func checkReopenedPhoto(_ browser: Browser) throws {
    var reopened: PosePhotoBridge?
    browser.showPhotoPose(present: { reopened = $0 })
    wait { !browser.convertingPose }
    guard let reopened else {
        expect(false, "新进程无法打开已缓存的单人照片「" + browser.notice + "」")
        return
    }
    let window = PoseWindow()
    guard let panel = window.makePanel(frame: browser.bounds, db: browser.db, photo: reopened),
          let view = panel.contentView as? WKWebView else { throw fault("缺少隔离对照页面") }
    defer { panel.close() }
    wait { view.url != nil && !view.isLoading }
    var passed: Bool?
    view.callAsyncJavaScript("""
        const request = v => webkit.messageHandlers.posePhotoSAM.postMessage(v);
        const one = await request(-1);
        if (one.count !== 1 || !one.surfacePreferred || one.surfaceCached !== true ||
            !one.jpeg || one.direction?.turn !== 'left') return false;
        const mesh = await request({surface:one.index});
        if (mesh?.format !== 'mhr-lod1-v1') return false;
        const buffer = Uint8Array.from(atob(mesh.vertices), c => c.charCodeAt(0)).buffer;
        return new DataView(buffer).getFloat32(0,true) === .5;
        """, arguments: [:], in: nil, in: .page) { result in
        passed = (try? result.get() as? Bool) == true
    }
    wait { passed != nil }
    expect(passed == true, "新进程仍以原来的人物、转头和真实网格自动打开单人照片")
    let source = browser.current!
    browser.notice = ""
    browser.list = [source.identified(nil)]
    browser.sharedSync = StopFlag()
    browser.mac.previousOnly.insert("another-copy")
    RunLoop.main.run(until: Date().addingTimeInterval(2.2))
    browser.sharedSync = nil
    expect(panel.contentView === view && browser.notice.isEmpty,
           "同一副本从浏览版本补齐为已核验画面，跨过定时检查后仍应保留原 SAM 页面")
    browser.list = [source]
    browser.sharedSync = StopFlag()
    browser.sharedSync = nil
    expect(panel.contentView === view && browser.notice.isEmpty, "重新列出同一文件仍保留预览")
}

func checkSurface(_ browser: Browser, worker: URL) throws {
    func expectFailure(_ reason: String, _ scenario: String) {
        browser.notice = ""
        browser.showPhotoPose(present: { _ in expect(false, scenario + "不能展示替代结果") })
        wait { !browser.convertingPose }
        expect(browser.notice.contains("失败") && browser.notice.contains(reason),
               scenario + "应直接显示失败原因，实际提示「" + browser.notice + "」")
    }
    expectFailure("v4", "默认转换缺少三维姿态模型")
    let runtime = support.deletingLastPathComponent().appendingPathComponent("LumaModels/pose-v4/mac")
    let model = runtime.appendingPathComponent("model")
    let assets = model.appendingPathComponent("mhr")
    func expectNoSavedPhoto(_ scenario: String) throws {
        let license = assets.appendingPathComponent("LICENSE.txt")
        try fm.removeItem(at: license)
        expectFailure("MHR", scenario)
        try Data([1]).write(to: license)
    }
    let bin = runtime.appendingPathComponent(".venv/bin")
    for directory in [bin, assets] {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    try fm.copyItem(at: worker, to: bin.appendingPathComponent("python"))
    for name in ["yolox.onnx","rtmpose-m.onnx","sam-3d-body-vith-body.onnx","LICENSE-SAM.txt",
                 "mhr/rig.npz","mhr/lod1.npz"] {
        try Data([1]).write(to: model.appendingPathComponent(name))
    }
    expectFailure("MHR", "默认转换缺少网格许可")
    try Data([1]).write(to: assets.appendingPathComponent("LICENSE.txt"))
    let input = browser.current!.identified(nil)
    func compare(_ excluded: Set<String> = []) throws -> PoseComparison {
        try SemanticIndex.temporaryPoseComparison(on: input, in: browser.db.directory,
            access: AnalysisAccess(folders: excluded), authorized: { true })
    }
    expect(try compare().frame.model == RTMPose.guidedModel, "完整安装时手动单图优先使用 SAM")
    let response = model.appendingPathComponent("response")
    try Data("detect-failed".utf8).write(to: response)
    expectFailure("本机姿势推理失败", "默认三维姿态")
    do {
        _ = try compare([runtime.path])
        expect(false, "不能将运行目录排除当作推理失败")
    } catch { expect(error.localizedDescription.contains("已排除"), "保留运行目录授权检查") }
    let marker = runtime.appendingPathComponent("enabled-v4")
    try Data().write(to: marker)
    expectFailure("本机姿势推理失败", "Finder 标记")
    try fm.removeItem(at: marker)
    defer { prefs.removeObject(forKey: "photoPoseUseSAM3D") }
    for oldChoice in [false, true] {
        prefs.set(oldChoice, forKey: "photoPoseUseSAM3D")
        expectFailure("本机姿势推理失败", "旧版识别偏好")
        expect(prefs.object(forKey: "photoPoseUseSAM3D") as? Bool == oldChoice, "保留旧偏好")
    }
    try fm.removeItem(at: response)
    print("PASS · 旧版识别偏好不能绕过 SAM，推理失败直接报错")
    let access = AnalysisAccess(folders: [])
    expect(RTMPose.surfaceRuntime(access: access) != nil, "本机私有网格目录可用")
    for mode in [0o720, 0o702] {
        try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: assets.path)
        expect(RTMPose.surfaceRuntime(access: access) == nil, "拒绝组或其他用户可写的网格目录")
        expectFailure("MHR", "网格目录权限不安全")
    }
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: assets.path)
    let page = runtime.appendingPathComponent("test.html")
    try Data("<!doctype html><title>Local comparison</title>".utf8).write(to: page)
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    func open(onRevoked: @escaping () -> Void = {}) throws -> PosePhotoBridge {
        var opened: PosePhotoBridge?
        browser.showPhotoPose(present: { opened = $0 })
        wait { !browser.convertingPose }
        guard let bridge = opened else { throw fault("未进入本机三维姿态对照 " + browser.notice) }
        config.userContentController.removeAllScriptMessageHandlers()
        config.userContentController.addScriptMessageHandler(bridge, contentWorld: .page, name: bridge.handlerName)
        bridge.install(page: page, onRevoked: onRevoked)
        return bridge
    }
    let launches = model.appendingPathComponent("launches")
    try Data().write(to: launches)
    func runs() throws -> [String] {
        try String(contentsOf: launches, encoding: .utf8).split(separator: "\n").map { String($0.prefix { $0 != " " }) }
    }
    func lastPhotoWork() throws -> String {
        let last = try String(contentsOf: launches, encoding: .utf8).split(separator: "\n").last!
        expect(last.hasPrefix("photo "), "最近一次启动应为单图会话")
        return String(last.dropFirst("photo ".count))
    }
    // Simulate a mounted copy whose shared inventory is still being checked.
    // The hidden toolbar can surface the worker's failure without ordering a panel.
    let localPhoto = browser.current!
    var sharedPhoto = localPhoto.identified(nil)
    sharedPhoto.sharedRevision = 1
    sharedPhoto.sharedDigests = [sharedPhoto.main: sharedPhoto.frameVersion!]
    browser.list = [sharedPhoto]
    browser.notice = ""
    browser.sharedSync = StopFlag()
    try Data("detect-failed".utf8).write(to: response)
    clickPhotoPose()
    expect(browser.convertingPose && browser.notice.isEmpty, "共享副本核对中点击一次应保留请求，实际提示「\(browser.notice)」")
    clickPhotoPose()
    browser.sharedSync = nil
    browser.sharedSync = StopFlag()
    clickPhotoPose()
    RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    expect(try runs().isEmpty && browser.convertingPose && browser.notice.isEmpty, "未核实前不得读取共享原片或启动识别")
    browser.sharedSync = nil
    browser.sharedSync = nil
    wait { !browser.convertingPose }
    expect(try runs() == ["photo"] && browser.notice.contains("本机姿势推理失败"),
           "停止的请求不能复活，第二次请求应自动接续一次并显示实际失败原因「\(browser.notice)」")
    let started = model.appendingPathComponent("started")
    try Data("held-detect".utf8).write(to: response)
    browser.notice = ""
    var presentations = [PosePhotoBridge]()
    browser.showPhotoPose(present: { presentations.append($0) })
    wait { fm.fileExists(atPath: started.path) }
    browser.sharedSync = StopFlag()
    try fm.removeItem(at: started)
    RunLoop.main.run(until: Date().addingTimeInterval(0.25))
    expect(browser.convertingPose && presentations.isEmpty && browser.notice.isEmpty,
           "识别回包后应等待共享核对再展示，实际提示「\(browser.notice)」")
    browser.sharedSync = nil
    browser.sharedSourceConnected()
    browser.sharedSync = nil
    wait { !browser.convertingPose }
    expect(try runs() == ["photo", "photo"] && presentations.count == 1 && browser.notice.isEmpty,
           "重新连接后自动展示原请求且不重复识别，实际提示「\(browser.notice)」")
    presentations.first?.stop()
    print("PASS · 识别中共享核对，推理先结束时等待并接续一次")
    browser.list = [localPhoto]
    browser.notice = ""
    try fm.removeItem(at: response)
    try Data().write(to: launches)
    print("PASS · 真实工具栏在共享副本等待期间可停止，连续核对完成后仅提交一次")
    browser.list = [sharedPhoto]
    var bridge = try open()
    // Observe lifetime without retaining the worker or its pipes. The
    // preview stays open after its final model response.
    func pendingSession() -> RTMPose.PhotoSession? {
        (Mirror(reflecting: bridge).descendant("manualSAM") as? PoseComparison.ManualSAM)?.pending
    }
    let view = WKWebView(frame: .zero, configuration: config)
    defer { bridge.stop() }
    view.loadFileURL(page, allowingReadAccessTo: runtime)
    wait { view.url != nil && !view.isLoading }
    func check(_ script: String, _ reason: String, during: () -> Void = {}) {
        var passed: Bool?
        view.callAsyncJavaScript("const request = x => webkit.messageHandlers.posePhotoSAM.postMessage(x); " + script,
                                 arguments: [:], in: nil, in: .page) { result in
            if case .failure(let error) = result { print(error.localizedDescription) }
            passed = (try? result.get() as? Bool) == true
        }
        during()
        wait { passed != nil }
        expect(passed == true, reason)
    }
    func canSave() -> Bool {
        var approved: Bool?
        bridge.checkOutput { approved = $0 }
        wait { approved != nil }
        return approved == true
    }
    try Data("held-mesh".utf8).write(to: response)
    check("return (await request(2)).surfacePreferred === true", "选择共享副本右侧人物")
    check("return (await request({surface:2}))?.format === 'mhr-lod1-v1'", "核对晚于生成完成时自动交付原请求") {
        wait { fm.fileExists(atPath: started.path) }
        browser.sharedSync = StopFlag()
        try! fm.removeItem(at: started)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        browser.sharedSync = nil
        browser.sharedSync = nil
    }
    expect(try runs() == ["photo"], "共享副本核对通过无需再次启动推理进程")
    bridge.stop()
    print("PASS · 生成中核对，先到的网格只交付一次")
    try fm.removeItem(at: response)
    try Data().write(to: launches)
    browser.list = [localPhoto]
    bridge = try open()
    expect(!canSave(), "选人前禁用另存和导出")
    check("""
        const projection = await request(-1);
        return projection.count === 3 && projection.index === 0 && projection.surfaceAvailable === true &&
            projection.jpeg && !projection.surfacePreferred && !('vertices' in projection) && !('faces' in projection) &&
            await request({surface:0}) === null;
        """, "多人默认序号不能代替用户选人，选人时不附带网格")
    check("""
        try { await request(false); return false; } catch {}
        return await request({surface:0}) === null;
        """, "布尔值不能代替用户明确选择第一人")
    check("""
        const person = await request(0);
        if (person.index !== 0 || person.surfacePreferred !== true || 'surfaceCached' in person) return false;
        const surface = await request({surface:0});
        if (!surface || surface.format !== 'mhr-lod1-v1') return false;
        const points = Uint8Array.from(atob(surface.vertices), c => c.charCodeAt(0));
        return Math.abs(new DataView(points.buffer).getFloat32(0,true) - .2) < 1e-6;
        """, "明确选择第一人后按真实排序加载左侧人物")
    let firstRun = try runs()
    expect(firstRun == ["photo"], "首次识别及选人生成应只启动一个本机进程，实际 \(firstRun)")
    let firstWork = try lastPhotoWork()
    expect(fm.fileExists(atPath: firstWork), "需要继续等待另一名可选人物")
    print("PASS · 照片识别和首次选人生成共用同一个本机进程")
    check("""
        const projection = await request(1);
        return !('surfaceAvailable' in projection) && !projection.surfacePreferred &&
            projection.surfaceUnavailable === "guide";
        """, "无三维引导的人物不提供网格并说明原因")
    try fm.removeItem(at: assets.appendingPathComponent("LICENSE.txt"))
    check("""
        const first = await request(-1);
        return first.count === 3 && first.index === 0 && !first.surfaceAvailable &&
            !first.surfacePreferred && first.surfaceUnavailable === "resources";
        """, "多人首位缺少网格资源时直接说明原因，不代替用户选人")
    check("""
        const projection = await request(2);
        return !('surfaceAvailable' in projection) && !projection.surfacePreferred &&
            projection.surfaceUnavailable === "resources";
        """, "缺少本机许可时仍可切人并提示网格资源不可用")
    wait { !fm.fileExists(atPath: firstWork) }
    print("PASS · 临时三维引导和本地资源共同决定当前人物能否请求原生网格")
    bridge.stop()
    browser.sharedSync = StopFlag()
    guard let reopened = try? open() else {
        expect(false, "本机旧版只读副本已有网格，缺少模型仍应打开，实际提示「\(browser.notice)」")
        return
    }
    bridge = reopened
    browser.localAIExcluded = [model.appendingPathComponent("other").path]
    check("""
        const group = await request(-1);
        if (group.count !== 3 || group.surfacePreferred || 'surfaceCached' in group ||
            await request({surface:0}) !== null) return false;
        const person = await request(0);
        if (!person.surfacePreferred || !person.surfaceAvailable || person.surfaceCached !== true) return false;
        const surface = await request({surface:0});
        if (surface?.format !== 'mhr-lod1-v1') return false;
        const points = Uint8Array.from(atob(surface.vertices), c => c.charCodeAt(0));
        return Math.abs(new DataView(points.buffer).getFloat32(0,true) - .2) < 1e-6;
        """, "重开同一图仍需主动选人，选中左侧人物后可直接使用已核对的原生网格")
    check("""
        const other = await request(2);
        return other.surfaceUnavailable === 'resources' && !other.surfacePreferred && !('surfaceCached' in other) &&
            await request({surface:2}) === null;
        """, "未缓存的人物不能借用同一图中另一人的网格")
    expect(try runs() == firstRun && !SemanticIndex.exists(in: browser.db.directory),
           "无模型重开时不启动推理进程或普通分析索引")
    browser.localAIExcluded = []
    browser.sharedSync = nil
    let unrelatedIndex = try SemanticIndex(directory: browser.db.directory)
    try unrelatedIndex.remove(.semantic, sources: ["other-photo"])
    check("""
        const person = await request(0);
        return person.surfaceCached === true && (await request({surface:0}))?.format === 'mhr-lod1-v1';
        """, "无关照片清理语义索引后仍可直接读取当前人物的缓存")
    print("PASS · 已授权本机只读副本重开无需模型，仍按所选人物区分网格")
    try Data([1]).write(to: assets.appendingPathComponent("LICENSE.txt"))
    check("""
        const person = await request(2);
        if (person.surfacePreferred !== true || 'surfaceCached' in person) return false;
        if (await request({surface:0}) !== null) return false;
        const surface = await request({surface:2});
        if (!surface || Object.keys(surface).sort().join() !== "faces,format,height,vertices,width" ||
            surface.format !== "mhr-lod1-v1" || surface.width !== 512 || surface.height !== 512 ||
            atob(surface.faces).length !== 221244) return false;
        const points = Uint8Array.from(atob(surface.vertices), c => c.charCodeAt(0));
        return points.length === 221268 && Math.abs(new DataView(points.buffer).getFloat32(0,true) - .8) < 1e-6;
        """, "仅当前选中的画面右侧人物可以请求同一三维引导对应的网格")
    expect(try runs() == ["photo", "surface"], "重开后改选未生成的人物仅需一次单人生成")
    check("""
        for (const [index, expected] of [[0,.2],[2,.8]]) {
            const person = await request(index);
            if (!person.surfacePreferred || person.surfaceCached !== true) return false;
            const mesh = await request({surface:index});
            const data = Uint8Array.from(atob(mesh.vertices), c => c.charCodeAt(0));
            if (Math.abs(new DataView(data.buffer).getFloat32(0,true) - expected) > 1e-6) return false;
        }
        return true;
        """, "切回两名已生成的人物仍各自使用正确的原生网格")
    expect(try runs() == ["photo", "surface"], "模型可用时仍优先命中人物缓存")
    print("PASS · 已显示的排序结果选人，单独请求原生网格")
    expect(!canSave(), "原生网格不能另存或导出")
    check("return await request({cancelSurface:true}) === true", "取消并释放原生网格")
    expect(!canSave(), "取消后仍然禁止另存或导出")

    bridge.stop()
    try SAMPhotoCache.clear(in: browser.db.directory)
    try Data("pair".utf8).write(to: response)
    let baseline = try runs()
    bridge = try open()
    expect(pendingSession() != nil, "合照识别后应保留选人会话")
    let work = try lastPhotoWork()
    check("""
        const group = await request(-1);
        return group.count === 2 && !group.surfacePreferred && await request({surface:1}) === null;
        """, "多人时不能为默认候选预生成网格")
    for (index, cached) in [(1, false), (0, false), (1, true)] {
        check("""
            const index = \(index), person = await request(index);
            if (!person.surfacePreferred || !!person.surfaceCached !== \(cached)) return false;
            if (await request({surface:1-index}) !== null) return false;
            const mesh = await request({surface:index});
            if (!mesh || 'more' in mesh) return false;
            const points = Uint8Array.from(atob(mesh.vertices), c => c.charCodeAt(0));
            return Math.abs(new DataView(points.buffer).getFloat32(0,true) - (index ? .8 : .2)) < 1e-6;
            """, "同一窗口切换到第 \(index + 1) 人须匹配所选人物，已生成的人物优先读缓存")
        let usage = try SAMPhotoCache.usage(in: browser.db.directory)
        expect(usage.people == (index == 1 && !cached ? 1 : 2), "只保存请求过的人物")
        expect(try runs() == baseline + ["photo"], "切换第二人无需另起推理进程")
        if index == 1 && !cached {
            expect(pendingSession()?.available == true, "仍有一人可选时应保留同一会话")
        } else {
            expect(pendingSession() == nil, "合照最后一人网格交付后应释放会话及管道，无需关窗")
        }
        if index == 0 { wait { !fm.fileExists(atPath: work) } }
    }
    bridge.stop()
    try fm.removeItem(at: response)
    print("PASS · 合照窗口右、左、右依次选人只启动一个进程，最后一人解码后释放，重选优先读缓存")

    // Isolate deliberately broken worker replies from the good result above.
    // Reopen so every assertion exercises the actual process boundary.
    bridge.stop()
    try SAMPhotoCache.clear(in: browser.db.directory)
    try expectNoSavedPhoto("清理后不能以旧的识别结果重新打开照片")
    bridge = try open()
    check("return (await request(2)).surfacePreferred === true", "清理后重新选择右侧人物")
    for mode in ["extra", "wrong", "frame", "encoding", "short", "nonfinite", "behind", "depth", "outlier",
                 "scale", "badFace", "unavailable", "failed"] {
        try Data(mode.utf8).write(to: response)
        check("return await request({surface:2}) === null", "拒绝不完整或无效的原生网格 \(mode)")
    }
    try fm.removeItem(at: response)
    check("return (await request({surface:2})).format === 'mhr-lod1-v1'", "同一人物失败后仍可重试")
    print("PASS · 不转发无关字段和无效几何，进程失败可重试")
    check("return await request({cancelSurface:true}) === true", "主动清理重试后的网格")
    bridge.stop()
    try SAMPhotoCache.clear(in: browser.db.directory)
    bridge = try open()
    func interrupt(_ action: () -> Void) throws {
        try Data("slow".utf8).write(to: response)
        check("return (await request(2)).surfaceAvailable === true", "重新选择有三维引导的人物")
        check("return await request({surface:2}) === null", "旧请求须以空值结束") {
            wait { fm.fileExists(atPath: started.path) }
            let scratch = try! String(contentsOf: started, encoding: .utf8)
            expect(fm.fileExists(atPath: scratch), "生成进程在隔离目录运行")
            let start = Date()
            expect(!canSave(), "生成中禁止输出")
            action()
            wait { !fm.fileExists(atPath: scratch) }
            expect(Date().timeIntervalSince(start) < 3, "取消应终止进程，无需等生成完成")
        }
        try fm.removeItem(at: started)
        try fm.removeItem(at: response)
        expect(!canSave(), "中止生成后也不能另存或导出")
    }
    try interrupt { check("return await request({cancelSurface:true}) === true", "后台生成时能立即取消") }
    let afterCancel = try runs()
    check("return await request({surface:2}) === null", "停止后迟到的生成请求不能重新取得旧人物网格")
    expect(try runs() == afterCancel, "迟到请求不得重新启动进程")
    try interrupt { check("return (await request(0)).index === 0", "后台生成时能立即切人") }
    check("return await request({surface:2}) === null", "切人后不能取回旧网格")
    try interrupt { check("return await request(-2) === true", "离开对照取消生成") }
    check("return await request({surface:2}) === null", "释放后不能再获取网格")
    bridge.stop()
    try expectNoSavedPhoto("取消、切人和退出的结果不能被缓存")
    print("PASS · 取消和切人立即停止生成、清理临时目录，不开放输出")
    try Data("single".utf8).write(to: response)
    bridge = try open()
    expect(pendingSession() != nil, "单人识别后应先有可用会话")
    check("""
        const first = await request(-1);
        if (first.count !== 1 || first.index !== 0 || !first.surfacePreferred || !first.surfaceAvailable ||
            first.direction?.turn !== 'left' || 'gaze' in first.direction) return false;
        return (await request({surface:first.index}))?.format === 'mhr-lod1-v1';
        """, "单人首屏可直接取网格，保留 SAM 转头且不增加系统视线")
    expect(pendingSession() == nil, "单人网格交付后应释放会话及管道，无需关窗")
    bridge.stop()
    print("PASS · 单人无需再次选人，直接请求当前人物的网格")
    let offline = runtime.appendingPathComponent("offline")
    try fm.moveItem(at: model, to: offline)
    let restart = Process()
    restart.executableURL = file(CommandLine.arguments[0])
    restart.arguments = ["--reopen"]
    try restart.run()
    wait { !restart.isRunning }
    try fm.moveItem(at: offline, to: model)
    expect(restart.terminationStatus == 0, "临时目录移除测试模型后，新进程仍能读取已生成的网格")
    print("PASS · 新进程无模型，旧副本按原转头和网格直接重开")
    try SAMPhotoCache.clear(in: browser.db.directory)
    try Data("first-unguided".utf8).write(to: response)
    bridge = try open()
    check("""
        const first = await request(-1);
        return first.count === 3 && first.index === 0 && !first.surfaceAvailable &&
            !first.surfacePreferred && first.surfaceUnavailable === "guide";
        """, "多人首位缺少三维引导时直接说明原因，不改选其他有引导的人物")
    let scratch = try lastPhotoWork()
    expect(fm.fileExists(atPath: scratch), "初次多人物识别后保留选人会话")
    check("return await request({cancelSurface:true}) === true", "选人之前允许主动取消")
    wait { !fm.fileExists(atPath: scratch) }
    bridge.stop()
    try expectNoSavedPhoto("没有选人时不能保存识别结果")
    print("PASS · 未选人时取消释放等待进程，清理和取消后都不能复用旧结果")
    try fm.removeItem(at: response)
    let previous = browser.list
    defer { browser.list = previous }
    // The displayed JPEG is the only source of camera metadata. Exercise
    // both fresh and already identified copies through the normal Mac bridge.
    func tagged(_ focal: Int) -> Data {
        let bytes = NSMutableData()
        let dst = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil)!
        let exif: [CFString: Any] = [kCGImagePropertyExifFocalLenIn35mmFilm: focal, kCGImagePropertyExifFocalLength: 24]
        CGImageDestinationAddImage(dst, bitmap.cgImage!, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
        precondition(CGImageDestinationFinalize(dst))
        return bytes as Data
    }
    for hasLens in [true, false] {
        let temp = dir(env["TMPDIR"]!).appendingPathComponent(hasLens ? "with-lens" : "no-lens")
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        try tagged(135).write(to: temp.appendingPathComponent("pair.ARW"))
        try (hasLens ? tagged(85) : jpg).write(to: temp.appendingPathComponent("pair.JPG"))
        let source = try SourceFolder(root: temp.path, relative: "", flag: StopFlag()).photos[0]
        expect(source.paired && source.needsIdentity, "测试副本须为待核验配对")
        if hasLens { try Data("focal".utf8).write(to: response) }
        for selected in [source, source.identified(nil)] {
            browser.list = [selected]
            bridge = try open()
            check("""
                const sameLens = item => \(hasLens ? "item.focal35 === 85" : "!('focal35' in item)");
                const first = await request(-1);
                if (!sameLens(first) || !first.jpeg || first.count !== 3 || first.surfacePreferred ||
                    await request({surface:first.index}) !== null) return false;
                if (!sameLens(await request(0)) || !sameLens(await request(2))) return false;
                if (await request({surface:2, focal35:50}) !== null) return false;
                const result = await request({surface:2});
                return result?.format === "mhr-lod1-v1" && !("focal35" in result) && await request(-2);
                """, "两次调用沿用展示 JPEG 的等效焦距，缺值不向 RAW 借用")
            expect(!canSave(), "带焦距和无焦距的单图对照释放后仍禁止输出")
            bridge.stop()
        }
        guard hasLens else { continue }
        let jpeg = temp.appendingPathComponent("pair.JPG")
        let alternate = tagged(50)
        func decodeLens(_ data: Data) throws -> AnalysisInput {
            try AnalysisAccess.decodeInput(name: "pair.JPG", verified: data, raw: false, jpeg: true, forPhotoPose: true)!
        }
        let before = try decodeLens(Data(contentsOf: jpeg)), after = try decodeLens(alternate)
        expect(before.version == after.version && before.focal35 == 85 && after.focal35 == 50,
               "替换只改变等效焦距，正向画面完全相同")
        // Some older copies arrive with verified digests but no browsing key.
        // A JPEG-only reread would miss this same-stamp RAW replacement.
        let raw = temp.appendingPathComponent("pair.ARW")
        let oldPair = assemble([["", "pair.ARW", "pair.JPG"]], root: temp.path)[0].identified(nil)
        expect(oldPair.browseVersion == nil && oldPair.frameVersion != nil, "已核验但无本地浏览版本的旧副本")
        browser.list = [oldPair]
        let oldBytes = try Data(contentsOf: raw)
        try overwriteKeepingStamp(raw)
        browser.notice = ""
        browser.showPhotoPose(present: { _ in expect(false, "只换 RAW 也不得打开旧版缓存") })
        wait { !browser.convertingPose }
        expect(browser.notice.contains("变化"), "配对 RAW 原位变化须阻断缓存命中")
        try overwriteKeepingStamp(raw, with: oldBytes)
        let originalJPEG = try Data(contentsOf: jpeg)
        try overwriteKeepingStamp(jpeg, with: alternate)
        browser.list = try SourceFolder(root: temp.path, relative: "", flag: StopFlag()).photos
        try expectNoSavedPhoto("像素相同时也不能给 50 mm 的照片使用 85 mm 的缓存")
        try overwriteKeepingStamp(jpeg, with: originalJPEG)
        let restored = try SourceFolder(root: temp.path, relative: "", flag: StopFlag()).photos[0]
        print("PASS · 无浏览版本的已核验 RAW 和同像素不同焦距的 JPEG 都不能套用旧缓存")
        // Pause the model after its approved request has arrived. The same
        // valid response must be dropped if the lens changed during inference.
        try Data("held-focal".utf8).write(to: response)
        for change in [false, true] {
            try SAMPhotoCache.clear(in: browser.db.directory)
            browser.list = [restored.identified(nil)]
            var endings = 0
            bridge = try open { endings += 1 }
            check("return (await request(2)).focal35 === 85", "生成前仍以 85 mm 为准")
            check("""
                const mesh = await request({surface:2});
                return \(change ? "mesh === null" : "mesh?.format === 'mhr-lod1-v1'");
                """, "原图焦距变化时丢弃生成中的网格，未变化时正常交付") {
                wait { fm.fileExists(atPath: started.path) }
                if change { try! overwriteKeepingStamp(jpeg, with: alternate) }
                try! fm.removeItem(at: started)
            }
            expect(endings == (change ? 1 : 0), "一旦核实焦距变化就应结束展示，不能先报生成失败再重复提示")
            bridge.stop()
        }
        try overwriteKeepingStamp(jpeg, with: originalJPEG)
        browser.list = try SourceFolder(root: temp.path, relative: "", flag: StopFlag()).photos
        try expectNoSavedPhoto("生成中焦距变化后不保存旧画面的识别或网格")
        var shared = oldPair
        shared.sharedRevision = 2
        shared.sharedDigests = [shared.main: oldPair.evidence!.digest, "pair.JPG": oldPair.pairedDigest!]
        shared.evidence = PhotoEvidence(digest: oldPair.evidence!.digest, stamp: nil, changeSeconds: -1, changeNanos: -1)
        browser.list = [shared]
        try Data("focal".utf8).write(to: response)
        var ended = 0
        bridge = try open { ended += 1 }
        check("""
            return (await request(2)).focal35 === 85 && (await request({surface:2})).format === 'mhr-lod1-v1';
            """, "共享清单无本机浏览记录时可查看原 85 mm 网格")
        RunLoop.main.run(until: Date().addingTimeInterval(2.2))
        expect(ended == 0, "未变化的共享网格保持展示")
        try overwriteKeepingStamp(jpeg, with: alternate)
        RunLoop.main.run(until: Date().addingTimeInterval(4.2))
        expect(ended == 1, "共享副本同路径和时间戳原位修改焦距后，已展示的网格必须只结束一次")
        bridge.stop()
        try fm.removeItem(at: response)
        print("PASS · 共享副本原位改焦距会停用已展示网格")
        print("PASS · SAM 生成期间同像素 JPEG 原位改焦距，回读拒绝旧网格")
    }
    print("PASS · 首次核验和已核验配对的焦距在识别、对照及网格请求中一致")
    let folder = dir(env["TMPDIR"]!).appendingPathComponent("surface-tests")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let photo = folder.appendingPathComponent("one.jpg")
    try jpg.write(to: photo)
    try jpg.write(to: folder.appendingPathComponent("two.jpg"))
    browser.list = try SourceFolder(root: folder.path, relative: "", flag: StopFlag()).photos
    let fresh = browser.list[0], identified = fresh.identified(nil)
    expect(fresh.needsIdentity && !identified.needsIdentity, "首次和已核验的测试照片")
    try Data("slow-detect".utf8).write(to: response)
    for selected in [fresh, identified] {
        browser.list[0] = selected
        browser.showPhotoPose(present: { _ in expect(false, "已取消的推理不能继续打开对照") })
        wait { fm.fileExists(atPath: started.path) }
        let scratch = try String(contentsOf: started, encoding: .utf8)
        expect(fm.fileExists(atPath: scratch) && browser.convertingPose, "隔离的 SAM 识别进程正在读取合成画面")
        let start = Date()
        if selected.needsIdentity { browser.cancelPhotoPose() } else { browser.select(1) }
        expect(!browser.convertingPose, "停止或切图后立即结束识别状态")
        // The runtime removes this directory only after waitUntilExit().
        wait { !fm.fileExists(atPath: scratch) }
        expect(Date().timeIntervalSince(start) < 3, "停止或切图须终止识别子进程，不能只丢弃结果")
        try fm.removeItem(at: started)
        browser.select(0)
    }
    browser.list[0] = fresh
    browser.notice = ""
    browser.showPhotoPose(present: { _ in expect(false, "短暂撤销后不能恢复之前的识别") })
    wait { fm.fileExists(atPath: started.path) }
    let revokedWork = try String(contentsOf: started, encoding: .utf8)
    browser.localAIExcluded = [folder.path]
    browser.localAIExcluded = []
    expect(!browser.convertingPose && browser.notice.contains("排除 AI") && browser.notice.contains("选择"),
           "明确排除当前文件夹时立即停止识别，提示重新选择，实际「\(browser.notice)」")
    wait { !fm.fileExists(atPath: revokedWork) }
    try fm.removeItem(at: started)
    try fm.removeItem(at: response)
    print("PASS · 首次核验中停止、已核验后切图均终止 SAM 识别子进程")
    // Cancellation may arrive just as the final frame check succeeds.
    let selection = try PhotoPoseSelection(fresh, in: browser)
    let flag = StopFlag()
    do {
        _ = try SemanticIndex.preparePhotoPose(selection, previous: RatingSnapshot(browser.db), flag: flag,
            in: browser.db.directory, detect: { _ in
                expect(false, "已停止的画面不能再交给识别器")
                return []
            }, authorized: { verified in
                if verified != nil { flag.stop() }
                return selection.access
            })
        expect(false, "识别启动前停止不能产生结果")
    } catch { expect(flag.value && error.localizedDescription.contains("停止"), "启动前停止须中止识别") }
    print("PASS · 画面核验与识别启动之间收到停止时不再交付画面")
    bridge = try open()
    try interrupt {
        browser.select(1)
        browser.select(0)
    }
    bridge = try open()
    try interrupt {
        browser.localAIExcluded = [folder.path]
        browser.localAIExcluded = []
    }
    bridge = try open()
    try interrupt { bridge.stop() }
    bridge = try open()
    try interrupt { browser.stopSemanticAnalysis() }
    let verified = browser.current!.identified(nil)
    guard let frame = browser.db.annotationFrame(verified) else { throw fault("缺少测试画面") }
    // Save a look through the independent viewer. The quick viewer is
    // allowed to read its appearance, never the character or the library.
    do {
        let window = PoseWindow()
        guard let panel = window.makePanel(frame: browser.bounds, db: browser.db),
              let demo = panel.contentView as? WKWebView else { throw fault("未打开独立演示") }
        defer { panel.close() }
        wait { demo.url != nil && !demo.isLoading }
        var saved: Bool?
        demo.callAsyncJavaScript("""
            const h = webkit.messageHandlers;
            if (h.posePhotoSAM || !h.customPoses || !h.poseHair || !h.poseExport) return false;
            return await h.poseLooks.postMessage({selected:'雨',looks:[{name:'雨',figure:'sam',hair:'bun',face:'lady'}]});
            """, arguments: [:], in: nil, in: .page) { result in
                saved = (try? result.get() as? Bool) == true
            }
        wait { saved != nil }
        expect(saved == true, "独立演示保留原有角色搭配和输出接口")
    }
    try browser.db.cosLibrary.add(CosEntry(id: "rain", type: .character, name: "雨"))
    var person = Occurrence(frame: frame, box: [0.66, 0.14, 0.94, 0.86], role: .primary,
                            cos: CosSelection(character: "rain"))
    let edit = try browser.db.savePerson(person, on: verified)
    bridge = try open()
    check("""
        const suggested = await request(-1);
        if (suggested.index !== 2 || suggested.surfacePreferred || await request({surface:2}) !== null) return false;
        const person = await request(2), other = await request(0);
        return !('character' in person) && !('character' in suggested) && !('look' in other) &&
            person.look?.hair === 'bun' && person.look.face === 'lady' &&
            Object.keys(person.look).sort().join() === 'face,figure,hair';
        """, "已确认角色仅传匹配人物的外观，主角标记不能代替多人选择")
    print("PASS · 原有搭配只读用于匹配角色，不传角色名或切到其他人的搭配")
    try interrupt {
        person.role = .ignored
        _ = try! browser.db.savePerson(person, on: verified, replacing: edit)
    }
    bridge = try open()
    check("return (await request(-1)).count === 2 && await request({surface:2}) === null",
          "重新识别后隐藏已忽略的人物，不复用旧序号")
    bridge.stop()
    person.role = .primary
    _ = try browser.db.savePerson(person, on: verified, replacing: browser.db.people(on: verified).first)
    bridge = try open()
    try interrupt { try! overwriteKeepingStamp(photo) }
    print("PASS · 换图、撤权、关闭、清理、人物变化和原位替换后不能恢复旧网格")
}
