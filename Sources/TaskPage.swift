#if LUMA2
import SwiftUI

final class TaskWorkspace: ObservableObject, WorkspaceTool {
    weak var browser: Browser?
    @Published var dispatch: NASDispatchSession?

    @Published private(set) var overview = TaskOverview([])
    @Published private(set) var connection = ""
    @Published private(set) var matrix: TaskMatrix?
    @Published var previewPhoto: String?
    @Published private(set) var showingNodes = false
    let bin = BinSelection()
    var showingBin: Bool {
        category == .files && transferTab == .bin && matrix == nil && !showingNodes && dispatch == nil && !showPaths
    }
    @Published var transferTab: TransferTab = .queues
    @Published var category: TaskCategory?
    @Published var issues = false
    @Published var showPaths = false

    func showTransfers(history: Bool = false) {
        showOverview()
        showPaths = false
        if dispatch != nil { browser?.closeNASDispatch() }
        issues = false
        category = .files
        transferTab = history ? .history : .queues
        update(force: true)
    }

    func showNodes() {
        showOverview()
        showingNodes = true
        refresh()
    }

    func current(on node: ComputeRouting.Node) -> [GalleryTask] {
        remote.filter { $0.state == .active && $0.device == node.id }
    }

    @Published private var expanded: String?
    var inspected: GalleryTask? {
        guard let expanded else { return nil }
        return overview.tasks.first { $0.id == expanded }
    }

    func showPhotos(_ queue: TaskQueue? = nil) {
        previewPhoto = nil
        expanded = nil
        matrix = TaskMatrix(overview, focus: queue)
    }

    func inspect(_ item: GalleryTask) { expanded = expanded == item.id ? nil : item.id }

    func showOverview() {
        previewPhoto = nil
        showingNodes = false
        expanded = nil
        matrix = nil
    }

    func handle(_ event: NSEvent) -> Bool {
        if showingBin, let browser { return bin.handle(event, in: browser.transfers.trash) }
        if previewPhoto != nil {
            switch event.keyCode {
            case 53: previewPhoto = nil
            case 123: stepPhoto(-1)
            case 124: stepPhoto(1)
            default: return false
            }
            return true
        }
        guard event.keyCode == 53, matrix != nil || showingNodes else { return false }
        if expanded != nil { expanded = nil }
        else { showOverview() }
        return true
    }

    @Published var feedback = ""
    @Published var sending = false
    var shared: NASOverview.Snapshot?
    private var lastRemote = [GalleryTask]()
    private var remote: [GalleryTask] { shared?.tasks ?? lastRemote }
    private var local = [GalleryTask]()
    private var flag: StopFlag?
    private var timer: Timer?
    private var localTimer: Timer?

    let paths: PathPreview

    init(_ browser: Browser) {
        self.browser = browser
        paths = browser.pathSession ?? PathPreview(browser)
        browser.pathSession = paths
    }

    func update(force: Bool = false) {
        guard let browser else { return }
        var next = browser.localTasks()
        if paths.running || paths.progress != nil {
            let state: GalleryTask.State
            if paths.running { state = browser.holds.holds(.paths) ? .held : .active }
            else if let progress = paths.progress, progress.review > 0 { state = .review }
            else if let progress = paths.progress, progress.processed < progress.total { state = .held }
            else { state = .completed }
            next.append(GalleryTask(id: "local:paths", queue: .paths, state: state,
                                    node: "Mac", detail: paths.progress?.summary ?? "扫描预览"))
        }
        guard force || next != local else {
            if browser.transfers.active != nil && matrix == nil { objectWillChange.send() }
            return
        }
        local = next
        // Another Mac may own the only original. Mirror the NAS dependency
        // once until a matching local transfer can supply its progress.
        var tasks = remote + local
        var uploads = Set(local.filter { $0.queue == .upload && $0.destination == browser.root }.compactMap(\.photo))
        for item in remote where item.state == .original {
            guard let photo = item.photo, uploads.insert(photo).inserted else { continue }
            tasks.append(GalleryTask(id: "upload:" + photo, queue: .upload, state: .waiting, photo: photo,
                                     detail: "等待持有原片的 Mac 上传并整组核验", destination: browser.root))
        }
        guard overview.tasks != tasks else {
            if force { objectWillChange.send() }
            return
        }
        overview = TaskOverview(tasks)
        if let matrix { self.matrix = TaskMatrix(overview, focus: matrix.focus) }
    }

