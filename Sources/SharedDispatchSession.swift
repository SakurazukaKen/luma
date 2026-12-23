#if LUMA2
import SwiftUI
import Combine

// Owned by the task inspector. Only an explicit refresh can change an
// inventory. Opening the inspector never enrolls photos or syncs results.
final class NASDispatchSession: ObservableObject {
    private weak var browser: Browser?
    private let paired: () throws -> MacRatingDevice?
    let rated: NASRatedSession
    @Published private(set) var manual = false
    private var visible = false
    private var visibility: AnyCancellable?
    private var active: StopFlag?
    private var stopped = false
    private var timer: DispatchWorkItem?
    private var scope: Scope?
    @Published private(set) var sending = false
    @Published private(set) var selected = [Shot]()
    @Published private(set) var catalogReady = false
    @Published private(set) var source = ""
    @Published private(set) var standalone = false

    // All fields are in-memory values. No database, credential or SMB calls
    // on the main thread, including when the filmstrip moves rapidly.
    private struct Scope: Equatable {
        let root: String
        let cursor, service, current: String?
        let revision: Int?
        let generation: UUID
        let grid, valid: Bool
        let corrections: Int
        let exclusions: Set<String>

        init(_ browser: Browser) {
            root = browser.root
            cursor = browser.sharedCheckpoint?.cursor
            service = browser.sharedCheckpoint?.ratingService
            current = browser.current?.cacheID
            revision = browser.current?.sharedRevision
            generation = browser.resultGeneration
            grid = browser.grid
            valid = !browser.singlePhoto && !root.isEmpty && browser.inspectorMode == .tasks &&
                browser.workspace == nil && browser.sharedSync == nil && browser.resultSync == nil &&
                browser.scanning == nil && !browser.macLoading && browser.copying == nil &&
                !browser.clearingAnalysis && !browser.clearingPoseCache && !browser.transfers.busy &&
                !browser.searching && (browser.sharedCheckpoint.map {
                    $0.complete && $0.protected == true && $0.root == browser.root && $0.ratingService != nil
                } ?? true)
            corrections = browser.db.identities.corrections.events.count
            exclusions = browser.localAIExcluded
        }
    }

    @Published private(set) var busy = false
    @Published private(set) var syncing = false
    @Published private(set) var message = ""
    @Published private(set) var report: NASDispatch.Report?
    @Published private(set) var options = [Shot]()
    @Published private(set) var checked = [Shot]()
    @Published private(set) var module = NASDispatch.Module.semantic
    @Published private(set) var target: String?

    init(_ browser: Browser, paired: @escaping () throws -> MacRatingDevice?) {
        self.browser = browser
        self.paired = paired
        rated = NASRatedSession(paired: paired)
    }

    func observeVisibility() {
        let notices = [NSApplication.didBecomeActiveNotification, NSApplication.willResignActiveNotification,
                       NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                       NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification]
        visibility = Publishers.MergeMany(notices.map { NotificationCenter.default.publisher(for: $0) })
            .sink { [weak self] notice in
                guard let self else { return }
                if let window = notice.object as? NSWindow, window !== self.browser?.window { return }
                if notice.name == NSApplication.willResignActiveNotification ||
                    notice.name == NSWindow.didResignKeyNotification || notice.name == NSWindow.willCloseNotification {
                    self.setVisible(false)
                } else { self.updateVisibility() }
            }
        updateVisibility()
    }

    private func updateVisibility() {
        guard let browser, let window = browser.window else { setVisible(false); return }
        setVisible(window.isKeyWindow && window.occlusionState.contains(.visible) &&
                   NSApp.isActive && !browser.isHiddenOrHasHiddenAncestor)
    }

    func showPairing() {
        guard !stopped, rated.needsPairing else { return }
        setVisible(false)
        browser?.settings(tab: 4)
        updateVisibility()
    }

    func setVisible(_ value: Bool) {
        guard !stopped, value != visible else { return }
        visible = value
        updateSection()
    }

    func showManual(_ value: Bool) {
        guard !stopped, value != manual, !sending, !syncing, !rated.changing else { return }
        manual = value
        updateSection()
    }

