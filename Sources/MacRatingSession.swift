#if LUMA2
import AppKit

protocol MacRatingDevice: LibraryDevice {
    var pairingID: String { get }
}
extension MacDevice: MacRatingDevice {}

struct MacRatingGrant: Codable, Equatable {
    let source: String
    let pairing: String
    let mode: SharedRatingMode
}

extension Browser {
    private var ratingScope: String { hashName(db.url.path + "\0" + root) }

    var macRatingGrant: MacRatingGrant? {
        guard !singlePhoto, !root.isEmpty, let data = prefs.object(forKey: "macRatingGrant") as? Data,
              let saved = try? JSONDecoder().decode(MacRatingGrant.self, from: data),
              saved.source == ratingScope else { return nil }
        return saved
    }

    var macRatingMode: SharedRatingMode {
        if let state = sharedCheckpoint, state.root == root { return state.ratingMode ?? .manual }
        return macRatingGrant?.mode ?? .automatic
    }

    func configureMacRatings(_ mode: SharedRatingMode, pairing: String) {
        guard sharedCheckpoint == nil, !singlePhoto, !root.isEmpty, root == LibrarySettings().source else { return }
        let grant = MacRatingGrant(source: ratingScope, pairing: pairing, mode: mode)
        ratingWakeup?.cancel()
        ratingExchange?.stop()
        sharedRatingMessage = ""
        prefs.set(try? JSONEncoder().encode(grant), forKey: "macRatingGrant")
    }

    private var readyForRatings: Bool {
        !singlePhoto && !root.isEmpty && root == LibrarySettings().source && !macLoading && scanning == nil &&
        copying == nil && sharedSync == nil && resultSync == nil && !clearingAnalysis && !clearingPoseCache
    }

    func syncMacRatings(pairing: String, manual: Bool = false) {
        guard readyForRatings, !checkingProtection, ratingExchange == nil, macRatingMode != .off,
              manual || (sharedCheckpoint == nil && macRatingGrant?.pairing == pairing && macRatingMode == .automatic)
        else {
            if manual { toast("请稍候，在「同步本机评分」中重试") }
            return
        }
        let path = root, url = db.url, credential = ratingPeer, flag = StopFlag()
        let generation = macGeneration, cursor = sharedCheckpoint?.cursor
        let corrections = db.identities.corrections.events.count
        let service = sharedCheckpoint?.ratingService
        ratingWakeup?.cancel()
        ratingExchange = flag
        sharedRatingMessage = "正在核对 NAS 评分"
        DispatchQueue.global(qos: .utility).async { [self] in
            let result = Result { () throws -> MacRatingReport in
                guard let device = try credential(), device.pairingID == pairing else { throw DeviceFailure.credential }
                guard service == nil || service == device.serviceID else { throw DeviceFailure.identity }
                func validate() throws {
                    guard !flag.value, try credential()?.pairingID == pairing,
                          db.owner({ ratingExchange === flag && path == root && !singlePhoto &&
                              sharedCheckpoint?.cursor == cursor && macGeneration == generation &&
                              sharedSync == nil && resultSync == nil && copying == nil && !clearingAnalysis &&
                              db.identities.corrections.events.count == corrections &&
                              macRatingMode != .off && (manual || macRatingGrant?.mode == .automatic) })
                    else { throw CancellationError() }
                }
                try validate()
                // This side of the protection protocol never uploads recycle
                // records or acquires a library, worker or AI publishing grant.
                let library = try SharedLibrary(url, inventory: .results)
                if !db.owner({ ratingBackupChecked }) {
                    try library.prepare()
                    db.owner { ratingBackupChecked = true }
                }
                do {
                    let saved = try library.protection()
                    if let saved {
                        guard saved.service == device.serviceID, saved.root == path else { throw DeviceFailure.identity }
                    }
                    let page: ProtectionPage
                    if let saved, !saved.pending, saved.quarantineToken == nil, let current = saved.page,
                       try device.call("protection.check", current.stamp)["current"] as? Bool == true {
                        page = current
                    } else {
                        try validate()
                        _ = try library.reconcileProtection(device, root: path, flag: flag)
                        guard let policy = try library.protection(), !policy.pending, policy.root == path,
                              policy.service == device.serviceID, let current = policy.page else {
                            throw RatingExchangeInterrupted.protection
                        }
                        page = current
                    }
                    try validate()
                    return try exchangeStars(device, protection: page, flag: flag, validate: validate)
                } catch DeviceFailure.unauthorized {
                    try library.quarantine(root: path, device: device)
                    throw DeviceFailure.unauthorized
                }
            }
            DispatchQueue.main.async { [self] in
                guard ratingExchange === flag else { return }
                ratingExchange = nil
                guard root == path, !singlePhoto, !flag.value else { return }
                switch result {
                case .success(let report): sharedRatingMessage = report.summary
                case .failure(let error):
                    let reason = error is RatingExchangeInterrupted ? "NAS 保护记录已变化" : error.localizedDescription
                    sharedRatingMessage = macRatingMode == .automatic ? "待自动重试 · " + reason : "待重试 · " + reason
                }
                if manual { toast(sharedRatingMessage) }
            }
        }
    }

