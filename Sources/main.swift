import AppKit
#if LUMA2
import Network
#endif

final class Main: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var browser: Browser!
    #if LUMA2
    private let worker = MacWorkerController.shared
    private let network = NWPathMonitor()
    private var inputMonitor: Any?

    private func startIdleWorker() {
        // Observe only this app's events. No keys, coordinates or photo IDs
        // are recorded, and the main thread never waits for the worker.
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .magnify, .rotate, .swipe
        ]) { [weak self] event in
            guard let self, worker.status.running, let browser, let window else { return event }
            let inGallery = (event.window ?? NSApp.keyWindow) === window && !(browser.workspace?.tool is TaskWorkspace)
            let main = browser.workspace == nil
            let input = MacWorkerInput(gallery: inGallery, taskButton: main ? browser.taskButton : .zero,
                taskTab: main ? browser.inspectorTasksTab : .zero,
                tasks: main ? browser.sidebarTaskButton : .zero)
            let selecting = event.type == .keyDown
                ? input.key(event.keyCode, command: event.modifierFlags.contains(.command))
                : inGallery && input.pointer(at: browser.convert(event.locationInWindow, from: nil))
            if selecting { worker.activity.editing() }
            return event
        }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, worker.status.running, let browser else { return }
            if browser.convertingPose || browser.searching {
                worker.activity.editing()
            }
        }
        worker.start()
    }

    private func stopIdleWorker(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        guard worker.status.running else { return .terminateNow }
        // Allow an in-flight lease to be returned, but an unreachable NAS
        // must not hold the app open. The child process is stopped separately.
        var answered = false
        func finish() {
            guard !answered else { return }
            answered = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        let deadline = Timer(timeInterval: 0.8, repeats: false) { _ in finish() }
        RunLoop.main.add(deadline, forMode: .modalPanel)
        RunLoop.main.add(deadline, forMode: .default)
        worker.shutdown {
            deadline.invalidate()
            finish()
        }
        return .terminateLater
    }
    #endif
    #if !LUMA2
    private lazy var photoPoseMenu = PhotoPoseMenu(
        busy: { [weak self] in self?.browser?.convertingPose == true },
        notice: { [weak self] in self?.browser?.toast($0) })
    #endif
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        #if LUMA2
        LibrarySettings.inheritSourceIfNeeded()
        #endif
        do { browser = try Browser(Ratings(support.appendingPathComponent("ratings.sqlite"))) } catch {
            NSAlert(error: error).runModal()
            NSApp.terminate(nil)
            return
        }
        setupMenus()
        let screen = NSScreen.main?.visibleFrame ?? R(x: 0, y: 0, width: 1440, height: 900)
        let r = R(x: 0, y: 0, width: min(1560, screen.width * 0.93), height: min(1080, screen.height * 0.92))
        window = NSWindow(
            contentRect: r, styleMask: [.titled, .fullSizeContentView, .resizable, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = applicationName
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = bg
        window.minSize = NSSize(width: 1010, height: 640)
        window.contentView = browser
        window.delegate = self
        window.isMovableByWindowBackground = false
        window.acceptsMouseMovedEvents = true
        window.center()
        window.setFrameAutosaveName(applicationFolder + "Browser")
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(browser)
        NSApp.activate(ignoringOtherApps: true)
        #if LUMA_PREVIEW
        showPreview(browser)
        #else
        browser.startLibrary()
        #if LUMA2
        startIdleWorker()
        browser.refreshTaskBadge()
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.browser?.refreshTaskBadge()
        }
        network.pathUpdateHandler = { [weak self] path in
            if path.status == .satisfied { self?.browser?.resumePairedLibrary() }
        }
        network.start(queue: .main)
        #endif
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.browser?.pollProtection()
            if let browser = self?.browser, !browser.singlePhoto { browser.catalogSync.run(browser) }
        }
        #endif
    }
    #if LUMA_PREVIEW
    private func showPreview(_ next: Browser) {
        browser = next
        next.replacePreview = { [weak self] next in self?.showPreview(next) }
        window.contentView = next
        window.makeFirstResponder(next)
        next.pipe.source = next.root
        next.load(true, checkShared: false)
    }
    #endif
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if browser.copying != nil {
            browser.toast("请先停止或等待传输完成")
            return false
        }
        browser.catalogSync.cancel()
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if browser?.copying != nil {
            browser.toast("请先停止或等待传输完成")
            return .terminateCancel
        }
        browser?.catalogSync.cancel()
        if browser?.semantic.settings?.continueAfterExit != true { browser?.stopSemanticAnalysis() }
        #if LUMA2
        return stopIdleWorker(sender)
        #else
        return .terminateNow
        #endif
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func setupMenus() {
        let bar = NSMenu()
        func group(_ name: String) -> NSMenu {
            let m = NSMenu(title: name)
            let item = bar.addItem(withTitle: name, action: nil, keyEquivalent: "")
            item.submenu = m
            return m
        }
        func add(
            _ menu: NSMenu, _ title: String, _ key: String, _ code: Int,
            _ modifiers: NSEvent.ModifierFlags = .command
        ) {
            let item = menu.addItem(withTitle: title, action: #selector(act(_:)), keyEquivalent: key)
            item.tag = code
            item.target = self
            item.keyEquivalentModifierMask = modifiers
        }
        let app = group(applicationName)
        app.addItem(
            withTitle: "关于 " + applicationName, action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: "")
        add(app, "设置…", ",", 21)
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 " + applicationName, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "退出 " + applicationName, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let library = group("图库")
        add(library, "照片转白模", "p", 91, [.command, .shift])
        #if !LUMA2
        library.addItem(withTitle: photoPoseMenu.menu.title, action: nil, keyEquivalent: "")
            .submenu = photoPoseMenu.menu
        #endif
        add(library, "白模独立演示", "", 82)
        add(library, "摄影相似检索…", "", 86)
        add(library, "姿势参考库…", "", 87)
        #if LUMA2
        add(library, "提前执行分析…", "", 169)
        add(library, "全部人脸管理", "", 163)
        #endif
        add(library, "模特档案…", "", 160)
        add(library, "角色资料库…", "", 73)
        add(library, "摄影偏好统计…", "", 88)
        add(library, "待确认工作台…", "", 78)
        add(library, "人脸候选…", "", 70)
        add(library, "拍摄场次与批量确认…", "", 77)
        add(library, "离线语义搜索…", "", 159)
        add(library, "预览分析输入…", "", 58)
        add(library, "AI 排除文件夹…", "", 158)
        #if LUMA_PREVIEW
        add(library, "返回内置示例", "1", 89)
        add(library, "配对测试服务…", "k", 90)
        #else
        #if LUMA2
        add(library, "返回文件夹", "1", 18)
        add(library, "浏览全部文件夹", "", 94)
        #else
        add(library, "照片来源", "1", 18)
        #endif
        add(library, "本机 · LrC 0 星", "3", 20)
        #endif
        library.addItem(.separator())
        #if LUMA_PREVIEW || LUMA2
        add(library, "打开照片或文件夹…", "o", 1)
        #else
        add(library, "选择照片目录…", "o", 1)
        #endif
        #if !LUMA_PREVIEW
        add(library, "连接 NAS…", "k", 2)
        #endif
        add(library, "共享图库…", "", 43)
        #if LUMA2
        add(library, "核验旧白模缓存…", "", 161)
        #else
        add(library, "共享评分与整理…", "", 44)
        #endif
        add(library, "刷新或停止扫描", "r", 3)
        add(library, "在访达中显示原片", "j", 4)
        library.addItem(.separator())
        #if !LUMA_PREVIEW
        add(library, "拷到 Mac 或同步到 NAS…", "e", 5, [.command, .shift])
        add(library, "从存储卡导入…", "i", 23, [.command, .shift])
        #if LUMA2
        add(library, "文件传输与回收站…", "", 24)
        #else
        add(library, "传输管理器与回收站…", "t", 24)
        #endif
        add(library, "删除当前照片及已核验副本…", "", 25)
        add(library, "打开接收目录", "", 6)
        add(library, "LrC 主照片评分核对…", "", 37)
        add(library, "LrC 双向评分同步…", "", 38)
        add(library, "LrC 导入状态…", "", 17)
        #endif
        library.addItem(.separator())
        library.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = group("编辑")
        add(edit, "撤销评分或整理", "z", 7)
        add(edit, "批量修改评分和标签…", "", 54)
        add(edit, "搜索…", "f", 8)
        for (name, key, action) in [
            ("剪切", "x", "cut:"), ("拷贝", "c", "copy:"), ("粘贴", "v", "paste:"), ("全选", "a", "selectAll:"),
        ] { edit.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key) }
        let view = group("显示")
        add(view, "网格  G", "", 9)
        add(view, "单张  E", "", 10)
        add(view, "原大  Z", "", 11)
        add(view, "锁图对比…", "d", 72, [.command, .shift])
        add(view, "切换侧栏  Tab", "", 12)
        add(view, "切换胶片带  F", "", 13)
        add(view, "切换照片信息栏  I", "", 22)
        add(view, "人物标注  M", "", 92)
        #if LUMA2
        add(view, "后台任务", "t", 93)
        #else
        add(view, "查看任务", "", 93)
        #endif
        add(view, "评分后前进  A", "", 14)
        add(view, "预读设置与按日缓存…", "p", 16)
        view.addItem(.separator())
        view.addItem(withTitle: "切换全屏", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]
        let menu = group("帮助")
        add(menu, "快捷键", "/", 15)
        NSApp.mainMenu = bar
    }
    @objc func act(_ sender: NSMenuItem) {
        let b = browser!
        #if LUMA2
        if (b.workspace?.tool as? TaskWorkspace)?.showingBin == true,
           [5, 7, 25, 54].contains(sender.tag) { return }
        if sender.tag == 169 { b.showEarlyAnalysis(); return }
        switch sender.tag {
        case 1, 3, 7...14, 18, 20, 22, 54, 70, 72, 77, 78, 86, 87, 91, 92, 94, 159, 160, 163:
            worker.activity.editing()
        default: break
        }
        #endif
        if sender.tag == 82 { return PoseWindow.shared.show(from: window, db: b.db) }
        guard !PoseWindow.shared.isPresenting else { return }
        if sender.tag == 93 { b.toggleTasks(); return }
        if b.setPicker?.blocks(sender) == true { return }
        if b.workspace != nil {
            if sender.tag == 7, let editor = window.firstResponder as? NSTextView, editor.isEditable {
                editor.undoManager?.undo()
                return
            }
            if sender.tag == 7, let sets = b.workspace?.tool as? PhotoSetSession { sets.undo(); return }
            // Cover browsing must not send edits to the hidden search result.
            if b.workspace?.tool is PhotoSetSession, [5, 25, 54].contains(sender.tag) { return }
            b.closeWorkspace()
        }
        switch sender.tag {
        case 91: b.showPhotoPose()
        case 92: b.togglePeople()
        case 43: b.sharedDialog()
        case 44: b.showSharedRatingSync()
        #if LUMA2
        case 163: b.showFaceManagement()
        case 161: b.showSharedResults()
        #endif
        case 86: b.showPhotographySearch()
        case 87: b.showPoseReferences()
        case 160: b.showModels()
        case 73: b.showCharacters()
        case 88: b.showPreferencesReport()
        case 58: b.previewAnalysis()
        case 158: b.settings(tab: 5)
        case 159: b.semanticPanel()
        case 78: b.showReviewQueue()
        case 70: b.showFaces()
        case 72: b.compareDetails()
        case 77: b.showSessions()
        #if LUMA_PREVIEW
        case 89: b.openDemo()
        case 90: b.pairPreview()
        #else
        case 23: b.findCards(manual: true)
        case 24: b.transfers.show()
        case 25: b.deleteCurrent()
        #endif
        case 21: b.settings()
        case 22: b.toggleInfo()
        case 1: b.source()
        #if !LUMA_PREVIEW
        case 2: b.connect()
        #endif
        case 3: b.refresh()
        case 4: b.revealFile()
        #if !LUMA_PREVIEW
        case 5: b.exportDialog()
        case 6: if !NSWorkspace.shared.open(b.target) { b.toast("接收目录会在首次拷贝时创建") }
        #endif
        case 7:
            if let editor = window.firstResponder as? NSTextView, editor.isEditable {
                editor.undoManager?.undo()
            } else { b.undo() }
        case 54: b.batchEdit()
        case 8: b.search()
        case 9: b.switchMode(true)
        case 10: b.switchMode(false)
        case 11: b.toggleZoom()
        case 12: b.toggleSidebar()
        case 13: b.strip.toggle()
        case 14: b.toggleAuto()
        case 15: b.help()
        case 16: b.preloadMenu()
        #if !LUMA_PREVIEW
        case 38: b.showCatalogSync()
        case 37: b.reviewCatalogRatings()
        case 17: Lightroom.status()
        #if LUMA2
        case 18: b.returnToDates()
        case 94: b.browseAcrossDates()
        #else
        case 18: b.switchLibrary(false)
        #endif
        case 20: b.setFilter(.lrZero)
        #endif
        default: break
        }
        b.needsDisplay = true
    }
}
#if !LUMA_PREVIEW
if CommandLine.arguments.dropFirst().first == "--semantic-worker" { SemanticService.runWorker() }
if CommandLine.arguments.dropFirst().first == "--legacy" {
    do {
        try runLegacyCommand(Array(CommandLine.arguments.dropFirst(2)))
        exit(0)
    } catch {
        fputs(error.localizedDescription + "\n", stderr)
        exit(1)
    }
}
#endif
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = Main()
app.delegate = delegate
app.run()
