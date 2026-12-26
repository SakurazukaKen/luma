import AppKit

// This projection supplies the status label and filters only. Cleanup still
// rechecks the physical members and the latest transfer proofs independently.
private struct BackupScan {
    let root: String
    let jobs: [TransferJob]
    let local: [Shot]
    let rows: [String: Int]?
    let library: [Shot]
    let locations: [String: String]

    func run(_ flag: StopFlag) -> (rows: [String: Int], states: [String: Filter])? {
        // Use the current scan, never an old identity row left by a missing group.
        let positions = rows ?? Dictionary(local.indices.lazy.map { (local[$0].id, $0) },
                                           uniquingKeysWith: { _, last in last })
        var source = [String: Shot]()
        for photo in library { source[photo.id] = photo }
        func scanned(_ id: String) -> Shot? {
            source[id] ?? positions[id].map { local[$0] }
        }
        func matches(_ id: String, _ members: [BinMember]) -> Bool {
            scanned(id)?.matches(members) == true
        }
        var states = [String: Filter]()
        for job in jobs.reversed() {
            if (try? flag.checkpoint()) == nil { return nil }
            guard job.route == .card || (job.route == .backup ? job.destination : job.source) == root else { continue }
            for item in job.items {
                if (try? flag.checkpoint()) == nil { return nil }
                let shot = item.photo
                guard let proof = job.photoProof(for: shot), let group = job.proofs[shot.id] else { continue }
                let dst = proof.destinationID
                guard matches(dst, group.map(\.savedCopy)) else { continue }
                if job.route == .card {
                    if states[dst] == nil { states[dst] = .pendingBackup }
                    continue
                }
                // A rating XMP created during download exists only on the Mac.
                let originals = group.filter { shot.files.contains($0.source.lastPathComponent) }
                if matches(shot.id, originals.map(\.localSource)) {
                    states[shot.id] = .backedUp
                    states[dst] = .backedUp
                } else if job.route == .backup && scanned(shot.id) == nil && locations[dst] == shot.id {
                    states[dst] = .archived
                }
            }
            if job.route == .backup { for id in job.failures.keys { states[id] = .backupConflict } }
        }
        return (positions, states)
    }
}

extension Browser {
    enum BackupRefresh { case immediate, firstScreen, folder }

