import AppKit

extension Browser {
    func refresh() {
        if onMac {
            loadMac(refresh: true)
            return
        }
        if copying != nil {
            toast("传输完成后可刷新 NAS")
            return
        }
        if let flag = scanning {
            flag.stop()
            scanning = nil
            job = ""
            needsDisplay = true
            return
        }
        load(true)
    }
    func revealFile() {
        guard let s = current else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file(s.path(s.main))])
    }
    func filterMenu() {
        let menu = NSMenu()
        for f in Filter.allCases {
            if onMac && f == .done { continue }
            if !onMac && [.catalogued, .lrZero, .unmanaged].contains(f) { continue }
            let i = menu.addItem(withTitle: f.title, action: #selector(applyFilter(_:)), keyEquivalent: "")
            i.target = self
            i.tag = f.rawValue
            i.state = filter == f ? .on : .off
        }
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.width - 265, y: 48), in: self)
    }
    @objc func applyFilter(_ sender: NSMenuItem) { if let f = Filter(rawValue: sender.tag) { setFilter(f) } }
    @objc func changeDestination(_ sender: NSButton) {
        if let url = folderPanel("选择 Mac 上接收照片的文件夹") {
            target = url
            prefs.set(url.path, forKey: "target")
            sender.title = url.path
        }
    }
    func exportDialog() {
        if copying != nil {
            toast("正在拷贝中")
            return
        }
        if onMac {
            backupDialog()
            return
        }
        guard let selected = current else { toast("当前范围没有照片"); return }
        let rated = migrationPhotos(single: false).filter { (db.stars[$0.id] ?? 0) > 0 }
        let a = NSAlert()
        a.messageText = "拷到 Mac 并导入 Lightroom Classic"
        a.informativeText = "按拍摄日期归档到「年份 / 年-月-日」，例如 2026/2026-09-13。保留 NAS 原件，不覆盖本机同名文件。" + exclusionSummary
        let v = NSView(frame: R(x: 0, y: 0, width: 404, height: 220))
        let t = NSTextField(labelWithString: "拷贝范围")
        t.frame = R(x: 0, y: 191, width: 85, height: 20)
        v.addSubview(t)
        let popup = NSPopUpButton(frame: R(x: 86, y: 187, width: 300, height: 28))
        for n in 1...5 {
            let c = rated.filter { (db.stars[$0.id] ?? 0) >= n }.count
            popup.addItem(withTitle: "\(n) 星及以上    ·    \(c) 组")
        }
        popup.addItem(withTitle: "当前照片 · " + selected.main)
        if db.stars[selected.id, default: 0] == 0 {
            a.informativeText += "\n未评分的当前照片仅拷贝到 Mac，保留原有 XMP，不自动导入 LrC。"
        }
        v.addSubview(popup)
        let skip = NSButton(checkboxWithTitle: "批量时跳过已按相同星级拷贝的照片", target: nil, action: nil)
        skip.state = .on
        skip.frame = R(x: 0, y: 154, width: 385, height: 24)
        v.addSubview(skip)
        let catalog = Lightroom.active
        let sync = NSButton(checkboxWithTitle: "拷贝后自动导入 LrC 并同步星级", target: nil, action: nil)
        sync.isEnabled = catalog != nil
        sync.state = catalog != nil && !prefs.bool(forKey: "noLR") ? .on : .off
        sync.frame = R(x: 0, y: 123, width: 390, height: 24)
        v.addSubview(sync)
        let destination = NSTextField(labelWithString: catalog?.path ?? "请先在 Lightroom Classic 打开目标目录")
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
        let single = popup.indexOfSelectedItem == 5
        let queue = single ? [(selected, db.stars[selected.id] ?? 0)] : rated.compactMap { s -> (Shot, Int)? in
            let value = db.stars[s.id] ?? 0
            return value <= popup.indexOfSelectedItem
                || (skip.state == .on && db.onDisk(s) && (db.copies[s.id] == nil || db.copies[s.id] == value))
                ? nil : (s, value)
        }
        if queue.isEmpty {
            alert("没有需要拷贝的照片", "请检查星级范围和跳过选项。")
            return
        }
        if sync.isEnabled { prefs.set(sync.state != .on, forKey: "noLR") }
        let useLR = sync.state == .on && queue[0].1 > 0
        if useLR && queue.contains(where: { $0.0.paired }) && Lightroom.separateJPG {
            alert("请先关闭独立 JPEG 导入", "在 Lightroom Classic 偏好设置的「常规」里，关闭将 RAW 旁的 JPEG 视为单独照片，再重新拷贝。")
            return
        }
        startTransfer(queue, catalog: useLR ? catalog : nil)
    }
    func startTransfer(_ queue: [(Shot, Int)], catalog: URL?) {
        let path = root
        let dest = target
        let flag = StopFlag()
        copying = flag
        batchStatus = "准备拷贝 \(queue.count) 组"
        needsDisplay = true
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var done = 0
            var skipped = 0
            var problem = ""
            var currentName = ""
            var firstSkip = ""
            var out: URL?
            var logURL: URL?
            var folders = Set<URL>()
            var imports = [ImportItem]()
            do {
                let base = try prepareDestination(dest, root: path)
                out = base
                let logs = support.appendingPathComponent("TransferLogs", isDirectory: true)
                try fm.createDirectory(at: logs, withIntermediateDirectories: true)
                let log = logs.appendingPathComponent("评分记录-" + UUID().uuidString + ".csv")
                try Data("\u{FEFF}来源,目标,星级,结果\n".utf8).write(to: log, options: .withoutOverwriting)
                logURL = log
                let handle = try FileHandle(forWritingTo: log)
                defer { try? handle.close() }
                try handle.seekToEnd()
                for (n, pair) in queue.enumerated() {
                    let (s, value) = pair
                    if flag.value { break }
                    currentName = s.stem
                    DispatchQueue.main.async { [self] in
                        batchStatus = "拷贝与校验   \(n+1) / \(queue.count)     " + s.stem
                        needsDisplay = true
                    }
                    var result = ""
                    var destinationPath = ""
                    do {
                        let folder = try autoreleasepool { try transfer(s, value, root: path, destination: base) }
                        folders.insert(folder)
                        imports.append(ImportItem(shot: s, folder: folder, rating: value))
                        destinationPath = folder.appendingPathComponent(s.main).path
                        result = "已校验"
                        done += 1
                        try DispatchQueue.main.sync { [self] in
                            let localID = folder.path + "/" + s.stem.lowercased()
                            try self.db.link(s.id, localID)
                            try self.db.set(s.id, value, export: true)

                        }
                    } catch let conflict as ImportConflict {
                        skipped += 1
                        result = conflict.message
                        if firstSkip.isEmpty { firstSkip = s.stem + " · " + result }
                    }
                    let fields = [s.path(s.main), destinationPath, String(value), result]
                    let line = fields.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(
                        separator: ",")
                    try handle.write(contentsOf: Data((line + "\n").utf8))
                }
            } catch {
                problem = (currentName.isEmpty ? "" : currentName + " · ") + error.localizedDescription
            }
            let lrText: String
            if let catalog, !imports.isEmpty {
                DispatchQueue.main.async { [self] in
                    batchStatus = "正在向 Lightroom Classic 提交已校验的照片…"
                    needsDisplay = true
                }
                lrText = Lightroom.submit(imports, catalog: catalog)
            } else {
                lrText = "仅拷贝到 Mac。可在 LrC 里选择「添加」导入照片。"
            }
            let count = done
            let err = problem
            let skipCount = skipped
            let skipInfo = firstSkip
            let log = logURL
            let output = folders.count == 1 ? folders.first : out
            DispatchQueue.main.async { [self] in
                copying = nil
                batchStatus = ""
                needsDisplay = true
                if count > 0 { loadMac() }
                let a = NSAlert()
                a.messageText =
                    (!err.isEmpty ? "拷贝中断" : flag.value ? "已停止" : "拷贝完成") + "   \(count) / \(queue.count) 组"
                var lines = [String]()
                if !err.isEmpty { lines.append(err) }
                if skipCount > 0 { lines.append("跳过 \(skipCount) 组。" + skipInfo) }
                if let output, count > 0 {
                    lines.append(output.path)
                    lines.append(lrText)
                    a.addButton(withTitle: "打开照片目录")
                }
                if log != nil { a.addButton(withTitle: "查看拷贝记录") }
                a.informativeText = lines.joined(separator: "\n\n")
                a.addButton(withTitle: "关闭")
                let button = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                if button == 0, let output, count > 0 {
                    NSWorkspace.shared.open(output)
                } else if button == (count > 0 ? 1 : 0), let log {
                    NSWorkspace.shared.activateFileViewerSelecting([log])
                }
            }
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
