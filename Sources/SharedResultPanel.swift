#if LUMA2
import AppKit

private enum ResultSetup: Error { case unpaired }

extension Browser {
    private var readyToSyncResults: Bool {
        !singlePhoto && !root.isEmpty && scanning == nil && sharedSync == nil && resultSync == nil &&
            !macLoading && copying == nil && !clearingAnalysis && !clearingPoseCache && !transfers.busy
    }

    private var sharedInventory: LibraryCheckpoint? {
        guard let state = sharedCheckpoint, state.root == root, state.complete,
              state.protected == true, state.ratingService != nil else { return nil }
        return state
    }

    func showSharedResults() {
        if let active = resultSync {
            if confirm("正在同步本机 AI 结果", resultProgress, "停止同步") { active.stop() }
            return
        }
        guard !singlePhoto else { return toast("请先用 ⌘O 选择与 NAS 原片根目录对应的文件夹") }
        guard !root.isEmpty else { return settings() }
        guard readyToSyncResults else { return toast("请等图库更新或清理完成") }
        if let state = sharedInventory { return chooseResults(state) }

        // Read only local preferences here. Do not access a credential until Sync is pressed.
        let path = root, url = db.url, flag = StopFlag()
        resultSync = flag
        resultProgress = "读取本机同步设置"
        DispatchQueue.global(qos: .utility).async {
            let saved = Result { try SharedLibrary(url, inventory: .results).checkpoint() }
            DispatchQueue.main.async { [self] in
                guard resultSync === flag else { return }
                resultSync = nil
                guard !flag.value, root == path, readyToSyncResults, sharedInventory == nil else { return }
                do {
                    let state = try saved.get()
                    chooseResults(state?.root == path ? state : nil)
                } catch { alert("无法读取本机同步设置", error.localizedDescription) }
            }
        }
    }