    func start() {
        update()
        refresh()
        localTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.update() }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            // The transfer panel has its own live progress. Don't pull the
            // full remote AI queue on every tick while looking at files.
            if category == .files && matrix == nil && !showingNodes && dispatch == nil &&
                browser?.transfers.active != nil && Date().timeIntervalSince(lastRefresh) < 30 { return }
            refresh()
        }
    }

    private var lastRefresh = Date.distantPast

    func refresh() {
        guard let browser, !browser.singlePhoto, flag == nil, !sending else { return }
        lastRefresh = Date()
        let paired = browser.ratingPeer, request = StopFlag()
        flag = request
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { () throws -> NASOverview.Snapshot? in
                guard let device = try paired() else { return nil }
                let tasks = try NASOverview.read(device, flag: request)
                guard try paired()?.pairingID == device.pairingID else { throw DeviceFailure.identity }
                return tasks
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.flag === request else { return }
                self.flag = nil
                switch result {
                case .success(let tasks):
                    self.lastRemote = []
                    self.shared = tasks
                    let status = TaskOverview(self.remote)
                    self.browser?.remoteBadge = (status.running, status.issues > 0)
                    self.connection = tasks == nil ? "未配对" : "NAS 已连接"
                case .failure(DeviceFailure.connection) where !self.remote.isEmpty && self.browser?.sharedCheckpoint?.revoked != true:
                    self.lastRemote = self.remote
                    self.shared = nil
                    self.connection = "NAS 暂时离线 · 显示上次结果"
                case .failure(let error):
                    self.lastRemote = []
                    self.connection = error.localizedDescription
                    self.shared = nil
                }
                self.update(force: true)
            }
        }
    }

    func invalidateRead() {
        flag?.stop()
        flag = nil
    }

    func stop() {
        // Closing the page detaches observers only. The library owns pathSession.
        timer?.invalidate()
        localTimer?.invalidate()
        flag?.stop()
        flag = nil
        browser?.closeNASDispatch()
    }
}

struct TaskPage: View {
    @ObservedObject var page: TaskWorkspace
    private var category: TaskCategory? { page.category }
    private var issues: Bool { page.issues }
    private var overview: TaskOverview { page.overview }