    private func updateSection() {
        rated.setVisible(visible && !manual)
        if manual && visible { refresh(); return }
        timer?.cancel()
        guard !syncing else { return }
        active?.stop()
        active = nil
        report = nil
        busy = false
        sending = false
        catalogReady = false
        options = []
        selected = []
    }

    func stop() {
        stopped = true
        visibility = nil
        rated.setVisible(false)
        timer?.cancel()
        timer = nil
        selected = []
        syncing = false
        sending = false
        active?.stop()
        active = nil
        report = nil
        options = []
        checked = []
        busy = false
    }

    func toggle(_ copy: Shot) {
        guard !stopped, visible, manual, !syncing, !sending else { return }
        if let at = checked.firstIndex(where: { $0.id == copy.id }) {
            checked.remove(at: at)
        } else if checked.count < NASDispatch.limit,
                  let option = options.first(where: { $0.id == copy.id && $0.sharedRevision == copy.sharedRevision }) {
            checked.append(option)
        }
        refresh()
    }

    func clearSelection() {
        guard !sending else { return }
        checked = []
        refresh()
    }

    func choose(_ next: NASDispatch.Module) {
        guard !sending, next != module else { return }
        module = next
        target = nil
        refresh()
    }

    func assign(_ id: String?) {
        guard !sending else { return }
        target = id
    }

    var canEnqueue: Bool {
        guard visible, manual, !busy, let report, report.tasks.contains(where: { $0.state == .missing || $0.state == .waiting })
        else { return false }
        if report.formatIssue != nil { return false }
        guard let target else { return true }
        return report.nodes.contains { $0.id == target && $0.accepts(report.order.formats) }
    }

    func enqueue() {
        guard canEnqueue, let report else { return }
        refresh(writing: report)
    }

    // Selection changes invalidate both an old button and any response still
    // in flight. Explicit checkmarks survive stepping through this result set.
    func update() {
        guard !stopped, let browser else { return }
        if browser.singlePhoto {
            browser.closeNASDispatch()
            return
        }
        guard visible, manual, Scope(browser) != scope else { return }
        refresh()
    }

