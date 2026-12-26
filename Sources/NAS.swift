import AppKit

struct BackupItem {
    let photo: Shot
    let value: Int
    let catalogDate: String?
    let bytes: Int64
}
struct BackupReceipt {
    let item: BackupItem
    let folder: URL
    let existing: Bool
    var relativeFolder: String { folder.pathComponents.suffix(2).joined(separator: "/") }
    var names: [String]?
    var row: [String] { [relativeFolder] + (names ?? item.photo.files) }
}

func requireNAS(_ root: String) throws -> URL {
    let u = dir(root).standardizedFileURL
    guard fm.fileExists(atPath: root), try u.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == false,
        access(root, W_OK) == 0
    else { throw fault("请先连接可写的 NAS 并选择照片目录。不会在本机建立替代目录。") }
    return u.resolvingSymlinksInPath()
}

func backupGroup(_ item: BackupItem, base: URL) throws -> BackupReceipt {
    let input = BatchInput(photo: item.photo, rating: item.value, catalogDate: item.catalogDate)
    let staged = try StagedGroup(input, base: base, nas: true, direct: true)
    try staged.write(editRating: false) { _,_ in }
    _ = try staged.verify { _,_ in }
    return BackupReceipt(item: item, folder: staged.folder, existing: staged.existing)
}

func extendIndex(_ root: String, receipts: [BackupReceipt]) throws {
    guard !receipts.isEmpty else { return }
    let url = indexURL(root)
    guard fm.fileExists(atPath: url.path) else { return }
    var rows = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
    var additions = [String: Set<String>]()
    for receipt in receipts { additions[receipt.relativeFolder, default: []].formUnion(receipt.row.dropFirst()) }
    for i in rows.indices {
        guard let rel = rows[i].first, let names = additions.removeValue(forKey: rel) else { continue }
        rows[i] = [rel] + Set(rows[i].dropFirst()).union(names).sorted()
    }
    for (rel, names) in additions { rows.append([rel] + names.sorted()) }
    try JSONEncoder().encode(rows).write(to: url, options: .atomic)
}

extension Browser {
    func confirmTransfer(_ alert: NSAlert, start: String) -> Bool {
        alert.addButton(withTitle: transfers.hasQueue ? "加入队列" : start)
        alert.addButton(withTitle: "取消")
        #if LUMA2
        let checked = Set(batchSelection.map(\.cacheID))
        if backingUpSelection || !checked.isEmpty {
            let recycle = alert.addButton(withTitle: "回收勾选的未评分 Mac 副本…")
            recycle.isEnabled = !checked.isEmpty && copying == nil && !transfers.busy
            recycle.toolTip = "仅回收当前结果中勾选且已核验的未评分 Mac 副本，与传输范围无关。请等待传输结束。"
        }
        let action = alert.runModal()
        if action == .alertThirdButtonReturn {
            guard checked == Set(batchSelection.map(\.cacheID)) else { toast("勾选已变化，请重新选择"); return false }
            archiveChecked()
        }
        return action == .alertFirstButtonReturn
        #else
        return alert.runModal() == .alertFirstButtonReturn
        #endif
    }

