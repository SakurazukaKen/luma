import AppKit

extension Browser {
    private var syncingLibrary: Bool {
        #if LUMA2
        return sharedSync != nil && sharedSync !== resultSync
        #else
        return sharedSync != nil
        #endif
    }

    #if LUMA2
    var sidebarTaskButton: R {
        sidebar > 0 ? R(x: 10, y: bounds.height - 108, width: sidebar - 20, height: 34) : .zero
    }

    var taskCount: Int {
        let local = liveTasks().lazy.filter { $0.state == .active }.count
        let running = transfers.active != nil && !transfers.paused ? 1 : 0
        return local + running + (pathSession?.running == true && !holds.holds(.paths) ? 1 : 0) + (singlePhoto ? 0 : remoteBadge.running)
    }

    var taskIssue: Bool {
        (pathSession?.progress?.review ?? 0) > 0 || (!singlePhoto && remoteBadge.issues) || !combined.sharedConflicts.isEmpty ||
            (faceExchange?.root == root && faceExchange?.review.isEmpty == false) ||
            (indexExchange?.root == root && indexExchange?.report.unconfirmed.isEmpty == false) ||
            (transfers.active != nil && !transfers.groupErrors.isEmpty) || transfers.jobs.contains { job in
                job.id != transfers.active && job.ratingWithdrawn != true && !job.cleared &&
                    (!job.failures.isEmpty || transfers.retries[job.id, default: 0] >= 3 ||
                     (!job.finished && job.resumePending != true))
            }
    }

    func refreshTaskBadge() {
        guard !badgeLoading, !singlePhoto, workspace == nil else { return }
        badgeLoading = true
        let paired = ratingPeer
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var next = (running: 0, issues: false)
            if let device = try? paired(),
               let status = try? device.call("jobs.overview", ["badge": true]),
               status["state"] as? String == "ok", (try? paired()?.pairingID) == device.pairingID,
               let running = status["running"] as? Int, (0...1_000_000).contains(running),
               let failed = status["failed"] as? Int {
                next = (running, failed > 0)
            }
            let badge = next
            DispatchQueue.main.async {
                guard let self else { return }
                self.badgeLoading = false
                if self.remoteBadge != badge {
                    self.remoteBadge = badge
                    self.needsDisplay = true
                }
            }
        }
    }
    #else
    var taskCount: Int {
        var total = [scanning != nil, macLoading, searching, warming != nil, convertingPose,
                     clearingAnalysis, ratingExchange != nil, inspection != nil && inspection?.study == nil]
            .filter { $0 }.count
        #if LUMA2
        if resultSync != nil { total += 1 }
        #endif
        if syncingLibrary && sharedSync !== scanning { total += 1 }
        #if !LUMA_PREVIEW
        total += transfers.waiting.count + (copying == nil ? 0 : 1)
        #endif
        return total
    }

    #endif

    func drawTaskInspector() {
        #if LUMA2
        if dispatchSession != nil { return }
        #endif
        let area = inspectorBody.insetBy(dx: 16, dy: 12)
        var y = area.minY
        func row(_ height: CGFloat) -> R {
            defer { y += height }
            return R(x: area.minX, y: y, width: area.width, height: height)
        }
        func item(_ title: String, _ message: String = "", _ color: NSColor = ink) {
            y += 8
            label(title, row(24), 13, color, .medium)
            if !message.isEmpty { label(message, row(22), 12, sub) }
        }
        label(taskCount == 0 ? "暂无进行中的任务" : "正在处理  " + String(taskCount) + " 项",
              row(30), 15, ink, .semibold)
        y += 6
        box(row(1), line)
        #if LUMA2
        if !singlePhoto {
            y += 6
            button(row(32), "network", "NAS 分析 · 派单与进度") { [unowned self] in showNASDispatch() }
        }
        #endif
        if convertingPose {
            #if LUMA2
            item("正在打开照片白模", current?.main ?? "", accent)
            button(row(28), "stop.circle", "停止") { [unowned self] in cancelPhotoPose() }
            #else
            item("正在识别照片姿势", current?.main ?? "", accent)
            button(row(28), "stop.circle", "停止识别") { [unowned self] in cancelPhotoPose() }
            #endif
        }
        if scanning != nil || syncingLibrary || macLoading {
            item(syncingLibrary ? "同步共享图库" : "更新图库", job)
        }
        #if LUMA2
        if resultSync != nil {
            item("同步本机 AI 结果", resultProgress, accent)
            button(row(28), "stop.circle", "停止同步") { [unowned self] in resultSync?.stop() }
        }
        #endif
        if searching { item("正在筛选照片") }
        if warming != nil {
            item("预读照片", warmStatus)
            button(row(28), "stop.circle", "停止预读") { [unowned self] in cancelWarm() }
        }
        if clearingAnalysis { item("清理本机分析") }
        if ratingExchange != nil { item("同步评分与整理", sharedRatingMessage) }
        if inspection != nil && inspection?.study == nil { item("分析当前照片") }
        #if !LUMA_PREVIEW
        let m = transfers
        if m.active != nil || !m.details.isEmpty {
            item(m.paused ? "传输已暂停" : m.status, m.details, m.paused ? gold : ink)
            let track = row(4)
            box(track, line, 2)
            box(R(x: track.minX, y: track.minY, width: track.width * min(1, max(0, m.fraction)), height: 4), accent, 2)
            y += 8
            if m.active != nil {
                let controls = row(30)
                button(R(x: controls.minX, y: controls.minY, width: 90, height: 30),
                       m.paused ? "play" : "pause", m.paused ? "继续" : "暂停") { [unowned self] in
                    copying?.togglePause()
                    transfers.paused.toggle()
                }
                button(R(x: controls.minX + 96, y: controls.minY, width: 90, height: 30),
                       "stop.circle", "停止") { [unowned self] in copying?.stop() }
            }
        }
        if !m.waiting.isEmpty { item("等待传输  \(m.waiting.count) 项") }
        if m.active == nil, let job = m.jobs.first(where: { !$0.complete }) {
            item("待重试 · " + job.route.rawValue, job.summary, gold)
            if !m.busy { button(row(28), "arrow.clockwise", "重试此任务") { [unowned self] in retryTransfer(job) } }
        }
        button(row(30), "list.bullet", "传输记录与回收站") { [unowned self] in transfers.show() }
        #endif
        y += 12
        box(row(1), line)
        item("当前图库", status)
        label(searchSummary, row(24), 12, sub)
        if sharedCheckpoint != nil { item("共享评分", sharedRatingStatus) }
        button(row(32), "arrow.backward", "返回选片    Esc") { [unowned self] in toggleTasks() }
    }
}
