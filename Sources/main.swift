import AppKit

final class Main: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var browser: Browser!
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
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
        window.title = "Luma"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = bg
        window.minSize = NSSize(width: 1010, height: 640)
        window.contentView = browser
        window.delegate = self
        window.isMovableByWindowBackground = false
        window.acceptsMouseMovedEvents = true
        window.center()
        window.setFrameAutosaveName("LumaBrowser")
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(browser)
        NSApp.activate(ignoringOtherApps: true)
        browser.onMac = browser.root.isEmpty || prefs.bool(forKey: "onMac")
        if browser.onMac { browser.day = prefs.string(forKey: "macDay") }
        browser.loadMac()
        browser.pipe.source = browser.onMac ? "" : browser.root
        if browser.root.isEmpty {
            browser.status = "未设置来源"
            DispatchQueue.main.async { self.browser.settings() }
        } else { browser.load() }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if browser.copying != nil {
            browser.toast("请先停止或等待传输完成")
            return false
        }
        return true
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if browser?.copying != nil {
            browser.toast("请先停止或等待传输完成")
            return .terminateCancel
        }
        return .terminateNow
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
        let app = group("Luma")
        app.addItem(
            withTitle: "关于 Luma", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: "")
        add(app, "设置…", ",", 21)
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 Luma", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "退出 Luma", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let library = group("图库")
        add(library, "照片来源", "1", 18)
        add(library, "已拷到 Mac", "2", 19)
        add(library, "本机 · LrC 0 星", "3", 20)
        library.addItem(.separator())
        add(library, "选择照片目录…", "o", 1)
        add(library, "连接 NAS…", "k", 2)
        add(library, "刷新或停止扫描", "r", 3)
        add(library, "在访达中显示原片", "j", 4)
        library.addItem(.separator())
        add(library, "拷到 Mac 或同步到 NAS…", "e", 5, [.command, .shift])
        add(library, "打开接收目录", "", 6)
        add(library, "LrC 导入状态…", "", 17)
        library.addItem(.separator())
        library.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = group("编辑")
        add(edit, "撤销评分", "z", 7)
        add(edit, "搜索…", "f", 8)
        for (name, key, action) in [
            ("剪切", "x", "cut:"), ("拷贝", "c", "copy:"), ("粘贴", "v", "paste:"), ("全选", "a", "selectAll:"),
        ] { edit.addItem(withTitle: name, action: NSSelectorFromString(action), keyEquivalent: key) }
        let view = group("显示")
        add(view, "网格  G", "", 9)
        add(view, "单张  E", "", 10)
        add(view, "原大  Z", "", 11)
        add(view, "切换侧栏  Tab", "", 12)
        add(view, "切换胶片带  F", "", 13)
        add(view, "切换照片信息栏  I", "", 22)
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
        switch sender.tag {
        case 21: b.settings()
        case 22: b.toggleInfo()
        case 1: b.source()
        case 2: b.connect()
        case 3: b.refresh()
        case 4: b.revealFile()
        case 5: b.exportDialog()
        case 6: if !NSWorkspace.shared.open(b.target) { b.toast("接收目录会在首次拷贝时创建") }
        case 7: b.undo()
        case 8: b.search()
        case 9: b.switchMode(true)
        case 10: b.switchMode(false)
        case 11: b.toggleZoom()
        case 12:
            b.side.toggle()
            b.reveal()
        case 13: b.strip.toggle()
        case 14: b.toggleAuto()
        case 15: b.help()
        case 16: b.preloadMenu()
        case 17: Lightroom.status()
        case 18: b.switchLibrary(false)
        case 19: b.switchLibrary(true)
        case 20: b.switchLibrary(true, filter: .lrZero)
        default: break
        }
        b.needsDisplay = true
    }
}
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = Main()
app.delegate = delegate
app.run()