    func refreshBackupStates(_ mode: BackupRefresh = .immediate) {
        backupTask?.stop()
        backupTask = nil
        db.backupState = [:]
        guard mode != .firstScreen, !transfers.jobs.isEmpty, !library.isEmpty || !mac.photos.isEmpty else { return }
        let scan = BackupScan(root: root, jobs: transfers.jobs, local: mac.photos, rows: backupRows,
                              library: library, locations: db.locations)
        let flag = StopFlag()
        if mode == .immediate {
            if let result = scan.run(flag) { backupRows = result.rows; db.backupState = result.states }
            return
        }
        #if LUMA2
        flag.pausedByTask = { [holds] in holds.holds(.verify) }
        #endif
        backupTask = flag
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let result = scan.run(flag) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, backupTask === flag, !flag.value, root == scan.root else { return }
                backupTask = nil
                backupRows = result.rows
                db.backupState = result.states
                if filter.usesBackupState || locationFilter == .localOnly || locationFilter == .sourceOnly {
                    rebuild(current?.id, at: index, preserveView: true)
                }
                needsDisplay = true
            }
        }
    }

    @discardableResult
    func confirm(_ title: String, _ body: String, _ action: String?) -> Bool {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = title
        if body.count > 360 || body.split(separator: "\n").count > 6 {
            let scroll = NSScrollView(frame: R(x: 0, y: 0, width: 520, height: 210))
            scroll.hasVerticalScroller = true
            let text = NSTextView(frame: scroll.bounds)
            text.isEditable = false
            text.isVerticallyResizable = true
            text.textContainer?.widthTracksTextView = true
            text.font = .systemFont(ofSize: 12)
            text.string = body
            scroll.documentView = text
            a.accessoryView = scroll
        } else { a.informativeText = body }
        a.addButton(withTitle: action == nil ? "关闭" : "取消")
        if let action { a.addButton(withTitle: action).hasDestructiveAction = true }
        return a.runModal() == .alertSecondButtonReturn
    }

    func maintain(_ title: String, remote: Bool = false, recycling: Bool = false, archiveFlag: StopFlag? = nil, work: @escaping () throws -> String) {
        guard copying == nil, !transfers.busy else { toast("请等待当前任务完成"); return }
        if recycling { stopSemanticAnalysis() }
        #if LUMA2
        let before = recycling ? Set(transfers.trash.map(\.id)) : []
        let binCatalog = BinCatalog.selected
        #endif
        #if LUMA2
        if (workspace?.tool as? TaskWorkspace)?.showingBin != true { transfers.show() }
        #else
        transfers.show()
        #endif
        transfers.busy = true
        transfers.status = title
        transfers.details = "正在复核文件，请勿断开设备…"
        transfers.fraction = 0
        copying = archiveFlag ?? StopFlag()
        transfers.archiving = archiveFlag != nil
        if archiveFlag != nil { transfers.archiveIssues = [] }
        cancelWarm()
        DispatchQueue.global(qos: .utility).async {
            var result: String
            do { result = try work() }
            catch { result = "未全部完成 · " + error.localizedDescription }
            let trash = recycling ? RecycledCopies(directory: self.db.directory) : nil
            #if LUMA2
            if let trash {
                do { try SAMPhotoCache.remove(in: self.db.directory, recycled: trash.records) }
                catch { result += " · " + error.localizedDescription }
            }
            #endif
            let message = result
            DispatchQueue.main.async { [self] in
                copying = nil
                transfers.busy = false
                #if LUMA2
                transfers.archiveSlot = nil
                #endif
                transfers.archiving = false
                transfers.archiveWaiting = false
                transfers.paused = false
                transfers.details = message
                transfers.status = title + " · 处理结束"
                transfers.refresh(recycled: trash)
                #if LUMA2
                if recycling, let binCatalog, binCatalog == BinCatalog.selected {
                    transfers.syncBin(transfers.trash.filter { !before.contains($0.id) })
                }
                #endif
                if let trash {
                    // Drop the old lists immediately. A rescan can fail after
                    // the user disconnects a volume or load a stale snapshot.
                    mac.photos = trash.visible(mac.photos)
                    library = trash.visible(library)
                    db.present = Set(mac.photos.map(\.id))
                    macDays = Dictionary(grouping: mac.photos, by: \.date)
                    macDates = macDays.keys.sorted(by: >)
                    byDate = Dictionary(grouping: library, by: \.date)
                    dates = byDate.keys.sorted(by: >)
                    recount()
                    rebuild(current?.id, at: index)
                    scheduleSemanticAnalysis()
                }
                loadMac(refresh: true)
                if remote && !root.isEmpty { load(true) }
                nextTask()
            }
        }
    }

    func clearCard(_ job: TransferJob) {
        guard job.complete, job.route == .card, !job.cleared, job.photoGroupCount > 0,
            confirm("永久移除存储卡上的 \(job.photoGroupCount) 张照片？",
                "\(job.source)\n将重新核验 Mac 副本并仅移除本次导入的卡内照片组，保留视频、伴随文件及其他内容。若未同步到 NAS，Mac 可能是唯一副本。此操作无法撤销。",
                "核验并清卡") else { return }
        maintain("手动清卡") {
            try job.removeCardSources()
            var done = job
            done.cleared = true
            try done.save()
            return "已清理本次导入的 \(job.photoGroupCount) 张照片，其他文件保留。"
        }
    }

    #if LUMA2
    func checkedReleases(_ candidates: [TransferReview.Release]) -> [TransferReview.Release] {
        let selection = batchSelection
        let selected = Set(selection.map(\.cacheID))
        guard !selected.isEmpty else { return [] }
        var matches = candidates
        if let state = sharedCheckpoint, state.root == root, state.complete, state.ratingsReconciled == true,
           state.protected == true, state.revoked != true, state.ratingMode != .off {
            let covered = Set(candidates.map { $0.shot.id })
            let ratings = RatingSnapshot(db)
            let corrections = ratings.corrections
            let wanted = Set(selection.compactMap { corrections.sharedDigest($0) })
            var byDigest = [String: [Shot]]()
            for copy in library {
                guard let digest = corrections.sharedDigest(copy), wanted.contains(digest),
                      copy.folder.hasPrefix(root + "/"), exclusion(copy.folder) == nil,
                      ratings.knownStars(copy) == 0 else { continue }
                byDigest[digest, default: []].append(copy)
            }
            // The paired index proves which copies to offer for verification,
            // including imports made outside Luma. The worker verifies
            // each live group before moving any local member.
            for local in mac.managedPhotos where !covered.contains(local.id) {
                guard let digest = corrections.sharedDigest(local), let copies = byDigest[digest],
                      local.folder == target.path || local.folder.hasPrefix(target.path + "/"),
                      exclusion(local.folder) == nil, ratings.knownStars(local) == 0,
                      mac.catalogData[local.id]?.hasStars != true else { continue }
                let equal = copies.filter { TransferReview.Release.pairedNames(local, $0) != nil }
                let selectedCopies = equal.filter { selected.contains($0.cacheID) }
                let options = selectedCopies.isEmpty ? equal : selectedCopies
                guard options.count == 1, let copy = options.first else { continue }
                matches.append(.init(shot: local, retained: copy, job: nil, group: [],
                                     version: db.identities.version[digest] ?? [], cursor: state.cursor,
                                     catalog: mac.catalog, catalogGroup: mac.catalogData[local.id]))
            }
        }
        // A merged result can show the retained NAS copy. Never fan one
        // checked result out to several local originals.
        let retained = Dictionary(grouping: matches, by: { $0.retained.cacheID })
        return matches.filter {
            $0.stars == 0 && (selected.contains($0.shot.cacheID) ||
                (selected.contains($0.retained.cacheID) && retained[$0.retained.cacheID]?.count == 1))
        }
    }

    func archiveChecked() {
        guard !singlePhoto, !batchSelection.isEmpty else { toast("请先勾选当前结果中的照片"); return }
        if transfers.active != nil {
            alert("传输结束后可回收所选副本", "为避免移走正在读取或校验的文件，请等待传输结束。之后只会列出当前勾选且已核验的未评分 Mac 副本，确认后才移入回收站。")
            return
        }
        guard copying == nil, !transfers.busy, !macLoading, scanning == nil, !searching else {
            toast("请等待搜索、图库更新或传输完成"); return
        }
        if let state = sharedCheckpoint {
            guard state.complete, state.ratingsReconciled == true, state.ratingMode != .off, state.revoked != true else {
                alert("等待图库和评分核对", "共享清单或评分尚未核对完成，请在「图库 → 共享图库」查看进度。"); return
            }
        }
        let choices = checkedReleases(transferReview().releases)
        guard !choices.isEmpty else {
            alert("勾选范围内没有可回收的副本", "请检查两端 RAW、JPG 和修图文件是否整组一致。已评分、受保护或无法唯一匹配的副本会保留。")
            return
        }
        archive(choices, selectionCount: batchSelection.count)
    }
    #endif

    func archive(_ choices: [TransferReview.Release], selectionCount: Int? = nil) {
        guard !choices.contains(where: { mac.previousOnly.contains($0.shot.id) }) else {
            toast(LocalIndex.readOnlyNotice); return
        }
        guard !macLoading, scanning == nil, copying == nil, !transfers.busy else {
            toast("请等待图库更新或当前任务结束"); return
        }
        guard !choices.isEmpty else {
            alert("没有可回收的副本", "请核对最新备份任务、未评分状态、排除目录和 NAS 索引。"); return
        }
        if let state = sharedCheckpoint, !state.complete || state.ratingsReconciled != true {
            alert("暂停回收", "请先完成共享图库和评分同步。"); return
        }
        let paths = choices.flatMap { $0.shot.files.map($0.shot.path) }.joined(separator: "\n")
        let rated = choices.contains { $0.stars > 0 }
        let title = rated ? "归档 \(choices.count) 张已评分照片并保留评分？" : "回收 \(choices.count) 张未评分照片的 Mac 副本？"
        let scope = selectionCount.map { "当前结果勾选 \($0) 组，仅回收以下 \(choices.count) 组。\n" } ?? ""
        #if LUMA2
        guard let sharedCheckpoint, sharedCheckpoint.root == root, sharedCheckpoint.protected == true,
              sharedCheckpoint.revoked != true else { alert("暂停回收", ArchiveSyncRequired().localizedDescription); return }
        let retention = "仅在 NAS 在线、共享图库已同步且两端特征一致时回收。按数据库记录快速比对，可能漏掉 NAS 尚未索引的删除、修改和抽样范围外的损坏。单组核验不符会跳过，断线后自动重连续跑，可在后台任务的「文件传输」中停止。回收后仍占用空间，重新核验 NAS 副本后可立即手动清理。"
        #else
        let retention = "回收后仍占用空间，超过一个月后可手动清理。"
        #endif
        guard confirm(title,
            scope + "将重新核验并保留 NAS 原片。" + recycleCatalogNotice + retention + "\n" + paths,
            "核验并移入回收站") else { return }
        let flag = StopFlag()
        #if LUMA2
        flag.pausedByTask = { [holds] in holds.holds(.archive, id: "local:archive") }
        guard copying == nil, !transfers.busy else { toast("请等待当前任务结束"); return }
        transfers.archiveSlot = ArchiveReservation(choices, flag: flag)
        #endif
        maintain("回收本机副本", recycling: true, archiveFlag: flag) { [self] in
            var last = ArchiveProgress()
            do {
                _ = try release(choices, device: MacDevice.saved(), catalog: Lightroom.selectedCatalog(), flag: flag) { report in
                    last = report
                    let summary = report.summary(choices.count)
                    DispatchQueue.main.async { [self] in
                        transfers.archiveWaiting = report.waiting
                        transfers.archiveIssues = report.skipped
                        if let entry = report.committed { transfers.trash.insert(entry, at: 0) }
                        let fraction = Double(report.processed) / Double(choices.count)
                        #if LUMA2
                        transfers.archiveSlot?.detail = summary
                        transfers.archiveSlot?.fraction = fraction
                        guard transfers.active == nil else { return }
                        #endif
                        transfers.fraction = fraction
                        transfers.status = report.waiting ? "回收本机副本 · 等待 NAS 重连" : "回收本机副本"
                        transfers.details = summary + (report.waiting ? " · 重连后自动继续当前组" : "")
                    }
                }
                return last.summary(choices.count) + " · NAS 原片保留"
            } catch {
                let reason = flag.value ? "已停止" : error.localizedDescription
                return last.summary(choices.count) + " · 尚余 \(choices.count - last.processed) 组 · " + reason
            }
        }
    }

    func handoff(_ job: TransferJob) {
        guard let catalog = Lightroom.active else { alert("找不到 LrC 目录", "请先在「图库 → LrC 主照片评分核对」中指定目标目录"); return }
        let selected = job.items.filter {
            !$0.photo.isVideo && !mac.previousOnly.contains($0.photo.id) && db.value($0.photo) > 0 && job.proofs[$0.photo.id] != nil
        }
        #if LUMA2
        guard !selected.isEmpty else { toast("没有可导入的已评分照片"); return }
        guard confirmImport(catalog, count: selected.count, paired: selected.contains { $0.photo.paired }) else { return }
        #else
        guard !selected.isEmpty, !Lightroom.separateJPG || !selected.contains(where: { $0.photo.paired }) else {
            alert("无法提交", "请检查星级及 LrC 独立 JPEG 导入设置。"); return
        }
        #endif
        let imports = selected.map { ImportItem(shot: $0.photo, folder: dir($0.photo.folder), rating: db.value($0.photo)) }
        maintain("提交 Lightroom Classic") {
            for item in selected {
                for proof in try job.verifiedMembers(item.photo) { try PinnedFile(proof.source).check(proof.original) }
            }
            return Lightroom.submit(imports, catalog: catalog)
        }
    }

    private var recycleCatalogNotice: String {
        #if LUMA2
        if let catalog = BinCatalog.selected {
            return "匹配的主照片会在 LrC「" + catalog.lastPathComponent + "」中批量选中，需你确认从目录移除。"
        }
        return "LrC 链接可能失效，可在回收站指定目录并补同步。"
        #else
        return "LrC 本机链接可能失效。"
        #endif
    }

    func restore(_ entry: BinEntry) { restore([entry]) }

    func restore(_ entries: [BinEntry]) {
        guard !entries.isEmpty else { return }
        processBin("恢复照片", entries, remote: entries.contains { $0.retained.isEmpty }) { try $0.restore() }
    }

    private func processBin(_ title: String, _ entries: [BinEntry], remote: Bool = false,
                            operation: @escaping (BinEntry) throws -> Void) {
        maintain(title, remote: remote, recycling: true) { [self] in
            let flag = DispatchQueue.main.sync { self.copying }
            var failed = [String]()
            var nextUpdate = Date.distantPast
            for (offset, entry) in entries.enumerated() {
                if flag?.value == true {
                    return "已停止，已处理 \(offset) 组，未完成 \(entries.count - offset + failed.count) 组。"
                }
                do {
                    #if LUMA2
                    var retries = [1, 2, 4, 8, 16, 30].makeIterator()
                    while true {
                        do { try operation(entry); break }
                        catch DeviceFailure.connection {
                            guard entry.pathBatch == nil, !entry.retained.isEmpty, let delay = retries.next() else {
                                throw DeviceFailure.connection
                            }
                            DispatchQueue.main.async { [self] in
                                transfers.details = "已处理 \(offset)/\(entries.count) 组 · NAS 断线，\(delay) 秒后重新核验"
                            }
                            for _ in 0..<(delay * 10) where flag?.value != true { Thread.sleep(forTimeInterval: 0.1) }
                            if flag?.value == true { return "已停止，剩余 \(entries.count - offset + failed.count) 组未清理。" }
                        }
                    }
                    #else
                    try operation(entry)
                    #endif
                } catch {
                    if error is ArchiveSyncRequired || error is DeviceFailure {
                        return "已停止，完成 \(offset - failed.count) 组，未完成 \(entries.count - offset + failed.count) 组。 " + error.localizedDescription
                    }
                    failed.append(entry.title + " · " + error.localizedDescription)
                }
                let done = offset + 1
                if done == entries.count || Date() >= nextUpdate {
                    let detail = "已处理 \(done)/\(entries.count) 组 · 未完成 \(failed.count)"
                    nextUpdate = Date().addingTimeInterval(0.2)
                    DispatchQueue.main.async { [self] in
                        transfers.details = detail
                        transfers.fraction = Double(done) / Double(entries.count)
                    }
                }
            }
            #if LUMA2
            if failed.isEmpty {
                let action = title == "恢复照片" ? "已恢复" : "已清理"
                return "\(action) \(entries.count) 组照片"
            }
            #endif
            return "完成 \(entries.count - failed.count) 组，未完成 \(failed.count) 组。" + (failed.first ?? "")
        }
    }

    #if !LUMA2
    func purge() { purge(transfers.trash) }
    #endif

    func purge(_ selection: [BinEntry]) {
        let nasRoot = root
        let entries = selection.filter { $0.expired || $0.canReviewEarly(nasRoot: nasRoot) }
        let files = entries.flatMap(\.members)
        guard !files.isEmpty else {
            #if LUMA2
            alert("没有可清理的文件", "未满一个月时仅可清理在当前 NAS 有整组核验记录的 Mac 归档副本。")
            #else
            alert("没有可清理的文件", "只清理已软删除超过一个月的文件。")
            #endif
            return
        }
        let size = ByteCountFormatter.string(fromByteCount: files.reduce(0) { $0 + $1.stamp.size }, countStyle: .file)
        let paths = entries.flatMap { entry in
            entry.members.map { $0.original.path + "  →  " + $0.location(entry.id).path }
        }
        let early = entries.filter { !$0.expired }.count
        let notice = early > 0 ? "含 \(early) 组未满一个月的 Mac 副本，按 NAS 索引核对后清理，核验失败的组会保留。\n" : ""
        let protected = selection.count - entries.count
        let skipped = protected > 0 ? "另有 \(protected) 组在保留期内，将保留。\n" : ""
        let archives = entries.filter { $0.canReviewEarly(nasRoot: nasRoot) }
        #if LUMA2
        if entries.contains(where: { $0.pathBatch == nil && !$0.retained.isEmpty }) {
            guard let state = sharedCheckpoint, state.complete, state.root == nasRoot,
                  state.protected == true, state.revoked != true else {
                alert("暂停清理", ArchiveSyncRequired().localizedDescription)
                return
            }
        }
        #endif
        let risk = archives.isEmpty ? "" : "仅在 NAS 在线、共享图库已同步且两端特征一致时清理。按数据库记录比对，不实时确认 NAS 原片存在。若 NAS 删除或修改尚未同步，或抽样未发现损坏，可能丢失最后一份可用副本。\n"
        let preview = skipped + notice + risk + paths.joined(separator: "\n")
        guard confirm("永久清理 \(files.count) 个文件 · \(size)？", "仅限以下原位置对应的 Luma 回收站文件。\n" + preview, "继续清理") else { return }
        let last = entries.filter { $0.retained.isEmpty }.count
        if last > 0 && !confirm("永久删除 \(last) 组照片的所有已回收副本？",
                                 "这可能包含最后一份原片。永久清理后无法恢复。", "确认永久删除") { return }
        #if LUMA2
        guard copying == nil, !transfers.busy, transfers.active == nil else { toast("请等待当前任务完成"); return }
        do { try PendingCleanup.record(entries, in: transfers.trash) }
        catch { alert("无法保存清理范围", error.localizedDescription); return }
        let database = db.url
        #endif
        var verification: ArchiveVerification?
        processBin("清理回收站", entries) { entry in
            #if LUMA2
            if verification == nil && entry.canReviewEarly(nasRoot: nasRoot) {
                verification = ArchiveVerification(root: nasRoot, database: database,
                    groups: archives.map { $0.retained.map(\.original) }, peer: try MacDevice.saved())
            }
            #endif
            try entry.purge(allowLastCopy: last > 0, nasRoot: nasRoot, verification: verification)
        }
    }
}