    private func schedule(after delay: Double) {
        timer?.cancel()
        let next = DispatchWorkItem { [weak self] in self?.refresh(poll: true) }
        timer = next
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: next)
    }

    private struct Page {
        let options, selected: [Shot]
        let result: Result<NASDispatch.Report?, Error>
    }

    func refresh(writing review: NASDispatch.Report? = nil, poll: Bool = false) {
        guard !stopped, visible, manual, !syncing, let browser else { return }
        timer?.cancel()
        let now = Scope(browser)
        if let review, scope != now || !canEnqueue || report?.order != review.order {
            refresh()
            return
        }
        active?.stop()
        let changed = now != scope
        if scope?.root != now.root || scope?.cursor != now.cursor || scope?.service != now.service ||
            scope?.generation != now.generation || scope?.exclusions != now.exclusions ||
            scope?.corrections != now.corrections {
            checked = []
            target = nil
        }
        scope = now
        source = now.root
        standalone = now.cursor == nil
        if changed {
            options = []
            catalogReady = false
        }
        if changed || (!poll && review == nil) {
            report = nil
            selected = checked
        }
        busy = false
        sending = false
        guard now.valid else {
            message = browser.singlePhoto || now.root.isEmpty ? "请先打开 NAS 原片根目录。" : "请等待图库更新或完成共享清单同步。"
            if !browser.singlePhoto && !now.root.isEmpty { schedule(after: 3) }
            return
        }
        let url = browser.db.url, paired = paired, current = browser.current
        let picks = checked, module = module, target = target, corrections = browser.db.identities.corrections
        let start = min(max(0, browser.index), browser.list.count)
        let candidates = Array(browser.list[start...].prefix(12))
        let flag = StopFlag()
        active = flag
        busy = true
        sending = review != nil
        message = ""
        // Coalesce keyboard navigation and checkmarks before contacting the NAS.
        let delay = review == nil && !poll ? 0.16 : 0
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            let result = Result { () throws -> Page in
                try flag.checkpoint()
                let library = try SharedLibrary(url, inventory: now.cursor == nil ? .results : .shared)
                let catalog = try NASDispatch.Catalog(library, root: now.root, cursor: now.cursor,
                                                      photos: candidates + picks, exclusions: now.exclusions,
                                                      corrections: corrections)
                guard now.service == nil || catalog.service == now.service else { throw DeviceFailure.identity }
                let options = candidates.compactMap(catalog.option)
                var selected = picks
                if picks.isEmpty, !now.grid, let current, current.frameVersion != nil,
                   let verified = catalog.option(current) {
                    selected = [verified]
                }
                let response = Result { () throws -> NASDispatch.Report? in
                    guard !selected.isEmpty else { return nil }
                    let order = try NASDispatch(catalog: catalog, photos: selected, module: module)
                    try flag.checkpoint()
                    guard let device = try paired() else { throw fault("请先在设置中配对 Mac 设备") }
                    try flag.checkpoint()
                    guard DispatchQueue.main.sync(execute: { [weak self] in
                        self?.active === flag && self?.browser.map(Scope.init) == now
                    }), Set(LibrarySettings().aiExclusions) == now.exclusions else { throw SharedResultFailure.changed }
                    if let review { return try order.enqueue(on: device, reviewed: review, target: target) }
                    return try order.status(on: device)
                }
                return Page(options: options, selected: selected, result: response)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active === flag, let browser = self.browser else { return }
                self.busy = false
                self.sending = false
                guard Scope(browser) == now else { self.update(); return }
                do {
                    let page = try result.get()
                    self.catalogReady = true
                    self.options = page.options
                    self.selected = page.selected
                    self.report = try page.result.get()
                    if self.report != nil { self.schedule(after: 3) }
                } catch {
                    if case .failure = result {
                        self.catalogReady = false
                        self.options = []
                        self.selected = []
                    }
                    self.report = nil
                    if self.standalone, let failure = error as? SharedResultFailure,
                       failure == .changed || failure == .inventory {
                        self.message = "请核对来源并更新 AI 清单。"
                    } else { self.message = error.localizedDescription }
                    if case DeviceFailure.connection = error { self.schedule(after: 10) }
                }
            }
        }
    }

    func syncInventory() {
        guard !stopped, visible, manual, !busy, let browser, !browser.singlePhoto, !browser.root.isEmpty,
              browser.inspectorMode == .tasks, browser.sharedCheckpoint == nil,
              browser.sharedSync == nil, browser.resultSync == nil, browser.scanning == nil,
              !browser.macLoading, !browser.clearingAnalysis, !browser.clearingPoseCache,
              !browser.convertingPose, !browser.comparingModels, browser.copying == nil,
              !browser.transfers.busy else { return }
        let url = browser.db.url, root = browser.root, paired = paired, flag = StopFlag()
        timer?.cancel()
        let resume = browser.semanticTask != nil
        active = flag
        busy = true
        syncing = true
        selected = []
        catalogReady = false
        report = nil
        checked = []
        options = []
        browser.sharedSync = flag
        browser.stopSemanticAnalysis()
        message = "核对 NAS 授权与 AI 排除"
        DispatchQueue.global(qos: .utility).async { [weak self, weak browser] in
            let result = Result { () throws -> Void in
                let library = try SharedLibrary(url, inventory: .results)
                try flag.checkpoint()
                guard let device = try paired() else { throw fault("请先在设置中配对 Mac 设备") }
                if let service = try library.checkpoint()?.ratingService, service != device.serviceID {
                    throw DeviceFailure.identity
                }
                _ = try library.resultInventory(device, root: root, flag: flag, locations: []) { page in
                    DispatchQueue.main.async { [weak self] in
                        if self?.active === flag { self?.message = "已核对 NAS 索引 \(page) 页" }
                    }
                }
            }
            DispatchQueue.main.async { [weak self, weak browser] in
                if let browser, browser.sharedSync === flag {
                    browser.sharedSync = nil
                    if resume, browser.root == root { browser.scheduleSemanticAnalysis() }
                    browser.needsDisplay = true
                }
                guard let self, self.active === flag else { return }
                self.syncing = false
                self.busy = false
                switch result {
                case .success: self.refresh()
                case .failure(let error): self.message = error.localizedDescription
                }
            }
        }
    }
}
#endif
