import SwiftUI

struct SharedReport {
    var matches = [Shot]()
    var unknown = [Shot]()
    var conflicts = [Shot]()
}

extension Browser {
    var sharedReport: SharedReport {
        let known = Set(db.identities.cached.values.map(\.digest))
        var report = SharedReport()
        for shot in library {
            guard let digest = shot.evidence?.digest else { continue }
            if db.identities.corrections.sharedDigest(shot) == nil || db.conflict(shot) != nil
                || db.identities.cached[shot.id].map({ $0.digest != digest }) == true {
                report.conflicts.append(shot)
            } else if known.contains(digest) {
                report.matches.append(shot)
            } else {
                report.unknown.append(shot)
            }
        }
        return report
    }
}

private struct SharedMatches: View {
    let report: SharedReport
    let stale: [String]
    @State private var category = 0
    @State private var query = ""

    var body: some View {
        let photos = [report.conflicts, report.unknown, report.matches, []][category]
        VStack {
            Picker("匹配结果", selection: $category) {
                Text("冲突 \(report.conflicts.count)").tag(0)
                Text("未知 \(report.unknown.count)").tag(1)
                Text("匹配 \(report.matches.count)").tag(2)
                if !stale.isEmpty { Text("历史待核对 \(stale.count)").tag(3) }
            }.pickerStyle(.segmented)
            TextField("按文件名或路径筛选", text: $query)
            if category == 3 {
                let rows = query.isEmpty ? stale : stale.filter { $0.localizedCaseInsensitiveContains(query) }
                List(rows.indices, id: \.self) { Text(rows[$0]).textSelection(.enabled) }
            } else {
                List(query.isEmpty ? photos : photos.filter { $0.path($0.main).localizedCaseInsensitiveContains(query) },
                     id: \.id) { shot in
                    Text(shot.path(shot.main)).textSelection(.enabled)
                }
            }
        }.frame(width: 500, height: 220)
    }
}

extension Browser {
    var sharedRatingMode: SharedRatingMode {
        #if LUMA2
        if sharedCheckpoint == nil, let grant = macRatingGrant { return grant.mode }
        #endif
        guard let state = sharedCheckpoint, state.root == root else { return .manual }
        return state.ratingMode ?? .manual
    }

    var sharedRatingStatus: String {
        #if LUMA2
        if sharedCheckpoint?.revoked == true { return "设备已撤销，请重新配对" }
        #endif
        var text = sharedRatingMode.title
        let local = db.identities.pendingLocal.count
        if local > 0 { text += " · 本机未同步 \(local) 组" }
        let conflicts = combined.sharedConflicts.count
        if conflicts > 0 { text += " · 冲突 \(conflicts)" }
        guard sharedRatingMode != .off else { return text }
        if ratingExchange != nil { return text + " · 正在核对" }
        if !sharedRatingMessage.isEmpty { return text + " · " + sharedRatingMessage }
        #if LUMA2
        if sharedCheckpoint == nil && macRatingGrant != nil { return text + " · 等待共享清单" }
        #endif
        if sharedCheckpoint?.ratingsReconciled != true { return text + " · 请先同步图库" }
        return text
    }

    var sharedRatingSummary: String { ratingSummary().0 }

    func sharedRatingsEdited(_ edits: [RatingChange]) {
        #if LUMA2
        guard !singlePhoto, !root.isEmpty, sharedRatingMode != .off else { return }
        if sharedCheckpoint == nil {
            guard macRatingGrant != nil, edits.contains(where: { $0.field == nil }) else { return }
        } else {
            guard sharedCheckpoint?.ratingsReconciled == true,
                  edits.contains(where: { $0.field == nil || combined.shares($0.photo) }) else { return }
        }
        if sharedRatingMode == .automatic { ratedOriginalsEdited(edits) }
        #else
        guard sharedCheckpoint?.ratingsReconciled == true, sharedRatingMode != .off,
              edits.contains(where: { combined.shares($0.photo) }) else { return }
        #endif
        scheduleRatingCheck()
    }

