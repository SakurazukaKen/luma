import SwiftUI

final class Manager: ObservableObject {
    unowned let browser: Browser
    var window: NSWindow?
    @Published var status = "就绪"
    @Published var details = ""
    @Published var fraction = 0.0
    @Published var active: UUID?
    @Published var paused = false
    @Published var waiting = [TransferJob]()
    @Published var jobs = [TransferJob]()
    @Published var trash = [BinEntry]()
    @Published var selected: UUID?
    @Published var busy = false
    @Published var archiving = false
    @Published var archiveWaiting = false
    @Published var archiveIssues = [String]()
    var retries = [UUID: Int]()
    private var recovery: DispatchWorkItem?
    var volumes = TransferVolumes()

    #if LUMA2
    @Published var pendingCleanup = [PendingCleanup]()
    @Published var binCatalogStatus = ""
    @Published var binChecking = false
    var binRequest: UUID?
    var archiveSlot: ArchiveReservation?
    var activePhoto = ""
    var verifiedPhotos = [String: String]()
    var groupErrors = [String: ImportConflict]()
    let rated = RatedDownloads()
    var clock: () -> Date = Date.init
    var earlyFrames = Set<String>()
    var uploadWakeup: DispatchWorkItem?
    var ratingDeadlines = [UUID: Date]()
    var uploadHeads = [String: (versions: Set<UUID>, ready: Date)]()

    func resumeAfterScan() {
        recovery?.cancel()
        let retry = DispatchWorkItem { [weak self] in self?.browser.resumeTransfers() }
        recovery = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1), execute: retry)
    }
    #endif
    var current: TransferJob? { jobs.first { $0.id == selected } }
    var hasQueue: Bool {
        #if LUMA2
        return active != nil || archiving || !waiting.isEmpty
        #else
        return false
        #endif
    }
    init(_ browser: Browser) { self.browser = browser }
    func label(_ job: TransferJob) -> String {
        if job.id == active { return paused ? "已暂停" : "执行中" }
        if waiting.contains(where: { $0.id == job.id }) { return "等待中" }
        if job.cleared { return "已清卡" }
        if let count = job.reviewFiles?.count, count > 0 { return "伴随文件待核对 · \(count)" }
        if job.ratingWithdrawn == true { return "已取消评分同步" }
        return job.complete ? "已校验" : "待重试"
    }
    func show() {
        #if LUMA2
        if !(browser.workspace?.tool is TaskWorkspace) { browser.toggleTasks() }
        (browser.workspace?.tool as? TaskWorkspace)?.showTransfers(history: true)
        #else
        if window == nil {
            let w = NSWindow(contentRect: R(x: 0, y: 0, width: 720, height: 530),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "传输管理器与回收站"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: ManagerView(model: self))
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        #endif
    }
    func refresh(recycled: RecycledCopies? = nil) {
        jobs = TransferJob.history()
        trash = recycled?.records.filter { $0.purgedAt == nil } ?? BinEntry.history()
        #if LUMA2
        pendingCleanup = (try? PendingCleanup.remaining(in: trash)) ?? []
        #endif
        if selected == nil { selected = jobs.first?.id }
        browser.refreshBackupStates()
    }
}

#if LUMA2
enum TransferTab: String, CaseIterable {
    case queues = "队列"
    case history = "任务与历史"
    case review = "待处理照片"
    case bin = "回收站"
}
#endif

