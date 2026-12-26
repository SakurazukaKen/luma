#if LUMA2
import SwiftUI

extension CardReview {
    // Never ask an unavailable SMB server for volume properties on insertion.
    static func devices() -> [URL] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        var disks = Array(repeating: statfs(), count: Int(count) + 8)
        let bytes = Int32(disks.count * MemoryLayout<statfs>.stride)
        let found = getfsstat(&disks, bytes, MNT_NOWAIT)
        var result = [URL]()
        for var disk in disks.prefix(max(0, Int(found))) where disk.f_flags & UInt32(MNT_LOCAL) != 0 {
            let path = withUnsafeBytes(of: &disk.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if path.hasPrefix("/Volumes/"), cardIdentity(dir(path)) != nil { result.append(dir(path)) }
        }
        return result.sorted { $0.path < $1.path }
    }
}

final class CardPanel: NSObject, ObservableObject, NSWindowDelegate {
    enum Mode: String, CaseIterable { case photos = "导入照片", movies = "视频", clear = "清理存储卡" }
    unowned let browser: Browser
    private var window: NSWindow?
    private var operation: StopFlag?
    private var watching = false
    private var discovering = UUID()
    private var cleaning = false
    private var scope: Set<String>?
    private var requestedID: String?
    @Published private(set) var devices = [URL]()
    @Published private(set) var review: CardReview?
    @Published private(set) var message = ""
    @Published private(set) var running = false
    @Published private(set) var mode: Mode = .photos
    @Published private(set) var day = ""
    @Published private(set) var filter: CardReview.Status?
    @Published private(set) var selected = Set<String>()
    @Published private(set) var visible = [CardReview.Row]()
    @Published private(set) var totals = [CardReview.Status: Int]()
    @Published private(set) var days = [String]()
    @Published private(set) var destination = ""
    @Published var videoZone = ""
    @Published var videoDay = ""

    init(_ browser: Browser) { self.browser = browser }

