import SwiftUI

final class CatalogQueuePanel: ObservableObject {
    private let sync: CatalogSync
    private let browser: Browser
    private var queue = CatalogQueue()
    private var matches: [Int]?
    private var search: DispatchWorkItem?
    private var request = UUID()
    private var indexing = false
    private var revision: CatalogSync.Revision?

    var checked: Date? { sync.checked }
    var path: String { sync.selected?.path ?? "请先在「LrC 主照片评分核对」中指定目录" }
    var status: String {
        if sync.running { return "正在核对评分…" }
        guard let checked else { return "本次打开 Luma 后尚未同步此目录" }
        return "上次同步检查 " + checked.formatted(date: .numeric, time: .standard) +
            "  ·  " + sync.status.replacingOccurrences(of: "\n", with: "  ·  ")
    }
    var snapshotStatus: String {
        guard let observed = queue.observed else { return "" }
        return "目录快照 " + observed.formatted(date: .numeric, time: .standard)
    }
    var counts: [PendingRating.Category: Int] { queue.counts }
    @Published var mode: CatalogSync.Mode
    @Published private(set) var loading = false
    @Published private(set) var message = ""
    @Published var filter: PendingRating.Category? { didSet { if oldValue != filter { applyFilter() } } }
    @Published var query = "" { didSet { if oldValue != query { applyFilter() } } }

    private let pageSize = 40
    @Published var page = 1
    var total: Int { matches?.count ?? queue.entries.count }
    var pageCount: Int { max(1, (total + pageSize - 1) / pageSize) }
    var rows: [PendingRating] {
        guard !loading, (1...pageCount).contains(page) else { return [] }
        let start = (page - 1) * pageSize
        return (start..<min(start + pageSize, total)).map { queue.entries[matches?[$0] ?? $0] }
    }

    init(_ sync: CatalogSync, _ browser: Browser) {
        self.mode = sync.mode
        self.sync = sync
        self.browser = browser
    }

    func refreshIfChanged() {
        if !indexing, revision != sync.revision(browser) { refresh() }
    }

    func refresh(readCatalog: Bool = false) {
        revision = sync.revision(browser)
        indexing = true
        loading = true
        search?.cancel()
        let id = UUID()
        request = id
        sync.inspect(browser, readCatalog: readCatalog) { [weak self] result in
            guard let self, request == id else { return }
            indexing = false
            guard revision == sync.revision(browser) else { refresh(); return }
            switch result {
            case .success(let value):
                queue = value
                message = queue.observed == nil ? "目录不可读 · 仅列出本机待确认评分，导入状态未知" : ""
            case .failure(let error):
                queue = CatalogQueue()
                message = error.localizedDescription
            }
            applyFilter(resetPage: false)
        }
    }

    var dialog: NSAlert {
        let dialog = NSAlert()
        dialog.messageText = "LrC 主照片双向评分 · 实验功能"
        dialog.informativeText = "同步会更新双方星级，包括清除评分。切换模式会撤回尚未执行的请求。请使用新版 \(bridgeName) 和隔离测试目录。"
        let host = NSHostingView(rootView: CatalogQueueView(panel: self))
        host.setFrameSize(host.fittingSize)
        dialog.accessoryView = host
        dialog.addButton(withTitle: "取消")
        dialog.addButton(withTitle: "保存模式")
        dialog.addButton(withTitle: "保存并立即同步")
        return dialog
    }

    private func applyFilter(resetPage: Bool = true) {
        if resetPage { page = 1 }
        guard !indexing else { return }
        search?.cancel()
        search = nil
        let id = UUID()
        request = id
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty || filter != nil else {
            matches = nil
            page = min(page, pageCount)
            loading = false
            return
        }
        loading = true
        let job = DispatchWorkItem { [weak self, queue, filter] in
            let indices = queue.entries.indices.filter {
                let row = queue.entries[$0]
                return (filter == nil || row.category == filter) &&
                       (query.isEmpty || row.path.localizedCaseInsensitiveContains(query))
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, request == id else { return }
                guard revision == sync.revision(browser) else { refresh(); return }
                matches = indices
                page = min(page, pageCount)
                search = nil
                loading = false
            }
        }
        search = job
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.12, execute: job)
    }
}

extension PendingRating {
    // Render only visible rows. An absent local choice is not a clear.
    var values: String {
        func label(_ value: Int?) -> String {
            guard let value else { return "未知" }
            return value > 0 ? "\(value) 星" : "未评分"
        }
        let luma: String
        if let conflict = local?.conflict {
            let choices = conflict.keys.sorted().map {
                let source = $0.hasPrefix("LrC · ") ? "LrC" : $0
                return source + " " + label(conflict[$0])
            }.joined(separator: "、")
            luma = "冲突（" + choices + "）"
        } else if let local, local.choices.isEmpty {
            luma = reason == .clear ? "未评分（撤销后恢复）" : "未评分（无清分指令）"
        } else if local?.stars == 0 {
            luma = "未评分（明确清除）"
        } else { luma = label(local?.stars) }
        return "上次共同值 \(label(common))    ·    Luma \(luma)    ·    LrC \(label(lightroom))"
    }