    static let nasRatingNotice = "NAS 会按 NAS 的 AI 排除规则和任务设置，自动为已评分照片提取白模、Gemma 特征和人脸候选。本机 AI 排除不会自动同步到 NAS。"

    func showMacRatingSync(pairIfNeeded: Bool = true) {
        guard !singlePhoto, !root.isEmpty else { return toast("请先用 ⌘O 选择与 NAS 对应的照片来源") }
        if let active = ratingExchange {
            if confirm("正在同步评分", "停止本次同步后，待提交评分仍保留在本机。", "停止本次同步") {
                active.stop()
                sharedRatingMessage = "已停止 · 待续传"
            }
            return
        }
        guard readyForRatings else { return toast("请等当前图库更新或传输结束") }
        let path = root, credential = sharedDevice
        DispatchQueue.global(qos: .utility).async {
            let connection = Result { try credential() }
            DispatchQueue.main.async { [self] in
                guard root == path, readyForRatings, ratingExchange == nil else { return }
                do {
                    guard let device = try connection.get() else {
                        guard pairIfNeeded else { return toast("请在设置的「设备 → 共享图库」中完成 Mac 配对") }
                        settings(tab: 4)
                        if root == path { showMacRatingSync(pairIfNeeded: false) }
                        return
                    }
                    chooseRatingSync(device)
                } catch { alert("无法读取 Mac 配对", error.localizedDescription) }
            }
        }
    }

    private func chooseRatingSync(_ device: MacDevice) {
        let path = root, state = sharedCheckpoint
        let panel = NSAlert()
        panel.messageText = "同步本机评分"
        let count = db.identities.corrections.previousCopies.stars.count
        let status = macRatingGrant == nil && state == nil ? "还未启用" : sharedRatingStatus
        panel.informativeText = """
            \(path)
            \(device.name) · \(device.host):\(device.port)    \(status)

            仅双向同步星级和清分。核对当前来源和已选 Mac 目录中的改分，按需读取改过分的照片。旧版回执有正星 \(count) 组，只补入 NAS 已核验且无评分记录的照片。不会发送原片、路径、收藏或标注。

            \(Self.nasRatingNotice)
            """
        let picker = NSPopUpButton()
        if state == nil {
            picker.addItems(withTitles: ["自动 · 打分后及每 30 秒", "手动 · 仅点同步时", "关闭 · 仅保留本机修改"])
            picker.selectItem(at: SharedRatingMode.allCases.firstIndex(of: macRatingMode) ?? 0)
            picker.sizeToFit()
            panel.accessoryView = picker
        } else {
            panel.informativeText += "\n\n已有共享图库，自动模式由「共享评分与整理」管理。"
        }
        if state != nil && macRatingMode == .off {
            panel.addButton(withTitle: "共享评分设置…")
            panel.addButton(withTitle: "取消")
            if panel.runModal() == .alertFirstButtonReturn { showSharedRatingSync() }
            return
        }
        panel.addButton(withTitle: "同步评分")
        if state == nil { panel.addButton(withTitle: "仅保存模式") }
        panel.addButton(withTitle: "取消")
        let action = panel.runModal()
        guard action == .alertFirstButtonReturn || (state == nil && action == .alertSecondButtonReturn),
              root == path, readyForRatings, sharedCheckpoint?.cursor == state?.cursor else { return }
        if state == nil {
            let mode = SharedRatingMode.allCases[picker.indexOfSelectedItem]
            configureMacRatings(mode, pairing: device.pairingID)
            if action == .alertSecondButtonReturn || mode == .off { return toast("评分同步 · " + mode.title) }
        }
        syncMacRatings(pairing: device.pairingID, manual: true)
    }
}
#endif