extension Browser {
    func deleteCurrent() {
        guard !singlePhoto else { toast("单张打开时原片只读，请先打开文件夹以核对完整照片组"); return }
        guard let photo = current, copying == nil, !macLoading, scanning == nil else {
            toast("请选中一张照片并等待当前任务完成")
            return
        }
        var ids = Set(copies(of: photo).map(\.id))
        let links = db.locations
        var edges = [(String,String,[Proof])]()
        for job in transfers.jobs where job.route != .card {
            for (id, group) in job.proofs {
                guard let first = group.first else { continue }
                let dst = first.destination.deletingLastPathComponent().path + "/" + (id as NSString).lastPathComponent
                edges.append((id, dst, group))
            }
        }
        repeat {
            let count = ids.count
            for (a,b,_) in edges where ids.contains(a) || ids.contains(b) { ids.insert(a); ids.insert(b) }
            if ids.count == count { break }
        } while true
        guard ids.isDisjoint(with: mac.previousOnly) else {
            toast(LocalIndex.readOnlyNotice); return
        }
        #if LUMA2
        guard !db.identities.corrections.previousCopies.missingCopy(in: ids) else {
            toast("无法确认所有副本，请连接原图库并重新核验。"); return
        }
        #endif
        let allPhotos = (mac.photos + library).filter { ids.contains($0.id) }
        if allPhotos.contains(where: \.needsIdentity) {
            withIdentified(allPhotos) { [weak self] _ in self?.deleteCurrent() }
            return
        }
        let known = Set(allPhotos.map(\.id))
        guard photo.evidence != nil, allPhotos.contains(where: { $0.id == photo.id && $0.evidence == photo.evidence && $0.files == photo.files && $0.sharedDigests == photo.sharedDigests }),
              allPhotos.allSatisfy({ db.identity($0) == db.identity(photo) }) else {
            alert("副本已拆分", "核验记录包含其他照片身份，无法整组回收。")
            return
        }
        guard known == ids, links.allSatisfy({ ids.contains($0.key) == ids.contains($0.value) }),
              allPhotos.allSatisfy({ !isRecyclePath($0.folder) &&
                ($0.folder == target.path || $0.folder.hasPrefix(target.path + "/") ||
                 (!root.isEmpty && ($0.folder == root || $0.folder.hasPrefix(root + "/")))) })
        else {
            alert("无法确认所有副本", "请连接原图库并补同步。仅允许删除接收目录和当前照片来源内的已确认照片。")
            return
        }
        guard allPhotos.allSatisfy({ s in
            s.files.allSatisfy { validMember($0, stem: s.stem) } && dir(s.folder).standardizedFileURL.path == s.folder
        }) else { alert("无效的照片路径", "请刷新图库。"); return }
        let paths = Set(allPhotos.flatMap { s in s.files.map(s.path) })
        var expected = [String: BinMember]()
        for (a,_,group) in edges where ids.contains(a) {
            for proof in group {
                for member in [proof.localSource, proof.savedCopy] where expected[member.original.path] == nil {
                    expected[member.original.path] = member
                }
            }
        }
        guard ids.count == 1 || Set(expected.keys) == paths else {
            alert("照片组内容已变化", "请先重新核验备份。"); return
        }
        let locations = paths.sorted().joined(separator: "\n")
        guard confirm("将「\(photo.stem)」的 \(ids.count) 份副本移入回收站？",
            "共 \(paths.count) 个文件，包括同组附属文件。\(recycleCatalogNotice)超过一个月后可手动永久清理。\n" + locations,
            "回收以上副本") else { return }
        let stamps = expected
        let remote = allPhotos.contains { !root.isEmpty && ($0.folder == root || $0.folder.hasPrefix(root + "/")) }
        maintain("删除照片", remote: remote, recycling: true) {
            try BinEntry.deletion(allPhotos, expected: stamps).store()
            return "已移入 Luma 回收站，可按原位置恢复。"
        }
    }
}