    func scheduleRatingCheck() {
        guard !singlePhoto, !root.isEmpty, sharedRatingMode != .off else { return }
        sharedRatingMessage = "待提交"
        guard sharedRatingMode == .automatic else { return }
        ratingWakeup?.cancel()
        let wakeup = DispatchWorkItem { [weak self] in
            #if LUMA2
            if self?.checkingProtection == true { self?.pendingRatingCheck = true }
            #endif
            self?.pollProtection()
        }
        ratingWakeup = wakeup
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: wakeup)
    }

    func showSharedRatingSync() {
        #if LUMA2
        sharedDialog()
        #else
        guard sharedCheckpoint != nil else { sharedDialog(); return }
        let dialog = NSAlert()
        dialog.messageText = "Mac 与 Web · 共享评分与整理"
        dialog.informativeText = """
            \(root)
            \(sharedRatingStatus)
            \(sharedRatingSummary)

            自动模式在打开图库时及每 30 秒双向交换评分、收藏、标签和普通相册。只同步已匹配的照片，不移动原片。LrC 同步单独设置。
            手动模式请到「共享图库」同步。关闭后更新共享图库也会跳过评分与整理，本机改动继续保留。授权、删除和 AI 排除检查始终运行。
            """
        let picker = NSPopUpButton()
        picker.addItems(withTitles: SharedRatingMode.allCases.map(\.title))
        picker.selectItem(withTitle: sharedRatingMode.title)
        picker.frame.size = NSSize(width: 240, height: 26)
        dialog.accessoryView = picker
        dialog.addButton(withTitle: "保存模式")
        dialog.addButton(withTitle: "取消")
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        do {
            let mode = SharedRatingMode.allCases[picker.indexOfSelectedItem]
            try configureSharedRatings(mode)
            if mode == .automatic { pollProtection() }
            toast("共享评分 · " + sharedRatingStatus)
        } catch { alert("无法切换共享评分同步", error.localizedDescription) }
        #endif
    }

    func configureSharedRatings(_ mode: SharedRatingMode) throws {
        guard let state = sharedCheckpoint, state.root == root, sharedSync == nil, scanning == nil else {
            throw fault("请先完成共享图库同步")
        }
        sharedCheckpoint = try SharedLibrary(db.url).configureRatings(mode, for: state)
        needsDisplay = true
    }

    private func ratingSummary() -> (String, [String]) {
        let photos = Set(library.compactMap(db.identities.corrections.sharedDigest))
        guard let counts = try? db.identities.ratingCounts(photos) else { return ("共享评分待核对", []) }
        var names = [String: String]()
        if counts.stale > 0 || !counts.missing.isEmpty {
            let disputed = Set((counts.conflicts + counts.missing).map(RatingChange.photoID))
            for shot in library {
                if let id = db.identities.corrections.sharedDigest(shot), disputed.contains(id) {
                    names[id] = shot.path(shot.main)
                }
            }
        }
        func display(_ key: String) -> String {
            let id = RatingChange.photoID(key)
            let field = key == id ? "评分" : PhotoCollection.title(String(key.dropFirst(id.count + 1)))
            return (names[id] ?? id) + " · " + field
        }
        let stale = counts.conflicts.map { "撤销未生效 · " + display($0) }
            + counts.missing.map { "当前服务缺少历史 · " + display($0) }
        return ("评分与整理待提交 \(counts.pending) 条    ·    未生效的撤销 \(counts.stale) 条 · 服务缺少历史 \(counts.missing.count) 条", stale)
    }

    func sharedDialog(completed: Bool = false) {
        #if LUMA2
        guard !root.isEmpty, !singlePhoto else { return settings(tab: 4) }
        guard let state = sharedCheckpoint else {
            if macRatingGrant != nil || networkFolder || LibrarySettings().share != nil {
                resumePairedLibrary()
            } else {
                // An arbitrary local folder is not evidence of a NAS mapping.
                guard confirm("关联共享图库", "请确认当前文件夹对应已配对 NAS 的原片根目录。\n" + root, "关联图库") else { return }
                do {
                    guard let device = try sharedDevice() else { return settings(tab: 4) }
                    configureMacRatings(.automatic, pairing: device.pairingID)
                    resumePairedLibrary()
                } catch { toast(error.localizedDescription) }
            }
            return
        }
        if state.revoked == true { return settings(tab: 4) }
        let panel = NSAlert()
        panel.messageText = "共享图库"
        panel.informativeText = "已索引 \(library.count) / \(state.total) 组 · \(online ? "原片可用" : "原片暂不可用")\n"
            + sharedRatingStatus + "\n" + sharedRatingSummary
        panel.addButton(withTitle: "完成")
        panel.addButton(withTitle: "立即核对")
        if state.ratingMode == .off { panel.addButton(withTitle: "恢复评分同步") }
        else if !combined.sharedConflicts.isEmpty { panel.addButton(withTitle: "核对评分冲突") }
        switch panel.runModal() {
        case .alertSecondButtonReturn: resumePairedLibrary()
        case .alertThirdButtonReturn:
            if state.ratingMode == .off {
                do { try configureSharedRatings(.automatic); resumePairedLibrary() }
                catch { toast(error.localizedDescription) }
            } else { reviewSharedRatings() }
        default: break
        }
        #else
        guard !singlePhoto else { toast("共享前请用 ⌘O 选择 NAS 照片文件夹"); return }
        if let sharedSync {
            sharedSync.stop()
            toast("正在停止，可稍后续传")
            return
        }
        #if LUMA_PREVIEW
        guard root == LibrarySettings.demo else { toast("请先返回内置示例，再同步测试图库"); return }
        #endif
        guard !root.isEmpty else { settings(); return }
        guard scanning == nil, copying == nil else { toast("请等待当前任务结束"); return }
        let panel = NSAlert()
        panel.messageText = "共享图库 · NAS 索引"
        let automatic = NSButton(checkboxWithTitle: "完成后每 30 秒自动同步评分、收藏、标签和普通相册",
                                 target: nil, action: nil)
        if let state = sharedCheckpoint {
            let report = sharedReport
            let (summary, stale) = ratingSummary()
            let date = state.lastSync?.formatted(date: .numeric, time: .shortened) ?? "尚未完成"
            panel.informativeText = """
                上次完成索引 \(date)    ·    \(online ? "来源已连接" : "原片离线或未检查")
                已索引 \(library.count) / \(state.total) 组\(state.complete ? "" : " · 待续传")
                旧评分待核对 \(db.legacy.unmatched.count) 条    ·    排除 \(state.excluded.count) 个目录    ·    AI 排除 \(state.aiExcluded.count) 个目录

                共享评分 · \(sharedRatingStatus)    ·    在「图库 → 共享评分与整理」中切换模式
                \(summary)
                未知表示未找到本机身份。人工拆分、路径换图或评分冲突请核对照片信息栏，未匹配的旧评分可在侧栏处理。
                """
            let list = NSHostingView(rootView: SharedMatches(report: report, stale: stale))
            list.setFrameSize(list.fittingSize)
            panel.accessoryView = list
        } else {
            #if LUMA_PREVIEW
            automatic.state = .off
            #else
            automatic.state = .on
            automatic.sizeToFit()
            panel.accessoryView = automatic
            #endif
            panel.informativeText = """
                确认当前来源与 Server 的 NAS 原片根目录对应。同步后将使用共享索引浏览此来源。
                \(root)

                本机未同步 \(db.identities.pendingLocal.count) 组。只核对当前来源和已选 Mac 文件夹中的修改。
                首次同步前备份本机评分库，双向同步已匹配照片的评分、收藏、标签、普通相册、智能相册条件、续选位置、人物标注与历史，并同步模特档案。只按照片内容匹配，不移动原片，不上传本机路径和缓存设置。
                """
        }
        if sharedCheckpoint != nil, library.contains(where: { db.conflict($0) != nil }) {
            panel.addButton(withTitle: "核对评分冲突")
            panel.addButton(withTitle: completed ? "完成" : "同步 / 续传")
            if !completed { panel.addButton(withTitle: "取消") }
            let action = panel.runModal()
            if action == .alertFirstButtonReturn { reviewSharedRatings(); return }
            guard !completed, action == .alertSecondButtonReturn else { return }
        } else {
            if completed { _ = panel.runModal(); return }
            panel.addButton(withTitle: sharedCheckpoint == nil ? "备份并同步" : "同步 / 续传")
            panel.addButton(withTitle: "取消")
            guard panel.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            guard let device = try sharedDevice() else { settings(tab: 4); return }
            let first: SharedRatingMode? = sharedCheckpoint == nil ? (automatic.state == .on ? .automatic : .manual) : nil
            syncShared(using: device, mode: first)
        } catch { alert("无法读取设备", error.localizedDescription) }
        #endif
    }

    func syncShared(using device: MacDevice, showReport: Bool = true, mode requested: SharedRatingMode? = nil) {
        guard sharedSync == nil, scanning == nil, copying == nil, !root.isEmpty, !singlePhoto else { return }
        #if LUMA_PREVIEW
        guard root == LibrarySettings.demo, db.directory.path == support.path else { return }
        usesSharedIndex = true
        #endif
        ratingExchange?.stop()
        ratingWakeup?.cancel()
        let path = root, url = db.url, flag = StopFlag()
        #if LUMA2
        let firstMode = sharedCheckpoint == nil ? (requested ?? macRatingMode) : nil
        #else
        let firstMode = requested
        #endif
        stopSemanticAnalysis()
        sharedSync = flag
        scanning = flag
        job = "正在核对共享图库"
        cancelWarm()
        // Suspend access to the old NAS list until the server's invalidations
        // have been committed. The Mac library stays available.
        library = []
        byDate = [:]
        dates = []
        recount()
        if !onMac || semanticQuery != nil { rebuild() }
        needsDisplay = true
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result {
                let shared = try SharedLibrary(url)
                try shared.prepare()
                while !flag.value {
                    if try autoreleasepool(invoking: { try shared.receive(device, root: path, flag: flag, firstRatingMode: firstMode).complete }) { break }
                }
                if !flag.value, let snapshot = try shared.snapshot(root: path), snapshot.state.complete {
                    let mode = requested ?? snapshot.state.ratingMode ?? .manual
                    try syncRatings(device, snapshot: snapshot, flag: flag, mode: mode)
                    if !flag.value {
                        try shared.finishRatings(cursor: snapshot.state.cursor, mode: mode)
                        #if LUMA2
                        let selected = SharedResultSelection(gemma: true, meshes: snapshot.state.resultSelection?.meshes == true)
                        try exchangeResults(shared, device: device, snapshot: snapshot, selection: selected,
                                            flag: flag, following: true, verifyLegacy: false)
                        #else
                        try shared.syncSemantics(device, snapshot: snapshot, service: semantic, flag: flag)
                        #endif
                    }
                }
            }
            DispatchQueue.main.async { [self] in
                if sharedSync === flag { sharedSync = nil }
                guard root == path, scanning === flag else { return }
                scanning = nil
                load(report: showReport && !flag.value && (try? result.get()) != nil, checkShared: false)
                if case .failure(let error) = result {
                    toast("同步中断 · " + error.localizedDescription)
                }
            }
        }
    }
}