    func backupDialog() {
        guard !singlePhoto else { toast("备份前请用 ⌘O 选择 NAS 照片文件夹"); return }
        guard !root.isEmpty else { settings(); return }
        guard backingUpSelection, !macLoading, scanning == nil else {
            toast("请等待索引或传输完成")
            return
        }
        let managed = mac.managedPhotos
        if managed.isEmpty && !mac.previousOnly.isEmpty { toast(LocalIndex.readOnlyNotice); return }
        func item(_ s: Shot) -> BackupItem {
            BackupItem(
                photo: s, value: db.value(s), catalogDate: mac.catalogData[s.id]?.main(s)?.date,
                bytes: mac.bytes[s.id] ?? 0)
        }
        #if LUMA2
        let selectedTitle = "已勾选的照片"
        let excludedHint = "搜索结果批量同步跳过排除目录。全量备份、补同步和手动文件夹同步保留排除项及本机原片。"
        #else
        let selectedTitle = "当前筛选的全部照片"
        let excludedHint = "包含已排除文件夹。"
        #endif
        let choices: [(String, MigrationScope)] = [
            ("全量备份 · 接收目录（另含视频）", .all), ("补同步 · 全部已评分照片", .ratedBackup),
            ("已导入 LrC 的 0 星", .catalogZero), ("未导入 LrC 且未评分", .unmanagedZero),
            ("全部未评分", .unrated), ("当前照片", .current), (selectedTitle, .all),
        ]
        var groups = choices.map { candidates($0.1, backup: true, checkedOnly: true) }
        groups[0] = Candidates(photos: managed.filter { $0.folder == target.path || $0.folder.hasPrefix(target.path + "/") })
        groups[1] = Candidates(photos: managed.filter { max(db.value($0), db.catalogStars[$0.id] ?? 0) > 0 })
        let a = NSAlert()
        a.messageText = "同步到 NAS"
        a.informativeText = "按拍摄日期分文件夹，整组复制并校验。同内容复用，同名异片为整组追加后缀，归属不明时待核对。\(excludedHint)同步后可单独回收未评分的本机副本。补同步覆盖全部本机扫描目录。全量备份另扫描接收目录中的视频，优先沿用已核验的归档日。"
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
        #if LUMA2
        picker.selectItem(at: choices.count - 1)
        #else
        picker.selectItem(at: 0)
        #endif
        view.addSubview(picker)
        let label = NSTextField(labelWithString: "目标    " + root + "/年份/拍摄日期（如 2026/2026-09-13）/")
        label.frame = R(x: 3, y: 26, width: 427, height: 20)
        label.lineBreakMode = .byTruncatingMiddle
        label.toolTip = root
        view.addSubview(label)
        let hint = NSTextField(labelWithString: "LrC 0 星按主照片判断。同组其他原片有星级时，跳过未评分批量同步。")
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 11)
        hint.frame = R(x: 3, y: 0, width: 427, height: 20)
        view.addSubview(hint)
        let options = VideoArchiveOptions()
        let accessory = NSView(frame: R(x: 0, y: 0, width: 550, height: 191))
        view.frame.origin.y = 72
        accessory.addSubview(view)
        accessory.addSubview(options)
        a.accessoryView = accessory
        guard confirmTransfer(a, start: "开始同步") else { return }
        guard choices.indices.contains(picker.indexOfSelectedItem) else { toast("请选择同步范围"); return }
        let queue = groups[picker.indexOfSelectedItem].photos.map(item)
        if picker.indexOfSelectedItem == 0 {
            do { startBackup(queue, scope: .all, video: try options.selection()) }
            catch { alert("归档日无效", error.localizedDescription) }
            return
        }
        guard !queue.isEmpty else {
            toast("这个范围内没有照片")
            return
        }
        startBackup(queue, scope: choices[picker.indexOfSelectedItem].1)
    }

    func startBackup(_ queue: [BackupItem], scope: MigrationScope, video: VideoArchive? = nil) {
        guard !queue.contains(where: { mac.previousOnly.contains($0.photo.id) }) else {
            toast(LocalIndex.readOnlyNotice); return
        }
        withIdentified(queue.map(\.photo)) { [self] photos in
            guard photos.allSatisfy({ $0.evidence != nil && (scope == .current || scope.includes($0, db)) }) else {
                toast("照片或评分已变化，请重新选择同步范围")
                return
            }
            let items = zip(photos, queue).map {
                BatchInput(photo: $0, rating: db.value($0), catalogDate: $1.catalogDate, bytes: $1.bytes)
            }
            if let video {
                let source = target.path, destination = root, catalog = mac.catalog
                toast("正在扫描接收目录中的视频…")
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Result {
                        try TransferJob.fullBackup(source: source, destination: destination, photos: items,
                                                   catalog: catalog, video: video)
                    }
                    DispatchQueue.main.async { [self] in
                        guard source == target.path, destination == root else { toast("图库已切换，请重新选择"); return }
                        do { enqueue(try result.get()) }
                        catch { alert("无法备份", error.localizedDescription) }
                    }
                }
                return
            }
            enqueue(TransferJob(route: .backup, source: target.path, destination: root,
                items: items, catalog: mac.catalog, requireZero: scope.requiresZero,
                requireCatalogued: scope == .catalogZero ? true : scope == .unmanagedZero ? false : nil))
        }
    }
}