    private func chooseResults(_ state: LibraryCheckpoint?) {
        let standalone = sharedInventory == nil, path = root
        let intro = standalone
            ? "请核对来源与 NAS 原片根目录对应。先获取授权和照片索引，再同步所选结果。保留当前浏览方式，不同步评分、收藏、相册或人工标注。\n" + root
            : "仅与已配对的 NAS 同步获准且摘要一致的结果。"
        let panel = NSAlert()
        panel.messageText = "同步本机 AI 结果"
        panel.informativeText = """
            \(intro)

            网格包含估计体形、整张照片的人体关节、相机参数与画面摘要。不会发送原片、查询或 Mac 路径。已上传内容需在 NAS 单独清理。

            \(resultSummary.isEmpty ? "在「任务」中查看进度或停止同步。" : resultSummary)
            """
        func option(_ title: String, _ selected: Bool) -> NSButton {
            let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            button.state = selected ? .on : .off
            return button
        }
        let gemma = option("Gemma 2 · 560 向量（上传并接收，768 维）", state?.resultSelection?.gemma == true)
        let meshes = option("上传照片转白模的 SAM 原生网格和识别结果", state?.resultSelection?.meshes == true)
        let legacy = option("仅本次允许读取匹配旧网格的 Mac 原片，核验画面和焦距", false)
        let follow = option("以后手动同步此共享图库时也同步所选结果", state?.resultSelection != nil)
        let stack = NSStackView(views: [gemma, meshes, legacy, follow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.setFrameSize(stack.fittingSize)
        panel.accessoryView = stack
        panel.addButton(withTitle: "同步所选")
        let canSave = state?.complete == true || state?.resultSelection != nil
        if canSave { panel.addButton(withTitle: "仅保存设置") }
        panel.addButton(withTitle: "取消")
        let action = panel.runModal()
        guard action == .alertFirstButtonReturn || (canSave && action == .alertSecondButtonReturn) else { return }
        let selected = SharedResultSelection(gemma: gemma.state == .on, meshes: meshes.state == .on)
        let now = action == .alertFirstButtonReturn
        guard !selected.isEmpty || (!now && follow.state == .off) else { return toast("请先勾选要同步的结果") }
        if !now && follow.state == .on && state?.complete != true {
            return toast("索引尚未完成，请点「同步所选」继续，或取消跟随")
        }
        guard readyToSyncResults, root == path, standalone == (sharedInventory == nil),
              standalone || sharedInventory?.cursor == state?.cursor else { return toast("图库已变化，请重试") }
        syncResults(using: sharedDevice, selection: selected, follow: follow.state == .on,
                    verifyLegacy: legacy.state == .on, saveOnly: !now, displayed: state)
    }

    func syncResults(using paired: @escaping () throws -> LibraryDevice?, selection: SharedResultSelection,
                     follow: Bool, verifyLegacy: Bool, saveOnly: Bool = false, displayed: LibraryCheckpoint? = nil) {
        guard readyToSyncResults, !selection.isEmpty || (saveOnly && !follow) else { return }
        let database = db.url, path = root, flag = StopFlag()
        let state = sharedInventory, preference = follow ? selection : nil
        let standalone = state == nil, resumeAnalysis = semanticTask != nil
        resultSync = flag
        resultProgress = saveOnly ? "保存同步设置" : "核对设备配对和授权"
        if !saveOnly { toast("正在核对本机 AI 结果 · 可继续选片") }
        DispatchQueue.global(qos: .utility).async { [self] in
            let task = Result<Void, Error> {
                let library = try SharedLibrary(database, inventory: standalone ? .results : .shared)
                func save(_ checkpoint: LibraryCheckpoint, _ choice: SharedResultSelection?) throws {
                    guard checkpoint.root == path else { throw SharedResultFailure.inventory }
                    guard checkpoint.resultSelection != choice else { return }
                    let updated = try library.configureResults(choice, for: checkpoint)
                    if !standalone {
                        DispatchQueue.main.async { [self] in
                            if root == path, sharedCheckpoint?.cursor == updated.cursor { sharedCheckpoint = updated }
                        }
                    }
                }
                try flag.checkpoint()
                if saveOnly {
                    guard let displayed else { throw SharedResultFailure.inventory }
                    return try save(displayed, preference)
                }
                // Revocation is local, even when this one-shot connection fails.
                if let previous = displayed ?? state {
                    try save(previous, previous.resultSelection?.retaining(preference))
                }
                guard let device = try paired() else { throw ResultSetup.unpaired }
                if let expected = (displayed ?? state)?.ratingService, expected != device.serviceID {
                    throw DeviceFailure.identity
                }
                try flag.checkpoint()
                let snapshot: SharedSnapshot
                if let state {
                    guard let current = try library.snapshot(root: path), current.state.cursor == state.cursor else {
                        throw SharedResultFailure.inventory
                    }
                    snapshot = current
                } else {
                    try DispatchQueue.main.sync {
                        guard resultSync === flag, root == path, !singlePhoto, sharedSync == nil, scanning == nil,
                              copying == nil, !clearingAnalysis, !clearingPoseCache, !transfers.busy,
                              sharedInventory == nil else { throw SharedResultFailure.inventory }
                        sharedSync = flag
                        resultProgress = "核对 NAS 授权与 AI 排除"
                        stopSemanticAnalysis()
                    }
                    snapshot = try library.resultInventory(device, root: path, flag: flag) { page in
                        DispatchQueue.main.async { [self] in
                            if resultSync === flag { resultProgress = "已核对 NAS 索引 " + String(page) + " 页" }
                        }
                    }
                }
                try flag.checkpoint()
                // If a full clear revoked a preselected grant while fetching
                // this inventory, require the user to make a fresh selection.
                if preference?.meshes == true, (displayed ?? state)?.resultSelection?.meshes == true,
                   snapshot.state.resultSelection?.meshes != true {
                    throw SharedResultFailure.changed
                }
                try save(snapshot.state, preference)
                try exchangeResults(library, device: device, snapshot: snapshot, selection: selection,
                                    flag: flag, following: false, verifyLegacy: verifyLegacy)
            }
            DispatchQueue.main.async { [self] in
                guard resultSync === flag else { return }
                resultSync = nil
                if sharedSync === flag {
                    sharedSync = nil
                    if root == path && resumeAnalysis { scheduleSemanticAnalysis() }
                }
                guard root == path else { return }
                switch task {
                case .failure(ResultSetup.unpaired):
                    guard !flag.value else { return toast("同步已停止") }
                    return settings(tab: 4)
                case .failure(let error):
                    var reason = error.localizedDescription
                    if standalone, let failure = error as? SharedResultFailure,
                       failure == .inventory || failure == .changed {
                        reason = "索引或授权已变化，请重试「同步本机 AI 结果」"
                    }
                    resultSummary = (flag.value ? "同步已停止" : "同步中断 · " + reason) + "\n" + resultProgress
                case .success:
                    if saveOnly { return toast(preference == nil ? "已关闭跟随同步" : "已保存跟随同步设置") }
                }
                toast(resultSummary.replacingOccurrences(of: "\n", with: "  "))
            }
        }
    }

    // Run only after an approved manual action. No network waits or SQLite
    // readers on the main queue. Do not change the displayed selection.
    func exchangeResults(_ library: SharedLibrary, device: LibraryDevice, snapshot: SharedSnapshot,
                         selection: SharedResultSelection, flag: StopFlag, following: Bool, verifyLegacy: Bool) throws {
        let state = snapshot.state
        guard let policy = try library.protection(), policy.service == device.serviceID,
              state.ratingService == device.serviceID, policy.root == state.root, !policy.pending,
              library.inventory == .results || !policy.hasLocalChanges(directory: library.policyURL.deletingLastPathComponent()) else {
            throw SharedResultFailure.inventory
        }
        let (local, corrections, exclusions, generation) = DispatchQueue.main.sync {
            (mac.photos, db.identities.corrections, localAIExcluded, macGeneration)
        }
        let transfer = SharedResults(directory: library.policyURL.deletingLastPathComponent(), snapshot: snapshot,
                                     policy: policy, local: local, corrections: corrections, exclusions: exclusions,
                                     inventory: library.inventory)
        func verify() throws {
            guard DispatchQueue.main.sync(execute: {
                self.root == state.root && self.macGeneration == generation && self.localAIExcluded == exclusions &&
                self.db.identities.corrections.events.count == corrections.events.count &&
                !self.clearingAnalysis && !self.clearingPoseCache && self.copying == nil &&
                (following ? self.sharedSync === flag : (self.resultSync === flag && (self.sharedSync == nil || self.sharedSync === flag)))
            }), let current = try library.checkpoint(), current.cursor == state.cursor,
                !following || current.resultSelection == selection,
                Set(LibrarySettings().aiExclusions) == exclusions else { throw SharedResultFailure.inventory }
        }
        do {
            let report = try transfer.run(selection, service: device.serviceID, flag: flag, following: following,
                                          verifyLegacy: verifyLegacy, check: verify, call: device.call) { update in
                let message = update.progress(selection)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if following, self.sharedSync === flag { self.job = message; self.needsDisplay = true }
                    else if self.resultSync === flag { self.resultProgress = message }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.root == state.root else { return }
                self.resultSummary = report.summary(selection)
            }
        } catch DeviceFailure.unauthorized {
            try library.quarantine(root: state.root, device: device)
            throw DeviceFailure.unauthorized
        } catch SharedResultFailure.changed {
            try library.quarantine(root: state.root, device: device)
            throw SharedResultFailure.changed
        }
    }
}
#endif