    private func destination(_ text: String, _ icon: String, count: Int? = nil, selected: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Image(systemName: icon).frame(width: 20)
                Text(text)
                Spacer()
                if let count { Text("\(count)").font(.callout.monospacedDigit()) }
            }
            .padding(10)
            .foregroundStyle(selected ? Color(nsColor: accent) : Color.primary)
            .background(selected ? Color(nsColor: active) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            destination("队列总览", "square.grid.2x2", count: overview.tasks.count - overview.completed,
                        selected: category == nil && !issues) { page.category = nil; page.issues = false }
            destination("待处理", "exclamationmark.circle", count: overview.issues,
                        selected: issues) { page.category = nil; page.issues = true }
            destination("文件传输", "arrow.left.arrow.right", selected: category == .files && page.transferTab != .bin) {
                page.showTransfers()
            }
            destination("回收站", "trash", selected: page.showingBin) {
                page.showTransfers()
                page.transferTab = .bin
            }
            if page.browser?.singlePhoto == false {
                destination("提前执行分析…", "forward.fill") { page.browser?.showEarlyAnalysis() }
                destination("计算节点", "cpu") { page.showNodes() }
                destination("NAS 分析与派单", "network") { page.browser?.showNASDispatch() }
            }
            Divider().padding(.vertical, 8)
            Text("队列分类").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12)
            ForEach(TaskCategory.allCases.filter { $0 != .files }, id: \.self) { group in
                let count = overview.tasks.lazy.filter { $0.queue.category == group && $0.state != .completed }.count
                destination(group.rawValue, TaskQueue.allCases.first { $0.category == group }!.icon,
                            count: count, selected: category == group) {
                    page.category = group
                    page.issues = false
                }
            }
            Spacer()
            Text(page.connection).font(.callout).foregroundStyle(.secondary).padding(10)
        }
        .padding(14).frame(width: 210)
    }

    private func stat(_ title: String, _ number: Int, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title).foregroundStyle(.secondary)
            Text("\(number)").bold()
        }
    }

    private var summary: some View {
        HStack(spacing: 16) {
            Text("\(overview.photos) 组照片  ·  \(overview.tasks.count) 项任务").font(.headline)
            Spacer()
            stat("运行", overview.running, Color(nsColor: accent))
            stat("等待", overview.waiting, .blue)
            stat("暂停", overview.paused, .orange)
            stat("待处理", overview.issues, .red)
            stat("完成", overview.completed, .secondary)
        }
        .monospacedDigit().padding(16)
        .background(Color(nsColor: panelColor), in: RoundedRectangle(cornerRadius: 12))
    }

    private func cards(_ group: TaskCategory) -> some View {
        let visible = overview.cards(in: group, issuesOnly: issues)
        return Group {
            if (category == nil || category == group) && !visible.isEmpty {
                if group == .files {
                    if category != .files {
                        HStack {
                            Text(group.rawValue).font(.title3.bold())
                            Spacer()
                            Button("传输管理") { page.showTransfers(history: true) }
                        }
                    }
                } else { Text(group.rawValue).font(.title3.bold()).padding(.top, 6) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 318), spacing: 14)], spacing: 14) {
                    ForEach(visible, id: \.self) { queue in
                        QueueCard(page: page, queue: queue, items: overview.queues[queue] ?? [], browser: page.browser,
                                  openPhotos: { page.showPhotos(queue) }, openPaths: { page.showPaths = true })
                    }
                }
            }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(issues ? "待处理" : category?.rawValue ?? "队列总览").font(.title2.bold())
                    Spacer()
                    Button(page.paused(nil) ? "恢复全部…" : "暂停全部…") { page.confirmGlobalChange() }
                        .disabled(page.sending)
                    Button { page.showPhotos() } label: { Label("照片明细", systemImage: "photo.stack") }
                    Button { page.refresh() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                }
                Text(page.message).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .frame(height: 16).help(page.message)
                summary
                ForEach(TaskCategory.allCases, id: \.self) { group in cards(group) }
                if issues && overview.issues == 0 { Text("暂无待处理的任务").foregroundStyle(.secondary) }
            }.padding(24)
        }.background(Color(nsColor: bg))
    }

    var body: some View {
        if page.showPaths {
            PathPlanView(preview: page.paths) { page.showPaths = false }
        } else if let session = page.dispatch {
            NASDispatchPanel(session: session, rated: session.rated) { page.browser?.closeNASDispatch() }
                .frame(maxWidth: 680)
        } else {
            // Keep the overview mounted, including its exact scroll offset and filters.
            HStack(spacing: 0) {
                sidebar
                Divider()
                if category == .files, let browser = page.browser {
                    if page.transferTab == .bin {
                        BinGallery(model: browser.transfers, selection: page.bin)
                    } else {
                        ManagerView(model: browser.transfers,
                                    queues: AnyView(ScrollView { cards(.files).padding(14) }),
                                    selectedTab: $page.transferTab)
                    }
                } else { content }
            }
                .opacity(page.matrix == nil && !page.showingNodes ? 1 : 0)
                .allowsHitTesting(page.matrix == nil && !page.showingNodes)
                .accessibilityHidden(page.matrix != nil || page.showingNodes)
                .overlay {
                    if page.showingNodes { ComputeNodes(page: page) }
                    else if let matrix = page.matrix {
                        TaskMatrixView(page: page, matrix: matrix)
                            .allowsHitTesting(page.previewPhoto == nil)
                            .accessibilityHidden(page.previewPhoto != nil)
                            .overlay {
                                if let photo = page.previewPhoto {
                                    TaskPhotoView(page: page, photo: photo).id(photo)
                                }
                            }
                    }
                }
        }
    }
}

private struct QueueCard: View {
    @ObservedObject var page: TaskWorkspace
    let queue: TaskQueue
    let items: [GalleryTask]
    weak var browser: Browser?

    let openPhotos: () -> Void
    let openPaths: () -> Void