    func watch() {
        guard !watching else { return }
        watching = true
        for note in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(mountChange(_:)), name: note, object: nil)
        }
        discover()
    }

    @objc private func mountChange(_ note: Notification) { discover() }

    private func discover(open: Bool = false) {
        let ticket = UUID()
        discovering = ticket
        let wanted = requestedID
        DispatchQueue.global(qos: .utility).async {
            let found = CardReview.devices()
            let volume = wanted.map { id in found.first { cardIdentity($0) == id } } ?? found.first
            DispatchQueue.main.async { [weak self] in
                guard let self, discovering == ticket else { return }
                devices = found
                browser.needsDisplay = true
                if open {
                    if let volume { load(volume) }
                    else { message = wanted == nil ? "未找到带 DCIM 的外置卷。请插卡或手动选择卡根目录。" : "请连接这次导入使用的原卡。" }
                } else if let current = review?.volume, !found.contains(current), !cleaning {
                    operation?.stop()
                    review = nil
                    message = "存储卡已断开，请重新选择。"
                }
            }
        }
    }

    func open(cleaning job: TransferJob? = nil) {
        if window == nil {
            let view = NSHostingView(rootView: CardPanelView(model: self))
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 950, height: 675),
                                 styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.title = "存储卡"
            panel.contentView = view
            panel.minSize = NSSize(width: 810, height: 540)
            panel.delegate = self
            panel.center()
            window = panel
        }
        window?.makeKeyAndOrderFront(nil)
        guard !running else { return }
        requestedID = job?.cardID
        scope = job.map { Set($0.items.map { $0.photo.id }) }
        mode = job == nil ? .photos : .clear
        review = nil
        message = "正在查找存储卡…"
        discover(open: true)
    }

    func windowWillClose(_ notification: Notification) {
        discovering = UUID()
        operation?.stop()
        if !cleaning { operation = nil; running = false }
        review = nil
        visible = []
        selected = []
        scope = nil
        requestedID = nil
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = dir("/Volumes")
        panel.prompt = "选择存储卡"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let id = try checkedCardIdentity(url)
            if let requestedID, id != requestedID { throw fault("请连接原卡，或从侧栏打开其他卡") }
            load(url)
        } catch { browser.alert("无法识别该卷", error.localizedDescription) }
    }

    func refresh() {
        if let volume = review?.volume { load(volume) }
        else { discover(open: true) }
    }

    func load(_ volume: URL) {
        guard !running else { return }
        discovering = UUID()
        let flag = StopFlag()
        operation = flag
        running = true
        message = "正在读取 " + volume.lastPathComponent + "…"
        review = nil
        visible = []
        selected = []
        destination = browser.target.path
        var roots = LibrarySettings().localRoots
        let paired = browser.sharedCheckpoint
        let shared = paired?.root == browser.root && paired?.revoked != true
        if !shared && !browser.networkFolder && !browser.singlePhoto && !browser.root.isEmpty { roots.append(browser.root) }
        let remote = shared ? browser.library : []
        let network = shared && browser.online ? paired?.ratingService.map { CardReview.Network(root: browser.root, service: $0) } : nil
        let directories = roots, expected = requestedID
        let volumes = browser.transfers.volumes
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try CardReview.scan(volume, roots: directories, remote: remote, network: network, volumes: volumes, flag: flag) { text in
                    DispatchQueue.main.async { [weak self] in
                        if self?.operation === flag { self?.message = text }
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, operation === flag else { return }
                operation = nil
                running = false
                switch result {
                case .failure(let error): message = flag.value ? "已停止扫描" : error.localizedDescription
                case .success(let value):
                    guard expected == nil || expected == value.cardID else { message = "请连接原存储卡"; return }
                    review = value
                    message = value.warnings.joined(separator: " · ")
                    totals = Dictionary(grouping: value.rows, by: \.status).mapValues(\.count)
                    days = Set(value.rows.compactMap(\.day)).sorted(by: >)
                    change(mode)
                }
            }
        }
    }

    func change(_ newMode: Mode) {
        mode = newMode
        day = ""
        filter = nil
        updateVisible()
        selected = newMode == .photos ? Set(visible.filter { $0.status == .fresh }.map(\.id)) : []
    }
    func show(day: String) {
        self.day = day
        updateVisible()
        if mode == .photos { selectShown() } else { unselect() }
    }
    func show(status: CardReview.Status?) {
        filter = status
        updateVisible()
        selectShown()
    }
    private func updateVisible() {
        visible = (review?.rows ?? []).filter { row in
            (mode != .clear || (row.status.canClear && scope?.contains(row.id) != false)) &&
                (day.isEmpty || row.day == day) && (filter == nil || row.status == filter)
        }
    }
    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }
    func selectShown() {
        if mode == .movies { selected = Set(review?.movies.map { $0.photo.id } ?? []) }
        else { selected = Set(visible.filter { mode == .clear || $0.status == .fresh }.map(\.id)) }
    }
    func unselect() { selected = [] }
    func stop() { operation?.stop() }

    func perform() {
        guard let review, !running, !selected.isEmpty else { return }
        let transfers = browser.transfers
        guard !transfers.busy else { browser.toast("请等待当前文件操作完成"); return }
        if mode == .clear { startCleanup(review); return }
        do {
            guard destination == browser.target.path else { throw fault("接收目录已改变，请重新扫描") }
            let jobs: [TransferJob]
            if mode == .photos {
                jobs = [try review.importJob(selected: selected, destination: destination)]
            } else {
                if !videoDay.isEmpty && canonicalDate(videoDay) != videoDay { throw fault("请填写有效日期 YYYY-MM-DD") }
                jobs = try review.videoJobs(selected: selected, destination: destination,
                     options: VideoArchive(timeZone: TimeZone(identifier: videoZone), fallbackDay: videoDay.isEmpty ? nil : videoDay))
            }
            window?.close()
            for job in jobs { browser.enqueue(job) }
        } catch { browser.alert("无法开始导入", error.localizedDescription) }
    }

    private func startCleanup(_ value: CardReview) {
        let manager = browser.transfers
        guard browser.copying == nil, manager.waiting.isEmpty else { message = "请等待当前传输结束后再清卡"; return }
        if value.rows.contains(where: { selected.contains($0.id) && $0.status == .nas }), let network = value.network,
           browser.root != network.root || browser.sharedCheckpoint?.ratingService != network.service || browser.sharedCheckpoint?.revoked == true {
            message = "共享图库已变化，请重新扫描"
            return
        }
        let ids = selected
        let rows = value.rows.filter { ids.contains($0.id) && $0.status.canClear }
        let nas = rows.filter { $0.status == .nas }.count
        let files = rows.reduce(0) { $0 + $1.members.count }
        guard !rows.isEmpty, rows.count == ids.count, !value.cardID.hasPrefix("mount-") else { message = "无法确认原卡或所选范围"; return }
        let warning = """
        \(value.volume.path) · \(files) 个文件，含配对照片及照片附属文件
        保留副本位于 Mac 的有 \(rows.count - nas) 组，NAS 的有 \(nas) 组。

        NAS 断线时先清理有 Mac 副本的组。后台重连后会继续核验其余所选组，停止可取消重试。快速比对只抽查部分内容，可能漏掉损坏。卡外可能只剩一份副本。逐组永久删除，不经过回收站，停止后无法恢复已删除的文件。视频保留。
        """
        guard browser.confirm("永久删除卡上所选的 \(rows.count) 组照片？", warning, "快速比对并永久删除") else { return }
        let flag = StopFlag(), volumes = manager.volumes
        browser.copying = flag
        manager.busy = true
        manager.status = "正在清卡"
        operation = flag
        cleaning = true
        running = true
        message = "正在复核所选副本…"
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = Result {
                try value.clear(selected: ids, volumes: volumes, flag: flag, waiting: { delay in
                    DispatchQueue.main.async { [weak self] in
                        guard let self, operation === flag else { return }
                        message = "正在清卡 · NAS 断线，\(delay) 秒后重试 · 停止可取消"
                        manager.status = message
                    }
                }) { count, total in
                    DispatchQueue.main.async { [self] in message = "正在清卡 · \(count) / \(total) 组" }
                }
            }
            DispatchQueue.main.async { [self] in
                manager.busy = false
                browser.copying = nil
                running = false
                cleaning = false
                operation = nil
                review = nil
                visible = []
                selected = []
                switch result {
                case .success(let report):
                    message = (flag.value ? "已停止 · " : "") + "已清理 \(report.removed) 组，异常 \(report.skipped) 组"
                    if let reason = report.issues.first { message += " · " + reason }
                case .failure(let error): message = "清卡中断，请重新扫描 · " + error.localizedDescription
                }
                manager.status = message
                browser.nextTask()
            }
        }
    }
}
#endif