struct ManagerView: View {
    @ObservedObject var model: Manager
    #if LUMA2
    let queues: AnyView
    @Binding var selectedTab: TransferTab
    #endif
    #if LUMA_TESTING
    @State var batch = 32
    @State var speed = 0
    #else
    @AppStorage("batchGB", store: prefs) var batch = 32
    #if LUMA2
    @AppStorage(NASPacing.key, store: prefs) var speed = 0
    #endif
    #endif
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("文件传输").font(.title2.bold())
                Spacer()
                #if LUMA2
                Picker("SMB", selection: $speed) {
                    ForEach(NASPacing.limits, id: \.self) { value in
                        Text(value == 0 ? "自动" : "\(value) MB/s")
                    }
                }.frame(width: 150)
                .help("自动时全速传输。打开人脸分组和肖像时临时让出带宽。")
                #endif
                Picker("每批", selection: $batch) {
                    ForEach([8,16,32,64,128], id: \.self) { Text("\($0) GB") }
                }.frame(width: 125)
                Button("导入存储卡…") { model.browser.findCards(manual: true) }
                Button("同步到 NAS…") { model.browser.openBackup() }
                #if LUMA2
                if !model.browser.checkedPhotos.isEmpty {
                    Button("回收所选…") { model.browser.archiveChecked() }
                        .disabled(model.archiving || model.active != nil)
                }
                #endif
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Text(model.paused ? "已暂停" : model.status).bold().lineLimit(2)
                        Spacer()
                        #if LUMA2
                        if model.busy && model.status == "清理回收站" {
                            Button("完成当前组后停止") { model.browser.copying?.stop() }
                        }
                        Button("回收站 (\(model.trash.count))") { selectedTab = .bin }
                        #endif
                        if !model.archiveIssues.isEmpty {
                            Button("查看跳过明细") {
                                model.browser.confirm("跳过 \(model.archiveIssues.count) 组", model.archiveIssues.joined(separator: "\n"), nil)
                            }
                        }
                        if model.active != nil || model.archiving {
                            Button(model.paused ? "继续" : "暂停") {
                                model.browser.copying?.togglePause()
                                model.paused.toggle()
                            }
                            Button("停止") { model.browser.copying?.stop() }
                        }
                    }
                    ProgressView(value: model.fraction)
                    Text(model.details).font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(3)
                    #if LUMA2
                    if let slot = model.archiveSlot, slot.parked, model.active != nil {
                        HStack {
                            Text("回收本机副本 · " + slot.detail).font(.callout)
                            Spacer()
                            Button("停止回收") { slot.flag.stop() }
                        }
                    }
                    #endif
                    if !model.waiting.isEmpty {
                        Text("等待执行 \(model.waiting.count) 个任务 · \(model.waiting.reduce(0) { $0 + ($1.requestedGroups?.count ?? $1.items.count) }) 组")
                    }
                }.padding(8)
            }
            #if LUMA2
            HStack(spacing: 5) {
                ForEach(TransferTab.allCases.filter { $0 != .bin }, id: \.self) { tab in
                    let selected = selectedTab == tab
                    Button { selectedTab = tab } label: {
                        Text(tab.rawValue).font(.headline).padding(.horizontal, 16).padding(.vertical, 7)
                            .foregroundStyle(selected ? Color(nsColor: accent) : Color.primary)
                            .background(selected ? Color(nsColor: active) : .clear, in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Group {
                switch selectedTab {
                case .queues: queues
                case .history: history
                case .review: TransferReviewView(model: model)
                case .bin: EmptyView() // The bin has its own full-height workspace.
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            #else
            TabView {
                history.padding(10).tabItem { Text("任务与历史") }
                TransferReviewView(model: model).tabItem { Text("待处理照片") }
                VStack(alignment: .leading) {
                    List(model.trash, id: \.id) { entry in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(entry.title).lineLimit(1)
                                Text(entry.date.formatted() + "  ·  " + (entry.expired ? "可清理" :
                                    entry.canReviewEarly(nasRoot: model.browser.root) ? "可核验 NAS 后清理" : "保留中")).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("位置") {
                                model.browser.alert(entry.title, entry.members.map { $0.original.path }.joined(separator: "\n"))
                            }
                            Button("恢复") { model.browser.restore(entry) }
                        }
                    }
                    HStack {
                        Button("删除当前照片…") { model.browser.deleteCurrent() }
                        Text("只清理软删除超过一个月的文件").foregroundStyle(.secondary)
                        Spacer()
                        Button("手动清理…") { model.browser.purge() }
                    }
                }.padding(10).disabled(model.busy || model.active != nil).tabItem { Text("回收站 (\(model.trash.count))") }
            }
            #endif
        }.padding(18).frame(minWidth: 700, minHeight: 500)
    }

    private var history: some View {
        VStack(alignment: .leading) {
            List(model.jobs, id: \.id, selection: $model.selected) { job in
                HStack {
                    if job.id == model.active { Text(job.route.rawValue + "   ·   " + job.date.formatted()) }
                    else { Text(job.summary) }
                    Spacer()
                    Text(model.label(job)).foregroundStyle(.secondary)
                }
            }
            if let job = model.current {
                Text(job.destination).lineLimit(1).truncationMode(.middle)
                HStack {
                    Button("查看明细") {
                        do { NSWorkspace.shared.open(try job.log()) }
                        catch { model.browser.alert("无法打开记录", error.localizedDescription) }
                    }
                    if !job.complete && job.ratingWithdrawn != true {
                        Button("重试 / 恢复") {
                            #if LUMA2
                            if (job.retryCount ?? 0) >= 3 {
                                do {
                                    try model.browser.retryFailed(model.browser.localTasks().filter { $0.transferID == job.id })
                                } catch { model.browser.alert("重试失败", error.localizedDescription) }
                                return
                            }
                            #endif
                            model.retries[job.id] = nil
                            if job.automatic == true && (job.route == .download || job.resumePending == true) {
                                #if LUMA2
                                if job.route == .download, let id = job.items.first?.photo.evidence?.digest,
                                   model.rated.requests[id]?.versions == job.ratingVersions {
                                    model.rated.requests[id]?.ready = model.clock()
                                }
                                #endif
                                model.browser.pollProtection()
                            } else { model.browser.retryTransfer(job) }
                        }
                    }
                    #if LUMA2
                    if job.route == .card && !job.cleared && job.photoGroupCount > 0 {
                        Button("查看可清理照片…") { model.browser.cardPanel.open(cleaning: job) }
                    }
                    #else
                    if job.route == .card && job.complete && !job.cleared && job.photoGroupCount > 0 {
                        Button("手动清卡…") { model.browser.clearCard(job) }
                    }
                    #endif
                    if job.route == .backup && !job.proofs.isEmpty && job.photoGroupCount > 0 {
                        Button("回收未评分的 Mac 副本…") {
                            model.browser.archive(model.browser.transferReview().releases.filter { $0.job == job.id })
                        }
                        Button("已评分照片交给 LrC…") { model.browser.handoff(job) }
                    }
                }.disabled(model.busy || model.active != nil)
            }
        }
    }
}

#if LUMA2
extension TransferJob {
    // Only filter new selections. Never rewrite a journal or a scoped retry.
    mutating func excludeQueued(_ queued: [TransferJob]) -> Int {
        guard route != .card, automatic != true, requestedGroups == nil else { return 0 }
        var occupied = Set<String>()
        for job in queued where job.route == route && job.source == source && job.destination == destination {
            for item in job.items where job.requestedGroups?.contains(item.photo.id) != false {
                occupied.insert(item.photo.id)
            }
        }
        let before = items.count
        items.removeAll { occupied.contains($0.photo.id) }
        return before - items.count
    }
}
#endif

extension Browser {
    func openBackup() {
        #if LUMA2
        if backingUpSelection { backupDialog(); return }
        #endif
        if !onMac {
            switchLibrary(true)
            func ready() {
                if macLoading { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { ready() } }
                else { backupDialog() }
            }
            ready()
        } else { backupDialog() }
    }

    #if LUMA2
    // A journal from a different source or destination cannot grant access.
    // Keep paused, manually stopped and review-only jobs out of this queue.
    func resumeTransfers() {
        let manager = transfers
        guard !singlePhoto, !manager.busy else { return }
        // The opening scan supplies both the selected local copies and the
        // paired library checkpoint. Never race it on relaunch.
        if scanning != nil || macLoading {
            if manager.jobs.contains(where: { $0.resumePending == true }) { manager.resumeAfterScan() }
            return
        }
        for var job in manager.jobs.reversed() where job.resumePending == true && job.automatic != true && !job.finished && !job.cleared {
            guard manager.active != job.id, (job.retryCount ?? 0) < 3, !manager.waiting.contains(where: { $0.id == job.id }),
                  !job.items.contains(where: { mac.previousOnly.contains($0.photo.id) }) else { continue }
            switch job.route {
            case .backup: guard !root.isEmpty, job.destination == root, job.source == target.path else { continue }
            case .download: guard !root.isEmpty, job.source == root, job.destination == target.path else { continue }
            case .card: guard job.destination == target.path else { continue }
            }
            job.resumeUnverified()
            manager.waiting.append(job)
        }
        nextTask()
    }
    #endif

    func enqueue(_ request: TransferJob, present: Bool = true) {
        var task = request
        task.resumePending = true
        guard !task.items.contains(where: { mac.previousOnly.contains($0.photo.id) }) else {
            toast(LocalIndex.readOnlyNotice); return
        }
        let m = transfers
        if m.busy && !m.archiving { toast("请等待清理或恢复完成"); return }
        guard m.active != task.id && !m.waiting.contains(where: { $0.id == task.id }) else { return }
        #if LUMA2
        if !task.complete { task.resumeUnverified() }
        var skipped = 0
        if m.hasQueue, task.automatic != true, task.route != .card, !m.jobs.contains(where: { $0.id == task.id }) {
            let running = m.jobs.filter { $0.id == m.active }
            skipped = task.excludeQueued(running + m.waiting)
            if task.items.isEmpty { toast("所选照片已在传输或排队中"); return }
        }
        #endif
        do { try task.save() } catch {
            if task.automatic == true { m.status = "无法保存任务 · " + error.localizedDescription }
            else { alert("无法保存任务", error.localizedDescription) }
            return
        }
        if task.automatic != true {
            m.retries[task.id] = nil
            #if LUMA2
            if m.hasQueue && present {
                toast("已加入队列 \(task.items.count) 组" + (skipped > 0 ? " · 已跳过重复的 \(skipped) 组" : ""))
            } else if present { m.show() }
            #else
            if present { m.show() }
            #endif
        }
        m.waiting.append(task)
        m.jobs.removeAll { $0.id == task.id }
        m.jobs.insert(task, at: 0)
        nextTask()
    }

    func nextTask() {
        let m = transfers
        #if LUMA2
        guard let index = nextRunnableTransfer() else { return }
        let task = m.waiting.remove(at: index)
        #else
        guard copying == nil, !m.busy, !m.waiting.isEmpty else { return }
        let task = m.waiting.removeFirst()
        #endif
        let flag = StopFlag()
        copying = flag
        if task.automatic != true { cancelWarm() }
        m.active = task.id
        m.selected = task.id
        m.status = task.route.rawValue
        needsDisplay = true
        m.paused = false
        m.fraction = 0
        m.details = "准备传输…"
        let local = task.route == .download ? mac.managedPhotos : []
        let gb = prefs.integer(forKey: "batchGB")
        let limit = Int64([8,16,32,64,128].contains(gb) ? gb : 32) * 1_000_000_000
        let meter = TransferMeter(flag) { title, detail, value in
            DispatchQueue.main.async {
                guard m.active == task.id else { return }
                m.status = task.route.rawValue + "   " + title
                m.details = detail
                m.fraction = value
                self.batchStatus = title
                self.needsDisplay = true
            }
        }
        #if LUMA2
        let scope = task.taskQueue
        let holds = self.holds
        meter.deferred = Set(task.items.compactMap { item in
            let id = item.photo.id
            return task.requestedGroups?.contains(id) != false && holds.holds(scope, id: task.groupKey(id)) ? id : nil
        })
        meter.parked = { holds.holds(scope, id: task.groupKey($0)) }
        m.activePhoto = ""
        m.verifiedPhotos.removeAll()
        for item in task.items where task.requestedGroups?.contains(item.photo.id) == false {
            m.verifiedPhotos[item.photo.id] = task.transferProof(for: item.photo)?.digest.base64EncodedString()
        }
        m.groupErrors.removeAll()
        meter.progress = { id, proof, error in
            DispatchQueue.main.async {
                guard m.active == task.id else { return }
                if let proof { m.verifiedPhotos[id] = proof }
                else if let error { m.groupErrors[id] = error }
                else { m.activePhoto = id }
            }
        }
        #endif
        var volumes = m.volumes
        #if LUMA2
        if task.route == .backup, task.destination == root, let state = sharedCheckpoint,
           state.root == root, state.revoked != true, let device = try? ratingPeer(),
           state.ratingService == device.serviceID {
            volumes.readback = BackupReadback(root: root, device: device)
        }
        if task.automatic == true {
            volumes.checkAutomaticFolder = { [self] folder in
                guard db.owner({ !effectiveExclusions.excludesAutomatic(task) && !effectiveExclusions.excludesAutomaticFolder(folder.path) }) else {
                    throw ImportConflict(message: "已排除自动传输", kind: .review)
                }
            }
            if task.route == .download {
                let available = volumes.available
                volumes.reserveDownload = { try RatedDownloads.reserve($1, on: $0, available: available) }
            }
            let service = sharedCheckpoint?.ratingService, path = root, read = volumes.mount
            volumes.checkMount = {
                guard OriginalMount.matches(read(path), service: service, path: path) else {
                    throw fault("原片挂载已改变，请重新核对配对 NAS")
                }
            }
        }
        #endif
        let verifiedVolumes = volumes
        // Leave user-initiated QoS for preview and search. New ratings
        // share the manual transfer class, ahead of historical copies.
        #if LUMA2
        let qos: DispatchQoS.QoSClass = task.historical == true ? .background : .utility
        #else
        let qos: DispatchQoS.QoSClass = .userInitiated
        #endif
        DispatchQueue.global(qos: qos).async { [self] in
            var run = task
            var problem = ""
            var spaceLimit: Int?
            var ratings = [String: CatalogGroup]()
            var checked = Date.distantPast
            do {
                let access = try DispatchQueue.main.sync { try self.currentAnalysisAccess() }
                try run.execute(meter, limit: limit, volumes: verifiedVolumes, localPhotos: local, access: access, confirmAI: { source, destination in
                    DispatchQueue.main.sync {
                        let panel = NSAlert()
                        panel.messageText = "目标副本可能进入 AI 分析范围"
                        panel.informativeText = "来源已排除 AI：\n\(source)\n\n目标允许分析：\n\(destination)\n\n请核对目录。本次选择适用于这两个目录间的所有照片组。"
                        panel.addButton(withTitle: "跳过这些照片")
                        panel.addButton(withTitle: "继续传输")
                        return panel.runModal() == .alertSecondButtonReturn
                    }
                }, beforePublish: { item, folder in
                    #if LUMA2
                    try verifiedVolumes.checkAutomaticFolder?(folder)
                    if task.route == .download && task.automatic == true { try confirmRatedDownload(task, item: item, folder: folder, available: verifiedVolumes.available) }
                    #endif
                }, validate: { item in
                    #if LUMA2
                    if task.route == .backup && task.automatic == true {
                        guard DispatchQueue.main.sync(execute: { self.canUpload(item, destination: task.destination) }) else {
                            throw ImportConflict(message: "评分已撤销或待核对", kind: .review)
                        }
                    }
                    #endif
                    if task.requireZero {
                        if Date().timeIntervalSince(checked) > 20 {
                            guard let url = task.catalog, Lightroom.selectedCatalog() == url else { throw fault("请检查 LrC 目录") }
                            ratings = try LocalIndex.catalogInfo(url)
                            checked = Date()
                        }
                        guard ratings[item.photo.id]?.hasStars != true,
                            task.requireCatalogued.map({ $0 == (ratings[item.photo.id]?.main(item.photo) != nil) }) ?? true,
                            DispatchQueue.main.sync(execute: { self.db.unrated(item.photo) })
                        else { throw ImportConflict(message: "星级已变化") }
                    }
                }, accepted: { item, folder in
                    if task.route == .card { return }
                    let s = item.photo
                    let dst = folder.path + "/" + item.destinationStem.lowercased()
                    try DispatchQueue.main.sync {
                        switch task.route {
                        case .backup:
                            try self.db.link(dst, s.id)
                        case .download:
                            try self.db.link(s.id, dst)
                            if task.automatic != true { try self.db.set(s.id, item.rating, export: true) }
                        case .card: break
                        }
                    }
                })
            } catch {
                problem = error.localizedDescription
                #if LUMA2
                if task.automatic == true, task.route == .download, RatedDownloads.InsufficientSpace.matches(error) {
                    spaceLimit = LibrarySettings().minimumFreeGB
                }
                #endif
            }
            #if LUMA2
            if spaceLimit != nil {
                run.resumePending = true
                run.lastProblem = nil
            } else if meter.suspended {
                run.resumePending = true
                run.requestedGroups = Set(task.items.map { $0.photo.id }.filter {
                    task.requestedGroups?.contains($0) != false && run.proofs[$0] == nil && run.failures[$0] == nil
                })
                if run.requestedGroups?.isEmpty == true {
                    run.finished = true
                    run.resumePending = false
                    run.requestedGroups = nil
                }
            } else if !flag.value && run.resumePending == true && !problem.isEmpty {
                run.retryCount = (task.retryCount ?? 0) + 1
                run.lastProblem = problem
            } else if run.finished { run.retryCount = nil }
            if task.automatic == true, let item = task.items.first, DispatchQueue.main.sync(execute: {
                self.effectiveExclusions.excludesAutomatic(task) ||
                    (flag.value && self.db.knownStars(item.photo) == 0 && !self.isEarlyUpload(item.photo))
            }), !run.complete {
                run.ratingWithdrawn = true
                run.resumePending = false
            }
            #endif
            do {
                try run.save()
                _ = try run.log()
                if task.route == .backup {
                    let receipts = run.items.compactMap { item -> BackupReceipt? in
                        guard !item.photo.isVideo, let group = try? run.verifiedMembers(item.photo), let folder = group.first?.destination.deletingLastPathComponent() else { return nil }
                        return BackupReceipt(item: BackupItem(photo: item.photo, value: item.rating, catalogDate: item.catalogDate,
                            bytes: item.bytes), folder: folder, existing: run.reused.contains(item.photo.id),
                            names: group.map { $0.destination.lastPathComponent })
                    }
                    try extendIndex(task.destination, receipts: receipts)
                }
            } catch { problem += " " + error.localizedDescription }
            do {
                if let catalog = run.catalog, let (job, count) = try run.queueDownloads() {
                    problem += Lightroom.awaitReport(job, expected: count, catalog: catalog)
                }
            } catch { problem += " 未提交到 LrC · " + error.localizedDescription }
            let result = run, message = problem, waitingForSpace = spaceLimit
            DispatchQueue.main.async { [self] in
                copying = nil
                batchStatus = ""
                m.active = nil
                m.paused = false
                m.fraction = Double(result.proofs.count) / Double(max(1, result.items.count))
                m.status = (result.complete ? "完成   " : "未全部完成   ") + result.summary
                m.details = "复用 \(result.reused.count) 组，冲突或跳过 \(result.failures.count) 组。"
                    + (result.failures.values.first ?? "") + message
                m.refresh()
                #if LUMA2
                m.archiveSlot?.returnSlot(self)
                m.retries[result.id] = result.retryCount
                if let limit = waitingForSpace, let photo = result.items.first?.photo.evidence?.digest {
                    m.rated.spaceRequired = limit
                    m.rated.requests[photo]?.ready = m.clock()
                    m.status = "自动接收已暂停 · 写入后需保留 " + String(limit) + " GB"
                    m.details = "空间恢复后重新核验"
                    needsDisplay = true
                    nextTask()
                    return
                }
                if result.resumePending == true, (result.retryCount ?? 0) < 3 {
                    let delay = result.lastProblem == nil ? 0 : 1 << (result.retryCount ?? 0)
                    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in
                        if result.automatic == true { self?.pollPairedLibrary() }
                        else { self?.resumeTransfers() }
                    }
                }
                if result.route != .backup, !result.proofs.isEmpty, result.destination == target.path {
                    prefs.set(result.destination, forKey: "target")
                }
                #endif
                if result.route == .backup {
                    if result.automatic == true {
                        if result.resumePending != true {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.pollProtection() }
                        }
                    } else {
                        if root == result.destination { load() }
                        loadMac()
                    }
                } else if result.route == .card && !onMac { switchLibrary(true) }
                else { loadMac() }
                needsDisplay = true
                nextTask()
            }
        }
    }
}

