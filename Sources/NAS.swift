import AppKit

struct BackupItem {
    let photo: Shot
    let value: Int
    let catalogDate: String?
    let bytes: Int64
}
struct BackupReceipt {
    let item: BackupItem
    let day: String
    let existing: Bool
    var row: [String] { [day] + item.photo.files }
}

func requireNAS(_ root: String) throws -> URL {
    let u = dir(root).standardizedFileURL
    guard fm.fileExists(atPath: root), try u.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == false,
        access(root, W_OK) == 0
    else { throw fault("请先连接可写的 NAS 并选择照片目录。不会在本机建立替代目录。") }
    return u.resolvingSymlinksInPath()
}

func backupGroup(_ item: BackupItem, base: URL) throws -> BackupReceipt {
    let shot = item.photo
    // Use the LrC capture date when present. The import folder may contain several shooting days.
    guard
        let date = try item.catalogDate.flatMap(canonicalDate)
            ?? canonicalDate(captureDay(shot, staged: dir(shot.folder)))
    else {
        throw ImportConflict(message: "拍摄日期无法确定")
    }
    let day = String(date.dropFirst(2)).replacingOccurrences(of: "-", with: "")
    let folder = base.appendingPathComponent(day, isDirectory: true)
    guard folder.resolvingSymlinksInPath().path == folder.path,
        folder.path != dir(shot.folder).resolvingSymlinksInPath().path
    else { throw fault("目的地无效") }
    if !fm.fileExists(atPath: folder.path) {
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    }
    var needed = [String]()
    for name in shot.files {
        let target = folder.appendingPathComponent(name, isDirectory: false)
        var st = stat()
        guard lstat(target.path, &st) == 0 else {
            if errno != ENOENT { throw fault("无法打开 NAS 目标文件 · " + name) }
            needed.append(name)
            continue
        }
        let source = file(shot.path(name))
        let info = try fm.attributesOfItem(atPath: source.path)
        guard (st.st_mode & S_IFMT) == S_IFREG, info[.type] as? FileAttributeType == .typeRegular,
            (info[.size] as? NSNumber)?.int64Value == st.st_size,
            fm.contentsEqual(atPath: source.path, andPath: target.path)
        else {
            throw ImportConflict(message: "同名内容不同，整组跳过 · " + target.path)
        }
    }
    if !needed.isEmpty {
        let stage = folder.appendingPathComponent(".transfer-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        for name in needed {
            try verifiedCopy(file(shot.path(name)), stage.appendingPathComponent(name, isDirectory: false))
        }
        // Never overwrite a destination or delete an original. A retry can reuse any verified file.
        for name in needed {
            try fm.moveItem(at: stage.appendingPathComponent(name), to: folder.appendingPathComponent(name))
        }
    }
    return BackupReceipt(item: item, day: day, existing: needed.isEmpty)
}

func extendIndex(_ root: String, receipts: [BackupReceipt]) throws {
    guard !receipts.isEmpty else { return }
    let url = indexURL(root)
    guard fm.fileExists(atPath: url.path) else { return }
    var rows = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
    var additions = [String: Set<String>]()
    for receipt in receipts { additions[receipt.day, default: []].formUnion(receipt.item.photo.files) }
    for i in rows.indices {
        guard let rel = rows[i].first, let names = additions.removeValue(forKey: rel) else { continue }
        rows[i] = [rel] + Set(rows[i].dropFirst()).union(names).sorted()
    }
    for (rel, names) in additions { rows.append([rel] + names.sorted()) }
    try JSONEncoder().encode(rows).write(to: url, options: .atomic)
}