private final class ConflictSelection: ObservableObject {
    @Published var ids = Set<String>()
    @Published var choice: RatingDecision.Choice = .local { didSet { ids.removeAll() } }
}

private struct RatingConflicts: View {
    let rows: [RatingDecision]
    @ObservedObject var selection: ConflictSelection

    private func label(_ value: Int?) -> String {
        guard let value else { return "需逐张核对" }
        return value == 0 ? "清分" : "\(value) 星"
    }

    var body: some View {
        VStack {
            HStack {
                Picker("采用", selection: $selection.choice) {
                    Text("本机").tag(RatingDecision.Choice.local)
                    Text("其他设备").tag(RatingDecision.Choice.remote)
                    if rows.contains(where: { $0.highest != nil }) {
                        Text("首次正星取最高").tag(RatingDecision.Choice.highest)
                    }
                }.pickerStyle(.segmented)
                Button("全选可用项") {
                    selection.ids = Set(rows.filter { $0.value(selection.choice) != nil }.map(\.id))
                }
                Button("取消全选") { selection.ids = [] }
            }
            List(rows) { row in
                let value = row.value(selection.choice)
                Toggle(isOn: Binding(get: { selection.ids.contains(row.id) }, set: { selected in
                    if selected { selection.ids.insert(row.id) } else { selection.ids.remove(row.id) }
                })) {
                    HStack {
                        Text(row.shot.path(row.shot.main)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("本机 \(label(row.local))    ·    其他设备 \(label(row.remote))")
                        Text("→  " + label(value)).bold()
                    }
                }.disabled(value == nil)
            }
            Text("已选 \(selection.ids.count) / \(rows.count) 张").foregroundStyle(.secondary)
        }.frame(width: 650, height: 300)
    }
}

extension Browser {
    private func reviewSharedRatings() {
        do {
            let rows = try ratingDecisions()
            let selection = ConflictSelection()
            let panel = NSAlert()
            panel.messageText = "核对共享评分冲突"
            panel.informativeText = "按照片身份合并。多端意见不一致时，也可以在「评分冲突」筛选里逐张重新打分。修改将在下次同步时提交。"
            let list = NSHostingView(rootView: RatingConflicts(rows: rows, selection: selection))
            list.setFrameSize(list.fittingSize)
            panel.accessoryView = list
            panel.addButton(withTitle: "取消")
            panel.addButton(withTitle: "应用所选评分")
            guard panel.runModal() == .alertSecondButtonReturn, !selection.ids.isEmpty else { return }
            try resolveRatings(rows.filter { selection.ids.contains($0.id) }, choosing: selection.choice)
            toast("已解决 \(selection.ids.count) 张 · 待同步")
        } catch { alert("未更改评分", error.localizedDescription) }
    }
}

extension Browser {
    // Administrative changes always take precedence over replaying offline edits.
    func pollProtection() {
        #if LUMA2
        pollPairedLibrary()
        #else
        guard !checkingProtection, scanning == nil, copying == nil,
              sharedSync == nil, !clearingAnalysis else { return }
        checkingProtection = true
        ratingWakeup?.cancel()
        let path = root, database = db.url, credential = sharedDevice
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { DispatchQueue.main.async { self?.checkingProtection = false } }
            guard let library = try? SharedLibrary(database), let saved = try? library.protection() else { return }
            func status(_ message: String) {
                DispatchQueue.main.async {
                    guard let self, self.root == path, self.sharedRatingMode == .automatic else { return }
                    self.sharedRatingMessage = message
                }
            }
            guard let device = try? credential() else { status("请检查设备配对"); return }
            do {
                guard saved.service == device.serviceID else { status("设备服务已更改，请核对"); return }
                if saved.quarantineToken != nil {
                    status("授权已撤销或保护记录异常，请同步图库")
                    return
                }
                if !saved.pending, let page = saved.page,
                   try device.call("protection.check", page.stamp)["current"] as? Bool == true,
                   !saved.hasLocalChanges(directory: database.deletingLastPathComponent()) {
                    guard saved.root == path else { return }
                    try self?.exchangeSharedRatings(device, root: path, protection: page)
                    return
                }
            } catch is CancellationError { return }
            catch RatingExchangeInterrupted.protection {
                status("正在核对保护记录")
            } catch DeviceFailure.unauthorized {
                // Persist the denial before allowing any further AI reads.
                status(DeviceFailure.unauthorized.localizedDescription)
            } catch { status(error.localizedDescription); return }
            DispatchQueue.main.async {
                guard let self, self.root == path else { return }
                self.refreshProtection(device, clear: false, protectedRoot: saved.root) { result in
                    if case .failure(let error) = result {
                        self.sharedRatingMessage = error.localizedDescription
                        self.toast(error.localizedDescription)
                    }
                }
            }
        }
        #endif
    }