private struct TransferReviewView: View {
    @ObservedObject var model: Manager
    @State private var review = TransferReview()
    @State private var tab = 0
    @State private var selected = Set<String>()
    @State private var message = "请刷新候选"

    private func refresh() {
        let browser = model.browser
        selected.removeAll()
        guard !browser.macLoading, browser.scanning == nil else {
            review = TransferReview()
            message = "图库正在更新，请稍后刷新"
            return
        }
        review = browser.transferReview()
        message = browser.mac.catalog == nil ? "未读取 LrC 目录，待导入项需核对" : "回收和导入 LrC 须手动确认"
    }

    private func row(_ shot: Shot) -> some View {
        Text(shot.path(shot.main)).lineLimit(1).truncationMode(.middle).help(shot.path(shot.main))
    }

    var body: some View {
        VStack(alignment: .leading) {
            Picker("候选", selection: $tab) {
                Text("待下载 \(review.downloads.count)").tag(0)
                Text("待导入 LrC \(review.imports.count)").tag(1)
                Text("评分变化 \(review.changes.count)").tag(2)
                Text("释放空间 \(review.releases.count)").tag(3)
                #if LUMA2
                Text("主动归档 \(review.ratedReleases.count)").tag(4)
                #endif
            }.pickerStyle(.segmented)
            switch tab {
            case 0:
                Text("NAS 已评分，本机未找到相同照片。请在来源图库使用「拷到 Mac」。")
                List(review.downloads, id: \.id) { row($0) }
            case 1:
                Text("本机已评分，未匹配 LrC 主照片。可从备份任务交给 LrC。")
                List(review.imports, id: \.id) { row($0) }
            case 2:
                Text("上次核验传输时的星级 → 当前 Luma 评分")
                List(review.changes, id: \.shot.id) { change in
                    HStack {
                        row(change.shot)
                        Spacer()
                        Text("\(change.previous) 星 → " + (change.stars.map { "\($0) 星" } ?? "冲突"))
                    }
                }
            case 4:
                Text("只回收已核验的 Mac 副本。保留 NAS 原片及评分，改星后可再次自动接收。")
                List(review.ratedReleases, id: \.shot.id, selection: $selected) { choice in
                    row(choice.shot).tag(choice.shot.id)
                }
            default:
                Text("未评分且有备份记录。共享图库须在线对账，确认后复核 NAS，回收仅涉及 Mac。")
                List(review.releases, id: \.shot.id, selection: $selected) { choice in
                    row(choice.shot).tag(choice.shot.id)
                }
            }
            HStack {
                Button("刷新候选") { refresh() }
                Text(message).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if tab == 3 || tab == 4 {
                    Button("回收所选 \(selected.count) 组…") {
                        let choices = tab == 4 ? review.ratedReleases : review.releases
                        model.browser.archive(choices.filter { selected.contains($0.shot.id) })
                    }.disabled(selected.isEmpty)
                }
            }
        }.padding(10).disabled(model.busy || model.active != nil)
            .onAppear { refresh() }
            .onChange(of: tab) { _, _ in selected.removeAll() }
            .onChange(of: model.busy) { _, busy in
                if busy { selected.removeAll(); review = TransferReview(); message = "任务结束后请刷新候选" }
            }
    }
}
