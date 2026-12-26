import SwiftUI

enum InspectorMode: String {
    case info = "照片信息"
    case search = "搜索与筛选"
    case organize = "整理"
    case people = "人物标注"
    case tasks = "任务"
    case albums = "智能相册与续选"
}

extension Browser {
    var infoOpen: Bool {
        get { inspectorMode == .info }
        set { inspectorMode = newValue ? .info : nil }
    }
    var editingSearch: Bool {
        #if LUMA2
        searchPanel != nil
        #else
        inspectorMode == .search
        #endif
    }
    var showInfo: Bool { infoOpen && !grid && current != nil }
    var inspectorWidth: CGFloat {
        guard let inspectorMode, inspectorMode != .info || showInfo else { return 0 }
        if setPicker != nil && inspectorView?.isHidden == true { return 0 }
        return bounds.width < 1200 ? 320 : 332
    }
    var inspector: R {
        R(x: bounds.width - inspectorWidth, y: 58, width: inspectorWidth, height: max(0, bounds.height - 90))
    }
    var inspectorBody: R {
        R(x: inspector.minX + 1, y: inspector.minY + 46, width: max(0, inspectorWidth - 1), height: max(0, inspector.height - 46))
    }

    func toggleSidebar() {
        let revealSide = sidebar == 0
        side = revealSide
        keepBothSidebars = revealSide && inspectorWidth > 0
        reveal()
        needsLayout = true
        needsDisplay = true
    }

    func togglePeople() {
        if inspectorMode == .people { closeInspector() }
        else if let current { showPeople(current) }
        else { showModels() }
    }

    func toggleTasks() {
        #if LUMA2
        if workspace?.tool is TaskWorkspace { closeWorkspace(); return }
        let page = TaskWorkspace(self)
        openWorkspace("后台任务", tool: page, TaskPage(page: page))
        page.start()
        #else
        closeWorkspace()
        stopSlide()
        window?.makeFirstResponder(self)
        if inspectorMode == .tasks {
            inspectorMode = beforeTasks
            beforeTasks = nil
            inspectorView?.isHidden = false
            updateInspector()
        } else {
            beforeTasks = inspectorMode
            inspectorMode = .tasks
            inspectorView?.isHidden = true
        }
        reveal()
        needsLayout = true
        needsDisplay = true
        #endif
    }

    func openInspector(_ mode: InspectorMode?) {
        #if LUMA2
        if mode == .search { showSearch(); return }
        #endif
        closeWorkspace()
        requestedPerson = nil
        stopSlide()
        beforeTasks = nil
        if searchField.currentEditor() == nil || mode != .search { window?.makeFirstResponder(self) }
        inspectorView?.removeFromSuperview()
        inspectorView = nil
        #if LUMA2
        hideSearch()
        #else
        searchSession = nil
        #endif
        organizer = nil
        albums = nil
        peopleEditor?.stash()
        peopleEditor = nil
        inspection = nil
        inspectorMode = mode
        keepBothSidebars = false
        infoScroll = 0
        #if !LUMA2
        if mode == .search {
            let session = SearchSession(self)
            searchSession = session
            hostInspector(SearchEditor(session: session))
        }
        #endif
        if mode != .people { updateInspector() }
        reveal()
        needsLayout = true
        needsDisplay = true
    }

    func closeInspector() {
        #if LUMA2
        if searchPanel != nil { hideSearch(); return }
        #endif
        if inspectorMode == .tasks { toggleTasks(); return }
        if infoOpen { prefs.set(false, forKey: "photoInfo") }
        openInspector(nil)
    }

    func hostInspector<Content: View>(_ view: Content) {
        inspectorView?.removeFromSuperview()
        let host = NSHostingView(rootView: view
            .tint(Color(nsColor: accent))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: panelColor)))
        host.sizingOptions = []
        host.frame = inspectorBody
        host.isHidden = workspace != nil
        addSubview(host)
        inspectorView = host
    }

    func updateInspector() {
        #if LUMA2
        dispatchSession?.update()
        #endif
        searchSession?.updateSummary()
        organizer?.update()
        albums?.update()
        if inspectorMode == .people {
            if let request = requestedPerson, !searching {
                requestedPerson = nil
                guard current?.cacheID == request.photo else {
                    closeInspector()
                    toast("照片已变化，请重新核对")
                    return
                }
                refreshPeople(selected: request.id, initialBox: request.box)
            } else if peopleEditor?.shot.cacheID != current?.cacheID || peopleEditor?.frame != current.flatMap(db.annotationFrame) {
                refreshPeople()
            } else {
                peopleEditor?.refreshScene()
            }
        }
        if searchSession == nil, searchField.currentEditor() == nil {
            searchField.stringValue = query
        }
    }

    private static let inspectorTabs: [(String, InspectorMode)] = [
        ("信息", .info), ("标注", .people), ("整理", .organize), ("任务", .tasks)
    ]
    private func inspectorSlot(_ index: Int) -> R {
        let r = inspector
        let step = floor((r.width - 52) / CGFloat(Self.inspectorTabs.count))
        return R(x: r.minX + 10 + CGFloat(index) * step, y: r.minY + 8, width: step - 4, height: 30)
    }
    var inspectorTasksTab: R {
        guard let inspectorMode, inspectorWidth > 0, inspectorMode != .search, inspectorMode != .albums
        else { return .zero }
        return inspectorSlot(Self.inspectorTabs.count - 1)
    }

    func drawInspectorHeader() {
        guard let inspectorMode, inspectorWidth > 0 else { return }
        let r = inspector
        box(r, panelColor)
        box(R(x: r.minX, y: r.minY, width: 1, height: r.height), line)
        if inspectorMode == .search || inspectorMode == .albums {
            label(inspectorMode.rawValue, R(x: r.minX + 16, y: r.minY, width: r.width - 70, height: 46), 15, ink, .semibold)
        } else {
            for (i, item) in Self.inspectorTabs.enumerated() {
                let slot = inspectorSlot(i)
                let on = item.1 == inspectorMode
                if on || slot.contains(hover) { box(slot, on ? active : over, 6) }
                label(item.0, slot, 13, on ? accent : sub, .medium, .center)
                hit(slot) { [unowned self] in
                    if on { closeInspector(); return }
                    switch item.1 {
                    case .info:
                        if grid { switchMode(false) }
                        toggleInfo()
                    case .people: togglePeople()
                    case .organize: showCollections()
                    case .tasks: toggleTasks()
                    default: break
                    }
                }
            }
        }
        button(R(x: r.maxX - 42, y: r.minY + 8, width: 30, height: 30), "xmark") { [unowned self] in closeInspector() }
        box(R(x: r.minX, y: r.minY + 45, width: r.width, height: 1), line)
        if inspectorMode == .tasks { drawTaskInspector() }
    }
}