extension Browser {
    func backupDialog() {
        guard !root.isEmpty else { settings(); return }
        guard onMac, !macLoading, scanning == nil, copying == nil else {
            toast("请等待索引或传输完成")
            return
        }
        guard !list.isEmpty else {
            toast("当前范围没有照片")
            return
        }
        func item(_ s: Shot) -> BackupItem {
            BackupItem(
                photo: s, value: db.value(s), catalogDate: db.catalogStars[s.id] != nil ? s.date : nil,
                bytes: mac.bytes[s.id] ?? 0)
        }
        let choices: [(String, MigrationScope)] = [
            ("已导入 LrC 的 0 星", .catalogZero), ("未导入 LrC 且未评分", .unmanagedZero),
            ("全部未评分", .unrated), ("当前照片", .current), ("当前筛选的全部照片", .all),
        ]
        let groups = choices.map { candidates($0.1) }
        let a = NSAlert()
        a.messageText = "同步到 NAS"
        a.informativeText = "按拍摄日期分文件夹，整组复制并校验。已有文件内容相同则复用，不同则跳过整组。保留本机原片和 Lightroom 目录记录。"
        let view = NSView(frame: R(x: 0, y: 0, width: 550, height: 119))
        let title = NSTextField(labelWithString: "同步范围")
        title.frame = R(x: 0, y: 91, width: 90, height: 22)
        view.addSubview(title)
        let picker = NSPopUpButton(frame: R(x: 0, y: 57, width: 548, height: 30))
        picker.autoenablesItems = false
        for (index, choice) in choices.enumerated() {
            let label = choice.0
            if choice.1.requiresZero && mac.catalog == nil {
                picker.addItem(withTitle: label + " · LrC 导入状态未知")
                picker.lastItem?.isEnabled = false
                continue
            }
            let group = groups[index]
            let photos = group.photos.map(item)
            let size = ByteCountFormatter.string(
                fromByteCount: photos.reduce(0) { $0 + $1.bytes }, countStyle: .file)
            picker.addItem(withTitle: "\(label)    ·    \(number(photos.count)) 组    ·    \(size)   \(group.summary)")
        }
        if mac.catalog == nil { picker.select(nil) } else { picker.selectItem(at: 0) }
        view.addSubview(picker)
        let label = NSTextField(labelWithString: "目标    " + root + "/拍摄日期（如 260913）/")
        label.frame = R(x: 3, y: 26, width: 427, height: 20)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = root
        view.addSubview(label)
        let hint = NSTextField(labelWithString: "同组取最高星级。任一 LrC 记录有星级，就不属于 LrC 0 星。")
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 11)
        hint.frame = R(x: 3, y: 0, width: 427, height: 20)
        view.addSubview(hint)
        a.accessoryView = view
        a.addButton(withTitle: "开始同步")
        a.addButton(withTitle: "取消")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        guard choices.indices.contains(picker.indexOfSelectedItem) else { toast("请选择同步范围"); return }
        let queue = groups[picker.indexOfSelectedItem].photos.map(item)
        guard !queue.isEmpty else {
            toast("这个范围内没有照片")
            return
        }
        startBackup(queue, scope: choices[picker.indexOfSelectedItem].1)
    }

    func startBackup(_ queue: [BackupItem], scope: MigrationScope) {
        let path = root
        let catalog = mac.catalog
        let flag = StopFlag()
        copying = flag
        batchStatus = "检查 NAS 连接…"
        needsDisplay = true
        cancelWarm()
        DispatchQueue.global(qos: .utility).async { [self] in
            var receipts = [BackupReceipt]()
            var problem = ""
            var skipped = 0
            var failedName = ""
            var logURL: URL?
            do {
                let base = try requireNAS(path)
                let logs = support.appendingPathComponent("TransferLogs", isDirectory: true)
                try fm.createDirectory(at: logs, withIntermediateDirectories: true)
                let log = logs.appendingPathComponent("NAS-" + UUID().uuidString + ".csv")
                logURL = log
                try Data("\u{FEFF}来源,目标,星级,结果\n".utf8).write(to: log, options: .withoutOverwriting)
                let handle = try FileHandle(forWritingTo: log)
                defer { try? handle.close() }
                try handle.seekToEnd()
                var ratings = [String: Int]()
                var checked = Date.distantPast
                for (i, item) in queue.enumerated() {
                    if flag.value { break }
                    let s = item.photo
                    failedName = s.main
                    DispatchQueue.main.async { [self] in
                        batchStatus = "同步到 NAS   \(i+1) / \(queue.count)    " + s.stem
                        needsDisplay = true
                    }
                    var result = ""
                    var dest = ""
                    do {
                        if scope.requiresZero {
                            if catalog != nil && Date().timeIntervalSince(checked) > 20 {
                                guard let catalog, Lightroom.active?.path == catalog.path else {
                                    throw fault("当前 LrC 目录已切换或不可用，请刷新本机图库。")
                                }
                                ratings = try LocalIndex.catalogInfo(catalog).mapValues { $0.rating }
                                checked = Date()
                            }
                            let latest = DispatchQueue.main.sync { self.db.value(s) }
                            if latest > 0 || (ratings[s.id] ?? 0) > 0 || (scope == .catalogZero && ratings[s.id] != 0)
                                || (scope == .unmanagedZero && ratings[s.id] != nil)
                            {
                                throw ImportConflict(message: "星级或入库状态已变更，已跳过")
                            }
                        }
                        let receipt = try autoreleasepool { try backupGroup(item, base: base) }
                        receipts.append(receipt)
                        dest = path + "/" + receipt.day + "/" + s.main
                        result = receipt.existing ? "已存在且相同" : "已校验"
                        let remote = path + "/" + receipt.day + "/" + s.stem.lowercased()
                        try DispatchQueue.main.sync { [self] in
                            try self.db.link(remote, s.id)
                            if self.db.stars[remote] == nil && item.value > 0 {
                                try self.db.set(remote, item.value)
                            }
                        }
                    } catch let conflict as ImportConflict {
                        skipped += 1
                        result = conflict.message
                    }
                    let line = [s.path(s.main), dest, String(item.value), result].map {
                        "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                    }.joined(separator: ",")
                    try handle.write(contentsOf: Data((line + "\n").utf8))
                }
            } catch { problem = failedName + "  " + error.localizedDescription }
            do { try extendIndex(path, receipts: receipts) } catch { problem += " 请手动刷新 NAS 索引。" }
            let total = receipts.count
            let reused = receipts.filter { $0.existing }.count
            let conflicts = skipped
            let errorText = problem
            let log = logURL
            DispatchQueue.main.async { [self] in
                copying = nil
                batchStatus = ""
                needsDisplay = true
                if total > 0 { load() }
                let a = NSAlert()
                a.messageText =
                    (!errorText.isEmpty ? "同步中断" : flag.value ? "同步已停止" : "同步完成")
                    + "   \(total) / \(queue.count) 组"
                a.informativeText =
                    "新增或补全 \(total-reused) 组，复用 \(reused) 组，跳过 \(conflicts) 组。\n本机原片和 LrC 记录均保留。\n" + errorText
                a.addButton(withTitle: "关闭")
                if let log {
                    a.addButton(withTitle: "查看同步记录")
                    if a.runModal() == .alertSecondButtonReturn {
                        NSWorkspace.shared.activateFileViewerSelecting([log])
                    }
                } else {
                    a.runModal()
                }
            }
        }
    }
}