    func refreshProtection(_ device: MacDevice, clear: Bool, protectedRoot: String? = nil,
                           completion: @escaping (Result<Void, Error>) -> Void) {
        guard sharedSync == nil, !clearingAnalysis, scanning == nil, copying == nil,
              protectedRoot != nil || sharedCheckpoint?.root == root else {
            completion(.failure(fault("请先完成共享图库同步并等待当前任务结束")))
            return
        }
        let path = protectedRoot ?? root, url = db.url
        ratingExchange?.stop()
        stopSemanticAnalysis()
        let flag = StopFlag()
        sharedSync = flag
        if semanticQuery != nil { rebuild() }
        semantic.queue.async {
            let result = Result<Void, Error> {
                let library = try SharedLibrary(url)
                do {
                    if clear { _ = try device.call("protection.clear", ["id": UUID().uuidString]) }
                    _ = try library.reconcileProtection(device, root: path)
                } catch DeviceFailure.unauthorized {
                    try library.quarantine(root: path, device: device)
                    throw DeviceFailure.unauthorized
                }
            }
            DispatchQueue.main.async { [self] in
                if sharedSync === flag { sharedSync = nil }
                if root == path, scanning == nil { load(checkShared: (try? result.get()) != nil) }
                else { scheduleSemanticAnalysis() }
                completion(result)
            }
        }
    }
}