    var action: String {
        switch bridge {
        case .waiting: return "已发给 \(bridgeName)，等待回读主照片"
        case .timeout: return "\(bridgeName) 未响应。请打开指定目录、启用插件后重试"
        case .differentCatalog(let path): return "请切回指定目录。插件上次报告的目录为 " + path
        case .incomplete: return "\(bridgeName) 回读不完整。请检查主照片和插件后重试"
        case nil: break
        }
        switch reason {
        case .missing: return "未找到主照片。请自行导入指定目录，再同步评分"
        case .conflict: return "评分冲突。请在「评分冲突」筛选中重新打分"
        case .identity: return "照片身份或主照片关联不确定。请刷新图库并核对原片和目录"
        case .merge: return "首次评分不一致。请到「LrC 主照片评分核对」逐张选择"
        case .original: return "无法确认原片。请连接原片并刷新图库"
        case .clear: return "待清除主照片评分。同步时先核对目录值，再写入并回读"
        case .send: return "待提交 Luma 评分。同步时先核对目录值，再写入并回读"
        case .preserve: return "首次核对将保留目录星级，等待 \(bridgeName) 回读"
        case .readback: return "待回读主照片评分。核对后更新 Luma，不向 Lightroom 写入"
        case .unavailable: return "恢复指定目录后再同步，当前无法确认主照片及目录评分"
        }
    }
}

private struct CatalogQueueView: View {
    @ObservedObject var panel: CatalogQueuePanel

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(panel.path).lineLimit(1).truncationMode(.middle).help(panel.path).textSelection(.enabled)
            HStack {
                Picker("同步模式", selection: $panel.mode) {
                    ForEach(CatalogSync.Mode.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented).frame(width: 275)
                Text("自动模式每 30 秒核对。查看列表不会启动同步或导入。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text(panel.status).font(.callout).lineLimit(1).help(panel.status)
            HStack {
                TextField("搜索文件名或路径", text: $panel.query)
                Picker("状态", selection: $panel.filter) {
                    Text("全部待处理").tag(PendingRating.Category?.none)
                    ForEach(PendingRating.Category.allCases, id: \.self) { kind in
                        Text("\(kind.rawValue) · \(panel.counts[kind, default: 0])").tag(Optional(kind))
                    }
                }.frame(width: 190)
                Button("只读刷新目录") { panel.refresh(readCatalog: true) }.disabled(panel.loading)
            }
            if !panel.message.isEmpty {
                Text(panel.message).foregroundStyle(.orange).lineLimit(1).help(panel.message)
            }
            if panel.loading {
                ProgressView("正在整理评分…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if panel.rows.isEmpty {
                Text(panel.message.isEmpty ? "当前列表没有待处理的主照片" : "暂无可列出的本机评分")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(panel.rows, id: \.path) { row in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(row.category.rawValue).fontWeight(.semibold)
                                        .foregroundStyle(row.category == .review ? Color.orange : Color.accentColor)
                                    Text(row.path).lineLimit(1).truncationMode(.middle).help(row.path).textSelection(.enabled)
                                }
                                Text(row.values).lineLimit(1).help(row.values)
                                Text(row.action).font(.callout).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle).help(row.action)
                            }.padding(7)
                            Divider()
                        }
                    }
                }.background(.background).id(panel.page)
            }
            HStack {
                Text(panel.loading ? "正在读取列表…" : "符合条件 \(panel.total) 项")
                    .foregroundStyle(.secondary)
                if !panel.loading {
                    Text(panel.snapshotStatus).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("上一页") { panel.page -= 1 }.disabled(panel.loading || panel.page <= 1)
                Text("\(panel.page) / \(panel.pageCount)").monospacedDigit()
                Button("下一页") { panel.page += 1 }.disabled(panel.loading || panel.page >= panel.pageCount)
            }
        }.frame(width: 710, height: 395)
            .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
                panel.refreshIfChanged()
            }
    }
}

extension Browser {
    func showCatalogSync() {
        let target = catalogSync.selected
        let panel = CatalogQueuePanel(catalogSync, self)
        panel.refresh()
        let response = panel.dialog.runModal()
        guard response == .alertSecondButtonReturn || response == .alertThirdButtonReturn else { return }
        do {
            guard catalogSync.selected == target else { throw fault("指定目录已变化，请重新核对") }
            try catalogSync.configure(panel.mode, self)
            if response == .alertThirdButtonReturn && panel.mode != .off {
                let masters = mac.managedPhotos.filter { $0.needsIdentity && mac.catalogIDs.contains($0.id) }
                withIdentified(masters) { [self] _ in
                    catalogSync.run(self, manual: true)
                    toast(catalogSync.status)
                }
            } else { toast("LrC 评分同步 · " + panel.mode.rawValue) }
        } catch { alert("无法切换评分同步", error.localizedDescription) }
    }
}
