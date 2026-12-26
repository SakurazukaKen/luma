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
        guard let state = sharedInventory else { return toast("请等待共享清单同步完成") }
        guard confirm("核验旧白模缓存", "读取与旧网格匹配的 Mac 原片，核验画面和焦距后向已配对 NAS 发送人体网格、相机参数和画面摘要。", "核验并同步") else { return }
        syncResults(using: sharedDevice, selection: .init(meshes: true), follow: state.resultSelection?.meshes == true,
                    verifyLegacy: true, displayed: state)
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
                        stopBackgroundAnalysis()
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
                        reason = "索引或授权已变化，请重新核对图库"
                    }
                    resultSummary = (flag.value ? "同步已停止" : "同步中断 · " + reason) + "\n" + resultProgress
                case .success:
                    if saveOnly { return toast(preference == nil ? "已关闭跟随同步" : "已保存跟随同步设置") }
                }
                toast(resultSummary.replacingOccurrences(of: "\n", with: "  "))
            }
        }
    }

    // Automatic and manual exchanges share the same protected inventory.
    // Keep network waits and SQLite readers off the main queue.
    func exchangeResults(_ library: SharedLibrary, device: LibraryDevice, snapshot: SharedSnapshot,
                         selection: SharedResultSelection, flag: StopFlag, following: Bool, verifyLegacy: Bool) throws {
        let pauses = db.owner { holds }
        let selection = SharedResultSelection(gemma: selection.gemma && !pauses.holds(.semanticSync),
                                              meshes: selection.meshes && !pauses.holds(.verify))
        guard !selection.isEmpty else {
            if !following { throw fault("队列已暂停") }
            return
        }
        let state = snapshot.state
        guard let policy = try library.protection(), policy.service == device.serviceID,
              state.ratingService == device.serviceID, policy.root == state.root, !policy.pending,
              library.inventory == .results || !policy.hasLocalChanges(directory: library.policyURL.deletingLastPathComponent()) else {
            throw SharedResultFailure.inventory
        }
        let scope = db.owner { SharedAnalysisScope(self) }
        let checkpoint = ExchangeCheckpoint(library, peer: device, snapshot: snapshot, policy: policy)
        let transfer = SharedResults(directory: library.policyURL.deletingLastPathComponent(), snapshot: snapshot,
                                     policy: policy, local: scope.photos, corrections: scope.corrections, exclusions: scope.exclusions,
                                     inventory: library.inventory)
        func verify() throws {
            if selection.gemma && pauses.holds(.semanticSync) || selection.meshes && pauses.holds(.verify) {
                throw CancellationError()
            }
            guard DispatchQueue.main.sync(execute: {
                scope.matches(self, root: state.root) && !self.clearingPoseCache && self.copying == nil &&
                (following ? self.sharedSync === flag || self.pairedSync === flag : (self.resultSync === flag && (self.sharedSync == nil || self.sharedSync === flag)))
            }) else { throw SharedResultFailure.inventory }
            let current = try checkpoint.check()
            guard !following || !selection.meshes || current.resultSelection?.meshes == true,
                Set(LibrarySettings().aiExclusions) == scope.exclusions else { throw SharedResultFailure.inventory }
        }
        if selection.gemma {
            db.owner { indexSync = flag }
        }
        defer { db.owner { if indexSync === flag { indexSync = nil } } }
        do {
            var report = try transfer.run(selection, service: device.serviceID, flag: flag, following: following,
                                          verifyLegacy: verifyLegacy, check: verify, call: checkpoint.call) { update in
                let message = update.progress(selection)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.pairedSync === flag || self.resultSync === flag { self.resultProgress = message }
                    else if following, self.sharedSync === flag { self.job = message; self.needsDisplay = true }
                }
            }
            if report.prepareSets, library.inventory == .shared, !pauses.holds(.manual), db.owner({ pairedSync !== flag }),
               let libraryID = db.owner({ db.identities.ratingLibrary }), let token = policy.page?.token {
                do {
                    let ratings = try Ratings(db.url)
                    let access = policy.access(local: scope.exclusions)
                    let updated = try ratings.exchangeAutomaticSets(snapshot: snapshot, library: libraryID,
                        service: device.serviceID, token: token, access: access, flag: flag,
                        check: verify, call: checkpoint.call)
                    if updated {
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.root == state.root, self.setPicker == nil else { return }
                            self.photoSetSession?.refreshPreparedDays()
                        }
                    }
                } catch DeviceFailure.unauthorized { throw DeviceFailure.unauthorized }
                catch is CancellationError { throw CancellationError() }
                catch { report.issues.append("套图将在下次索引同步时重试 · " + error.localizedDescription) }
            }
            DispatchQueue.main.async { [weak self, report] in
                guard let self, self.root == state.root else { return }
                self.resultSummary = report.summary(selection)
                if selection.gemma, self.sharedSync == nil, self.semanticQuery != nil, !self.searching,
                   report.received > 0 || self.resultCounts.localSearch || self.resultCounts.semanticIssue != nil {
                    self.rebuild(self.current?.id, at: self.index, preserveView: true)
                }
                if selection.gemma && (!report.exchanged.isEmpty || !report.unconfirmed.isEmpty) {
                    self.indexExchange = (state.root, report)
                }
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
