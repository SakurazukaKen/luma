import AppKit

extension Browser {
    #if LUMA2
    func returnToDates() {
        if singlePhoto {
            guard prefs.string(forKey: "root")?.isEmpty == false else {
                toast("按 ⌘O 打开图库文件夹")
                return
            }
            switchLibrary(false)
        } else if unified && indexedFolders != nil {
            if folderPath.isEmpty && !previousFolderPath.isEmpty { selectFolder(previousFolderPath) }
        } else if sourceFolder != nil {
            let returning = unified || onMac
            switchLibrary(false)
            // A saved Mac date must not mask the active folder on return.
            if returning && day != nil { setDay(nil) }
        } else if !root.isEmpty && !unified && (onMac || sharedCheckpoint != nil) {
            showUnifiedLibrary()
        }
        if sidebar == 0 { toggleSidebar() }
        needsLayout = true
        needsDisplay = true
    }

    func browseAcrossDates() {
        guard !singlePhoto, !welcomesSelection else { toast("按 ⌘O 打开图库文件夹"); return }
        browseAllFolders()
    }
    #endif
    func refresh() {
        if singlePhoto && !onMac { load(true, checkShared: false); return }
        if combinesCopies && scanning == nil { loadMac(refresh: true); if root.isEmpty { return } }
        #if LUMA2
        let refreshLocal = onMac && !readingSourceFolder
        #else
        let refreshLocal = onMac
        #endif
        if refreshLocal {
            loadMac(refresh: true)
            return
        }
        if copying != nil {
            toast("传输完成后可刷新 NAS")
            return
        }
        if let flag = scanning {
            flag.stop()
            if sharedSync === flag { toast("正在停止，进度已保存"); return }
            scanning = nil
            job = ""
            needsDisplay = true
            return
        }
        if sharedCheckpoint != nil { sharedDialog(); return }
        #if LUMA2
        if unified && sourceFolder != nil {
            pipe.reset(root)
            indexFolders()
            return
        }
        #endif
        load(true, refreshFolderPreviews: true)
    }
    func revealFile() {
        guard let s = current else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file(s.path(s.main))])
    }
    func locationTitle(_ option: LocationFilter) -> String {
        #if LUMA2
        if option == .sourceOnly { return hasNAS ? "仅在 NAS" : "仅在文件夹" }
        #endif
        return option.title
    }
    func filterOptions(locationsOnly: Bool = false) -> NSMenu {
        let menu = NSMenu()
        #if !LUMA_PREVIEW
        if !singlePhoto && setPicker == nil {
            for option in LocationFilter.allCases {
                #if LUMA2
                if root.isEmpty && option == .sourceOnly { continue }
                #endif
                let item = menu.addItem(withTitle: locationTitle(option), action: #selector(applyLocationFilter(_:)),
                                        keyEquivalent: option == .onMac ? "2" : "")
                item.target = self
                item.tag = option.rawValue
                item.state = locationFilter == option ? .on : .off
            }
            if locationsOnly { return menu }
            menu.addItem(.separator())
        }
        #endif
        for f in Filter.allCases {
            if setPicker != nil && ![.all, .unrated, .rated, .three, .four, .five].contains(f) { continue }
            if f == .done { continue }
            #if LUMA_PREVIEW
            if f.usesBackupState || f.requiresCatalog { continue }
            #endif
            if singlePhoto && f.requiresCatalog { continue }
            let i = menu.addItem(withTitle: f.title, action: #selector(applyFilter(_:)), keyEquivalent: "")
            i.target = self
            i.tag = f.rawValue
            i.state = filter == f ? .on : .off
        }
        return menu
    }
    func filterMenu() {
        filterOptions().popUp(positioning: nil, at: NSPoint(x: filterButton.minX, y: 48), in: self)
    }
    @objc func applyLocationFilter(_ sender: NSMenuItem) {
        if let option = LocationFilter(rawValue: sender.tag) { setLocationFilter(option) }
    }
    @objc func applyFilter(_ sender: NSMenuItem) { if let f = Filter(rawValue: sender.tag) { setFilter(f) } }
    @objc func changeDestination(_ sender: NSButton) {
        if let url = folderPanel("选择 Mac 上接收照片的文件夹") {
            guard !retiredImportRoot(url) else { alert("请选择其他接收目录", retiredImportNotice); return }
            target = url
            prefs.set(url.path, forKey: "target")
            sender.title = url.path
        }
    }
    func exportDialog() {
        guard !singlePhoto else { toast("传输前请用 ⌘O 选择照片文件夹，以核对完整照片组"); return }
        if let current, mac.previousOnly.contains(current.id) { toast(LocalIndex.readOnlyNotice); return }
        if backingUpSelection {
            backupDialog()
            return
        }
        guard let selected = current else { toast("当前范围没有照片"); return }
        let a = NSAlert()
        a.messageText = "拷到 Mac"
        a.informativeText = "按拍摄日期归档到「年份 / 年-月-日」。保留 NAS 原件，不覆盖本机同名文件。"
        let v = ExportOptions(self, selected: selected)
        defer { v.stopCounting() }
        let t = NSTextField(labelWithString: "拷贝范围")
        t.frame = R(x: 0, y: 217, width: 85, height: 20)
        v.addSubview(t)
        if db.value(selected) == 0 {
            a.informativeText += "\n未评分照片可自动导入，保留原有 XMP 和 LrC 星级。"
        }
        let catalog = Lightroom.active
        let sync = NSButton(checkboxWithTitle: "拷贝后自动导入 LrC 并同步星级", target: nil, action: nil)
        sync.isEnabled = catalog != nil
        #if LUMA2
        sync.state = .off
        let destination = NSTextField(labelWithString: catalog?.path ?? "请先在「图库 → LrC 主照片评分核对」中指定目录")
        #else
        sync.state = catalog != nil && !prefs.bool(forKey: "noLR") ? .on : .off
        let destination = NSTextField(labelWithString: catalog?.path ?? "请先在 Lightroom Classic 打开目标目录")
        #endif
        sync.frame = R(x: 0, y: 123, width: 390, height: 24)
        v.addSubview(sync)
        destination.font = .systemFont(ofSize: 11)
        destination.textColor = .secondaryLabelColor
        destination.lineBreakMode = .byTruncatingMiddle
        destination.frame = R(x: 18, y: 95, width: 378, height: 23)
        destination.toolTip = catalog?.path
        v.addSubview(destination)
        let info = NSTextField(labelWithString: "接收根目录（点击更改，自动添加年份与日期）")
        info.frame = R(x: 0, y: 52, width: 380, height: 21)
        v.addSubview(info)
        let dest = NSButton(title: target.path, target: self, action: #selector(changeDestination(_:)))
        dest.frame = R(x: 0, y: 12, width: 389, height: 32)
        dest.lineBreakMode = .byTruncatingMiddle
        v.addSubview(dest)
        a.accessoryView = v
        a.addButton(withTitle: "开始拷贝")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let queue = v.queue
        if queue.isEmpty {
            alert("没有需要拷贝的照片", "请检查星级范围和跳过选项。")
            return
        }
        let useLR = sync.state == .on
        #if LUMA2
        if useLR, let catalog, !confirmImport(catalog, count: queue.count, paired: queue.contains { $0.0.paired }) { return }
        #else
        if sync.isEnabled { prefs.set(sync.state != .on, forKey: "noLR") }
        if useLR && queue.contains(where: { $0.0.paired }) && Lightroom.separateJPG {
            alert("请先关闭独立 JPEG 导入", "在 Lightroom Classic 偏好设置的「常规」里，关闭将 RAW 旁的 JPEG 视为单独照片，再重新拷贝。")
            return
        }
        #endif
        startTransfer(queue, catalog: useLR ? catalog : nil)
    }
    #if LUMA2
    func confirmImport(_ catalog: URL, count: Int, paired: Bool) -> Bool {
        var text = catalog.path + "\n请手动打开此目录并启用 Luma2Bridge。导入会写入非零星级，未评分时保留原有星级。"
        if paired { text += "\n包含 RAW + JPEG。请确认 LrC 偏好设置中已关闭「将 RAW 旁的 JPEG 视为单独照片」。" }
        return confirm("交给 Lightroom Classic 导入 \(count) 组照片？", text, "确认导入")
    }
    #endif
    func startTransfer(_ queue: [(Shot, Int)], catalog: URL?) {
        withIdentified(queue.map { $0.0 }) { [self] photos in
            guard zip(photos, queue).allSatisfy({ $0.evidence != nil && db.knownStars($0) == $1.1 }) else {
                toast("照片或评分已变化，请重新选择拷贝范围")
                return
            }
            enqueue(TransferJob(route: .download, source: root, destination: target.path,
                items: photos.map { BatchInput(photo: $0, rating: db.value($0)) }, catalog: catalog))
        }
    }
}

extension Browser {
    func preloadMenu() {
        let menu = NSMenu()
        for n in [0, 4, 8, 16] {
            let i = menu.addItem(
                withTitle: n == 0 ? "关闭相邻照片预读" : "按翻页方向预读 \(n) 张", action: #selector(preloadChoice(_:)),
                keyEquivalent: "")
            i.target = self
            i.tag = n
            i.state = pipe.preload == n ? .on : .off
        }
        menu.addItem(.separator())
        if warming != nil || current != nil {
            let label =
                warming != nil
                ? "停止整日缓存"
                : "缓存当天预览   ·   \(current?.date ?? "")   ·   \(current.flatMap{scopeDays[$0.date]?.count} ?? 0) 张"
            let i = menu.addItem(withTitle: label, action: #selector(preloadChoice(_:)), keyEquivalent: "")
            i.target = self
            i.tag = 100
        }
        menu.popUp(positioning: nil, at: NSPoint(x: sidebar + 16, y: bounds.height - 34), in: self)
    }
    func cancelWarm() {
        warming?.stop()
        warming = nil
        warmStatus = ""
        needsDisplay = true
    }
    @objc func preloadChoice(_ i: NSMenuItem) {
        if i.tag != 100 {
            pipe.preload = i.tag
            prefs.set(i.tag, forKey: "depth")
            needsDisplay = true
            return
        }
        if warming != nil {
            cancelWarm()
            return
        }
        guard let date = current?.date, let shots = scopeDays[date] else { return }
        let flag = StopFlag()
        #if LUMA2
        flag.pausedByTask = { [holds] in holds.holds(.preview) }
        #endif
        warming = flag
        warmStatus = "准备缓存 \(date) · 点击停止"
        needsDisplay = true
        pipe.warm(shots, flag, info: showInfo) { [weak self] count, errors in
            guard let self, self.warming === flag else { return }
            if count == shots.count {
                self.cancelWarm()
                self.toast("\(date) 已处理 \(count) 张，失败 \(errors) 张")
            } else {
                self.warmStatus = "缓存 \(date)   \(count) / \(shots.count)  张   ·   点击管理"
                self.needsDisplay = true
            }
        }
    }
}