    private var prominent: GalleryTask? {
        items.first { $0.state.issue } ?? items.first { $0.state == .active } ??
            items.first { $0.state != .completed } ?? items.first
    }

    private var transfer: Manager? {
        if queue == .archive, browser?.transfers.active == nil, browser?.transfers.archiving == true { return browser?.transfers }
        guard queue.category == .files, let manager = browser?.transfers,
              let active = manager.active, items.contains(where: { $0.transferID == active }) else { return nil }
        return manager
    }

    private var detail: String {
        if let transfer { return transfer.details }
        guard let item = prominent else { return "暂无任务" }
        return [item.node ?? "", item.detail].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private var controls: some View {
        if queue == .paths {
            Button("整理预览", action: openPaths)
        } else if queue == .archive, let browser, browser.transfers.archiving {
            Button("停止回收") { browser.transfers.archiveSlot?.flag.stop() }
        } else if queue.category == .files, let browser, let active = browser.transfers.active,
           items.contains(where: { $0.id.hasPrefix(active.uuidString) }) {
            Button("停止") { browser.copying?.stop() }
        } else if queue == .preview && browser?.warming != nil {
            Button("停止预读") { browser?.cancelWarm() }
        } else if queue == .pose && browser?.convertingPose == true {
            Button("停止打开白模") { browser?.cancelPhotoPose() }
        } else if queue == .verify && browser?.resultSync != nil {
            Button("停止同步") { browser?.resultSync?.stop() }
        }
    }

    var body: some View {
        let tally = TaskOverview(items)
        let progress = queue == .paths ? page.paths.progress : nil
        let count = progress?.total ?? items.count
        let completed = progress?.processed ?? tally.completed
        let running = transfer
        let archive = queue == .archive ? browser?.transfers.archiveSlot : nil
        let percent = archive?.fraction ?? running?.fraction ?? (Double(completed) / Double(max(1, count)))
        let state = running.map { $0.paused ? "已暂停" : $0.archiveWaiting ? "等待网络" : "运行中" } ?? prominent?.state.title ?? "空闲"
        let color: Color = tally.issues > 0 ? .red : tally.paused > 0 ? .orange : Color(nsColor: accent)
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label(queue.title, systemImage: queue.icon).font(.headline)
                Spacer()
                Text(page.paused(queue) ? "队列已暂停" : state).foregroundStyle(items.isEmpty ? Color.secondary : color)
                    .font(.callout.weight(.medium))
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if let running {
                    Text(running.status).font(.headline).minimumScaleFactor(0.75)
                } else {
                    Text("\(completed)").font(.title2.bold())
                    Text("/ \(count) " + (progress != nil ? "组已处理" : queue.category == .files ? "组已核验（含历史）" : "项完成")).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(Int(percent * 100))%")
            }
            GeometryReader { area in
                Capsule().fill(Color(nsColor: line))
                    .overlay(alignment: .leading) {
                        Capsule().fill(color).frame(width: area.size.width * percent)
                    }
            }.frame(height: 6).accessibilityLabel(running == nil ? "完成进度" : "当前阶段进度").accessibilityValue("\(Int(percent * 100))%")
            Text(detail).font(.callout).foregroundStyle(.secondary)
                .lineLimit(queue.category == .files ? 4 : 2).help(detail)
            Spacer(minLength: 0)
            HStack {
                Text("\(tally.running) 运行　\(tally.waiting) 等待")
                if tally.paused > 0 { Text("\(tally.paused) 暂停") }
                if tally.issues > 0 { Text("\(tally.issues) 异常").foregroundStyle(.red) }
                Spacer()
                controls
                TaskActions(page: page, queue: queue)
                Button(action: queue == .paths ? openPaths : openPhotos) { Image(systemName: "chevron.right") }
                    .accessibilityLabel("查看" + queue.title + "照片明细")
            }.font(.callout).controlSize(.small)
        }
        .monospacedDigit().lineLimit(1).padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: queue.category == .files ? 218 : 184, alignment: .topLeading)
        .background(Color(nsColor: panelColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(tally.issues > 0 ? .red.opacity(0.6) : Color(nsColor: line)))
        .contentShape(Rectangle())
        .onTapGesture(perform: queue == .paths ? openPaths : openPhotos)
    }
}
#endif
