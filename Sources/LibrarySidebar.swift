#if LUMA2
import AppKit

extension Browser {
    var searchEntry: R { R(x: 13, y: 72, width: sidebar - 26, height: 35) }

    @objc private func sidebarCommand(_ sender: NSMenuItem) {
        switch sender.tag {
        case 1: showCollections()
        case 2: showSavedViews()
        case 3: selectAll(nil)
        case 4: batchEdit()
        case 5: checkedPhotos = []; needsDisplay = true
        case 6: refresh()
        case 7: source()
        case 8: connect()
        case 9: sharedDialog()
        case 10: showSharedRatingSync()
        case 11: reviewLegacyRatings()
        default: break
        }
    }

    func sidebarMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ code: Int) {
            let item = menu.addItem(withTitle: title, action: #selector(sidebarCommand(_:)), keyEquivalent: "")
            item.target = self
            item.tag = code
        }
        add("收藏与相册", 1)
        add("智能相册与续选", 2)
        let scope = menu.addItem(withTitle: "位置与评分", action: nil, keyEquivalent: "")
        scope.submenu = filterOptions()
        if !singlePhoto && !list.isEmpty {
            menu.addItem(.separator())
            add("全选当前结果", 3)
            if !checkedPhotos.isEmpty {
                add("批量修改 \(checkedPhotos.count) 组…", 4)
                add("取消勾选", 5)
            }
        }
        if !db.legacy.unmatched.isEmpty { add("未匹配旧评分 · \(db.legacy.unmatched.count)", 11) }
        menu.addItem(.separator())
        add(scanning == nil ? "刷新图库" : "停止扫描", 6)
        add("打开…", 7)
        add("连接 NAS…", 8)
        if sharedCheckpoint != nil || macRatingGrant != nil {
            add("共享索引与设备…", 9)
            add("评分同步 · " + sharedRatingStatus, 10)
        }
        return menu
    }

    func drawLibrarySidebar() {
        let w = sidebar, h = bounds.height
        func shortcut(_ keys: String, in row: R) {
            let frame = R(x: w - 56, y: floor(row.midY - 9), width: 32, height: 18)
            border(frame, NSColor(rgb: 0x45484e), 4)
            label(keys, frame, 11, dim, .medium, .center)
        }
        let more = R(x: w - 44, y: 13, width: 32, height: 32)
        button(more, "ellipsis.circle") { [unowned self] in
            sidebarMenu().popUp(positioning: nil, at: NSPoint(x: more.minX, y: more.maxY), in: self)
        }
        let entry = searchEntry
        box(entry, NSColor(rgb: 0x111316), 7)
        let editing = editingSearch || !query.isEmpty
        button(entry, "magnifyingglass", editing ? "编辑搜索条件" : "搜索全库", editing) { [unowned self] in search() }
        border(entry, NSColor(rgb: editing || entry.contains(hover) ? 0x56877c : 0x34363a), 7)
        shortcut("⌘ F", in: entry)
        let card = entry.offsetBy(dx: 0, dy: 40)
        let name = cardPanel.devices.first?.lastPathComponent
        button(card, "sdcard", name.map { "存储卡 · " + $0 } ?? "从存储卡导入", name != nil) { [unowned self] in
            findCards(manual: true)
        }
        let header = searchSession.map { drawSearchTags($0, at: 166) } ?? 166
        label("文件夹", R(x: 20, y: header, width: 82, height: 25), 12, sub, .semibold)
        label(query.isEmpty ? "已评分 / 总数" : "命中", R(x: 102, y: header, width: w - 123, height: 25),
              11, dim, .medium, .right)
        let top = header + 30
        let clip = R(x: 0, y: top, width: w, height: max(0, h - 159 - top))
        let length = drawFolderTree(clip)
        if showsSourceSidebar {
            let visible = Set(folderRows.map { $0.1.path })
            requestDateProgress(sourceSidebar.sections.values.joined().compactMap { row in
                let path = row.path.isEmpty ? root : root + "/" + row.path
                return visible.contains(path) ? row.datePath : nil
            })
        }
        if maxSide > 0 && length > 0 {
            let thumb = max(25, clip.height * clip.height / length)
            box(R(x: w - 5, y: clip.minY + (clip.height - thumb) * sideY / maxSide, width: 3, height: thumb), line, 1.5)
        }
        box(R(x: 0, y: h - 151, width: w, height: 1), line)
        let tasks = sidebarTaskButton
        func row(_ offset: CGFloat, _ symbol: String, _ title: String, count: Int = 0,
                 issue: Bool = false, perform: @escaping () -> Void) {
            let frame = tasks.offsetBy(dx: 0, dy: offset * (tasks.height + 2))
            let hovered = frame.contains(hover)
            let pressed = hovered && NSEvent.pressedMouseButtons & 1 != 0
            let color = pressed ? accent : hovered ? ink : sub
            if hovered { box(frame, pressed ? active : over, 7) }
            func slot(_ x: CGFloat, _ width: CGFloat) -> R {
                R(x: x, y: frame.minY, width: width, height: frame.height)
            }
            icon(symbol, slot(frame.minX + 4, 26), 13, color, .regular)
            icon("chevron.right", slot(frame.maxX - 26, 20), 10, hovered ? color : dim)
            var end = frame.maxX - 30
            if count > 0 {
                let amount = count > 99_999 ? "99,999+" : number(count)
                label(amount, slot(end - 48, 48), 11, sub, .medium, .right, mono: true)
                end -= 52
            }
            if issue {
                icon("exclamationmark.circle", slot(end - 16, 16), 12, gold)
                end -= 20
            }
            let start = frame.minX + 32
            label(title, slot(start, end - start), 12, color, .medium)
            hit(frame, perform)
        }
        row(-1, "forward", checkedPhotos.isEmpty ? "提前分析当前照片" : "提前分析所选",
            count: checkedPhotos.count) { [unowned self] in showEarlyAnalysis() }
        row(0, "list.bullet", "后台任务", count: taskCount, issue: taskIssue) { [unowned self] in toggleTasks() }
        row(1, "person.2", "全部人脸管理") { [unowned self] in showFaceManagement() }
        let status = R(x: 10, y: h - 36, width: w - 20, height: 32)
        let coverage = indexCoverage
        let offline = hasNAS && !root.isEmpty && !onMac && !online && scanning == nil
        let text = offline ? "NAS 原片离线 · 已索引 \(number(library.count)) 张" :
            coverage ?? "索引完整 · \(number(combined.count)) 张"
        box(R(x: 23, y: status.midY - 3, width: 6, height: 6), offline || coverage != nil ? gold : accent, 3)
        label(text, R(x: 38, y: status.minY, width: w - 48, height: 32), 11, sub)
        hit(status) { [unowned self] in sharedDialog() }
    }
}
#endif
