#if LUMA2
import SwiftUI

// This view of the library deliberately ignores the active page, day and
// selection. Capture both arrays without concatenating them on the UI thread.
extension Browser {
    func peopleLibrary() -> () throws -> PeopleLibrary {
        let url = db.url, root = root, state = sharedCheckpoint
        let corrections = db.identities.corrections, local = combined.local.photos
        let source = combined.source.photos
        let exclusions = localAIExcluded, access = analysisAccessReader()
        return {
            try PeopleLibrary(url: url, root: root, checkpoint: state, photos: local + source,
                              corrections: corrections, access: access(), exclusions: exclusions)
        }
    }
}

// Keep only one local directory warm during repeated searches. Its list()
// always checks current database revisions and allowed copies. Never cache a
// paired device or make a background request after leaving the UI.
final class PeopleCache {
    typealias Entry = (directory: PeopleDirectory, portraits: PeoplePortraits)
    let queue = DispatchQueue(label: "Luma.people", qos: .userInitiated)
    private(set) var portraits = PeoplePortraitCache()
    private(set) var wall = NASPeople.Wall()
    private var local: Entry?
    private var generation: UUID?
    private var expiry: DispatchWorkItem?

    func cached(_ generation: UUID) -> Entry? { self.generation == generation ? local : nil }

    func clear(revoke: Bool = false) {
        if revoke {
            portraits.revoke()
            portraits = PeoplePortraitCache()
            wall = NASPeople.Wall()
        }
        expiry?.cancel()
        expiry = nil
        local = nil
    }

    func remember(_ entry: Entry, for generation: UUID) {
        expiry?.cancel()
        local = entry
        self.generation = generation
        let timer = DispatchWorkItem { [weak self] in self?.clear() }
        expiry = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: timer)
    }
}

final class PeopleSession: ObservableObject, WorkspaceTool {
    typealias Factory = (PeopleSource, PeopleLibrary, StopFlag, Bool) throws -> PeopleDirectory
    private(set) weak var browser: Browser?
    private let make: Factory
    private let cache: PeopleCache
    private var loaded: PeopleCache.Entry?
    private var active: StopFlag?
    private weak var resolving: StopFlag?
    private var version: String?
    private var updating: StopFlag?
    private var updatingVersion: String?
    private var pendingDirectoryCount: Int?
    var hasDirectory: Bool { started && version != nil }
    private var started = false
    private var resetting = false
    private var waitingForInventory = false
    private var afterInventory: (() -> Void)?
    // Only online, read-only directory pages may use this snapshot. Local
    // projections are incomplete until the last exchange page commits.
    private var liveLibrary: PeopleLibrary? {
        guard source == .nas, let browser, let sync = browser.sharedSync,
              sync === browser.pairedSync, !sync.value, !browser.clearingAnalysis, !browser.singlePhoto,
              let live = browser.pairedPeopleLibrary, live.root == browser.root,
              let prior = browser.sharedCheckpoint, prior.revoked != true,
              prior.ratingService == live.checkpoint?.ratingService,
              live.exclusions == browser.localAIExcluded,
              live.corrections.events.count == browser.db.identities.corrections.events.count else { return nil }
        return live
    }
    private var reconnect: DispatchWorkItem?
    var reconnecting: Bool { reconnect != nil }
    private var retriedInitialList = false
    private var automaticSource = true
    private var pendingSubmission: ((PeopleFilter?) -> Void)?

    @Published private(set) var source: PeopleSource
    private(set) var wallRevision = UUID()
    @Published private(set) var groups = [PeopleGroup]() { didSet { wallRevision = UUID() } }
    @Published private(set) var total = 0
    @Published private(set) var detail: PeopleGroup?
    @Published private(set) var members = [PeopleFace]() {
        didSet {
            photoRevision = UUID()
            photos = members.filter { face in
                guard let shot = face.shot else { return false }
                return shot.unidentified != true && shot.frameVersion == face.frame
            }
            if !photos.contains(where: { $0.id == focusedFace }) { focusedFace = photos.first?.id }
        }
    }
    private(set) var photoRevision = UUID()
    private(set) var photos = [PeopleFace]()
    @Published var focusedFace: String?
    @Published var photoGrid = true
    @Published private(set) var memberTotal = 0
    @Published private(set) var checked = Set<String>()
    @Published private(set) var selection = PeopleSelection()
    // Keep the search, its loaded pages and any open group intact on cancel.
    struct MergeDraft {
        var target: PeopleGroup?
        var selected = [PeopleGroup]()
        var query = ""
        var groups = [PeopleGroup]()
        var total = 0
    }
    @Published private(set) var mergeDraft: MergeDraft?
    var mergeQuery: String {
        get { mergeDraft?.query ?? "" }
        set {
            guard let draft = mergeDraft, newValue != draft.query, !locked else { return }
            mergeDraft?.query = newValue
            mergePage(delay: 0.22)
        }
    }
    @Published private(set) var issue = ""
    @Published private(set) var notice = ""
    @Published private(set) var progress = ""
    @Published private(set) var blocked = false
    private var unresolved = Set<String>()

    private func checkSelection() {
        unresolved.formIntersection(selection.groups.map(\.id))
        if let lost = selection.groups.first(where: { unresolved.contains($0.id) }) {
            blocked = true
            issue = "请核对「\(lost.title)」的归属，移除该条件后可重新选择。"
        } else {
            blocked = false
            issue = ""
        }
    }
    @Published var query = "" {
        didSet {
            guard query != oldValue, !resetting else { return }
            cancelSearch()
            list(delay: 0.22)
        }
    }
    var mode: PeopleMode {
        get { selection.mode }
        set {
            guard newValue != selection.mode else { return }
            cancelSearch()
            selection.mode = newValue
        }
    }
    // A speculative next page may be cancelled by navigation or an edit.
    @Published private(set) var paging = false
    var busy: Bool { active != nil && !paging }
    var hasEmptyDirectory: Bool {
        loaded != nil && version != nil && !busy && progress.isEmpty && issue.isEmpty && groups.isEmpty
    }
    private(set) var listing = false
    var locked: Bool { busy && !listing }

    let managing: Bool
    @Published var wallSize: CGFloat = 72
    private var anchor: String?
    @Published private(set) var targets = [PeopleGroup]()
    @Published private(set) var targetQuery = ""
    private var targetOffset = 0
    private var targetTotal = 0
    private var refreshWall = false
    var hasMoreTargets: Bool { targetOffset < targetTotal }
    var movingCover: Bool { detail.map { checked.contains($0.cover.id) } ?? false }
    var remaining: Int { memberTotal - checked.count }
    var canSeparate: Bool { !busy && remaining > 0 && (1...1000).contains(checked.count) }
    @Published private var keeperID: String?

    var keeper: PeopleGroup? {
        selection.groups.first { $0.id == keeperID } ?? selection.groups.first
    }

    func keep(_ group: PeopleGroup) {
        guard selection.groups.contains(where: { $0.id == group.id }) else { return }
        keeperID = group.id
    }

    var mergeBlock: String? {
        let selected = mergeDraft.map { [$0.target].compactMap { $0 } + $0.selected } ?? selection.groups
        for (index, first) in selected.enumerated() {
            for other in selected.dropFirst(index + 1) {
                if let reason = first.mergeBlock(with: other) { return reason }
            }
        }
        return nil
    }

    @Published private(set) var showingIgnored = false
    @Published private(set) var candidateName = ""
    @Published private(set) var history: NASPeople.History?
    @Published private(set) var localChecks = [String: String]()
    var hasHistory: Bool { browser?.sharedCheckpoint != nil || loaded?.directory is NASPeople }

    func readHistory(earlier: Bool = false) {
        guard let browser, !busy else { return }
        let load = browser.peopleLibrary(), peer = browser.ratingPeer
        let previous = earlier ? history : nil
        if !earlier { history = nil }
        request("正在读取操作历史…", pageRead: true) { directory, flag in
            let remote: NASPeople
            if let nas = directory as? NASPeople { remote = nas }
            else {
                guard let device = try peer() else { throw fault("连接配对图库后可查看已同步的历史。") }
                remote = try NASPeople(library: load(), device: device, flag: flag, refresh: false)
            }
            return try remote.history(offset: previous?.entries.count ?? 0, version: previous?.version, flag: flag)
        } then: { state, page in
            state.history = NASPeople.History(version: page.version,
                entries: (previous?.entries ?? []) + page.entries, more: page.more)
        }
    }

    func undo(_ entry: NASPeople.Entry) {
        guard let browser, let history, !busy else { return }
        let load = browser.peopleLibrary(), peer = browser.ratingPeer
        request("正在撤销…") { directory, flag in
            if let remote = directory as? NASPeople {
                try remote.undo(entry, version: history.version, flag: flag)
                return true
            }
            guard let local = directory as? LocalPeople, let device = try peer() else {
                throw fault("连接配对图库后可撤销已同步的操作。")
            }
            let library = try load()
            let remote = try NASPeople(library: library, device: device, flag: flag, refresh: false)
            try remote.undo(entry, version: history.version, flag: flag)
            return (try? local.refreshAfterUndo(device: device, flag: flag)) != nil
        } then: { state, refreshed in
            state.history = nil
            state.cache.clear()
            if refreshed { state.browser?.refreshFaceResults() }
            else { state.browser?.invalidatePeople() }
            state.browser?.scheduleRatingCheck()
            state.reload()
            state.notice = refreshed ? "已撤销" + entry.title : "已撤销，本机等待同步"
        }
    }

    func profiles() -> [PeopleEdit] {
        do { return try browser?.db.profiles() ?? [] }
        catch { issue = error.localizedDescription; return [] }
    }

    func link(_ group: PeopleGroup, to choice: ProfileChoice) {
        guard managing, !showingIgnored else { return }
        edit(.link(group: group.id, profile: choice), message: "已关联模特档案，组员仅作为候选") { state, _ in
            state.afterRegrouping()
        }
    }

    func showIgnored(_ value: Bool) {
        guard managing, !busy, value != showingIgnored else { return }
        showingIgnored = value
        notice = ""
        clearSelection()
        if query.isEmpty { list() } else { query = "" }
    }

    func ignore(_ face: PeopleFace) {
        guard managing, let detail else { return }
        edit(.visibility(group: detail.id, members: [face.id], ignored: true), message: "已忽略此人脸") { state, _ in
            state.afterRegrouping()
        }
    }

    func ignore(_ group: PeopleGroup) {
        guard managing, !showingIgnored else { return }
        edit(.visibility(group: group.id, members: nil, ignored: true), message: "已忽略整组") { state, _ in
            state.afterRegrouping()
        }
    }

    func restore(_ group: PeopleGroup) {
        guard managing, showingIgnored else { return }
        edit(.visibility(group: group.id, members: nil, ignored: false), message: "已恢复人脸") { state, _ in
            state.afterRegrouping()
        }
    }

    func denySuggestion(_ group: PeopleGroup) {
        guard managing, let draft = mergeDraft, let target = draft.target,
              draft.groups.contains(where: { $0.id == group.id }) else { return }
        edit(.deny(groups: [target.id, group.id]), message: "已标记为不同的人") { state, _ in
            state.mergeDraft?.selected.removeAll { $0.id == group.id }
            state.clearSelection()
            state.refreshWall = true
            state.mergePage()
        }
    }

    func mergeSuggestion(_ group: PeopleGroup) {
        guard managing, let draft = mergeDraft, let target = draft.target,
              draft.groups.contains(where: { $0.id == group.id }) else { return }
        performMerge(MergeDraft(target: target, selected: [group]))
    }

    func denySelected() {
        guard managing, selection.groups.count == 2, mergeBlock == nil else { return }
        edit(.deny(groups: selection.groups.map(\.id)), message: "已标记为不同的人") { state, _ in
            state.clearSelection()
            state.list()
        }
    }

    func mergeSelected() {
        guard managing, !busy, let keeper, selection.groups.count > 1, mergeBlock == nil else { return }
        performMerge(MergeDraft(target: keeper, selected: selection.groups.filter { $0.id != keeper.id }))
    }

    init(_ browser: Browser, managing: Bool = false, make: Factory? = nil) {
        self.managing = managing
        self.browser = browser
        if make == nil {
            cache = browser.peopleCache ?? PeopleCache()
            browser.peopleCache = cache
        } else { cache = PeopleCache() }
        let saved = managing ? nil : browser.peopleFilter
        source = saved?.source ?? (browser.sharedCheckpoint == nil ? .local : .nas)
        if let saved {
            if !saved.version.isEmpty { version = saved.version }
            selection = saved.selection
            issue = saved.issue ?? ""
            blocked = true // Do not widen a previous query while validating it.
        }
        let paired = browser.ratingPeer
        self.make = make ?? Self.directory(paired)
    }

    static func directory(_ paired: @escaping () throws -> MacRatingDevice?) -> Factory {
        { source, library, flag, refresh in
            switch source {
            case .local: return try LocalPeople(library: library, flag: flag)
            case .nas:
                // A face exchange persists its version after each page. It
                // cannot tell us that the offline projection is complete.
                if let device = try paired() {
                    return try NASPeople(library: library, device: device, flag: flag, refresh: refresh)
                }
                if library.checkpoint != nil {
                    let directory = try LocalPeople(library: library, flag: flag)
                    if directory.paired { return directory }
                }
                throw fault("请在设备设置中配对这台 Mac。")
            }
        }
    }

    deinit { active?.stop() }

    @MainActor func cachedPortrait(_ face: PeopleFace) -> CGImage? {
        loaded?.portraits.cached(face)
    }

    @MainActor func storedPortrait(_ face: PeopleFace) async -> CGImage? {
        guard let portraits = loaded?.portraits else { return nil }
        let image = await portraits.stored(face)
        return loaded?.portraits === portraits && !Task.isCancelled ? image : nil
    }

    @MainActor func fetchPortraits(_ faces: [PeopleFace]) async -> PeoplePortraits.Delivery {
        await loaded?.portraits.fetch(faces) ?? .unavailable
    }

    @MainActor func portrait(_ face: PeopleFace, fetchRemote: Bool = true) async -> CGImage? {
        if let cached = cachedPortrait(face) { return cached }
        guard let portraits = loaded?.portraits, let shot = face.shot, shot.frameVersion == face.frame,
              let (picture, file) = browser?.pipe.peoplePreview(shot) else { return nil }
        let image = await portraits.image(face, preview: picture, file: file, fetchRemote: fetchRemote)
        return loaded?.portraits === portraits && !Task.isCancelled ? image : nil
    }

    func start() {
        guard !started else { return }
        started = true
        if automaticSource, browser?.sharedCheckpoint != nil, selection.groups.isEmpty { source = .nas }
        list()
    }

    func stop() {
        if browser?.searchSession?.people === self {
            if mergeDraft != nil {
                guard !locked else { return }
                cancelMerge()
            }
            if detail != nil { back() }
        } else { cancel() }
    }

    func handle(_ event: NSEvent) -> Bool {
        guard event.keyCode == 53 else { return false }
        if mergeDraft != nil { cancelMerge(); return true }
        guard detail != nil, !busy else { return false }
        back()
        return true
    }

    private func cancel() {
        reconnect?.cancel()
        reconnect = nil
        updating?.stop()
        updating = nil
        afterInventory = nil
        active?.stop()
        active = nil
        if paging { paging = false }
        progress = ""
    }

    private func request<Value>(_ message: String, listing: Bool = false, delay: TimeInterval = 0, refresh: Bool = false,
                                directoryLimit: Int? = nil, pageRead: Bool = false, coverID: String? = nil, recovering: Bool = false,
                                reconnectAttempt: Int = 0,
                                work: @escaping (PeopleDirectory, StopFlag) throws -> Value,
                                then: @escaping (PeopleSession, Value) -> Void) {
        guard let browser else { return }
        cancel()
        // Defer only read-only pages. Navigation or an access change cancels
        // this intent, and the resumed request checks the new grant and version.
        let live = pageRead ? liveLibrary : nil
        if pageRead && live == nil && browser.checkingPeopleInventory && !browser.clearingAnalysis {
            active = StopFlag()
            self.listing = listing
            progress = "正在核对共享图库，完成后自动加载…"
            afterInventory = { [weak self] in
                self?.request(message, listing: listing, refresh: refresh, directoryLimit: directoryLimit,
                              pageRead: true, recovering: recovering, reconnectAttempt: reconnectAttempt, work: work, then: then)
            }
            return
        }
        guard browser.sharedSync == nil || live != nil, !browser.clearingAnalysis else {
            if coverID != nil, managing, !browser.clearingAnalysis, browser.sharedCheckpoint?.revoked != true {
                issue = "封面未保存，正在更新清单，请稍后再次点「设为封面」。"
                return
            }
            if liveLibrary != nil {
                issue = "正在同步离线数据，请稍后再操作。"
                return
            }
            invalidate("正在更新图库权限，请稍后刷新。")
            return
        }
        let root = browser.root, load = browser.peopleLibrary()
        if source == .nas && (browser.singlePhoto || root.isEmpty) {
            invalidate("请先打开 NAS 照片来源，或切换至本机。")
            return
        }
        // Only an explicit switch to NAS or refresh can update the lightweight
        // inventory. Share the existing synchronization lock with task dispatch.
        let sync = refresh && source == .nas && browser.sharedCheckpoint == nil
        let resume = sync && browser.semanticTask != nil
        let flag = StopFlag()
        if sync {
            guard browser.resultSync == nil, browser.scanning == nil, !browser.macLoading,
                  !browser.clearingPoseCache, !browser.convertingPose,
                  browser.copying == nil, !browser.transfers.busy else {
                issue = "请等待图库更新或传输完成，再刷新 NAS 人物。"
                return
            }
            browser.sharedSync = flag
            browser.stopBackgroundAnalysis()
        }
        // Each received original restarts semantic indexing. That invalidates
        // the local cache, but not a directory query under the same grant.
        let access = browser.peopleAccessGeneration, singlePhoto = browser.singlePhoto
        let inventory = live?.checkpoint ?? browser.sharedCheckpoint
        let cursor = inventory?.cursor
        let generation = browser.analysisGeneration, correction = browser.db.identities.corrections.events.count
        // Keep the visible pages, but never send an old inventory grant.
        let current: PeopleCache.Entry?
        if refresh {
            current = nil
        } else if let remote = loaded?.directory as? NASPeople, !remote.usesInventory(inventory) {
            current = nil
        } else if live != nil && !(loaded?.directory is NASPeople) {
            current = nil
        } else {
            current = loaded ?? (source == .local && !refresh ? cache.cached(generation) : nil)
        }
        active = flag
        self.listing = listing && !sync
        progress = sync ? "正在核对 NAS 清单和授权…" : message
        issue = ""
        let crops = cache.portraits
        cache.queue.asyncAfter(deadline: .now() + delay) { [weak self, weak browser, make, source] in
            let result = Result { () throws -> (PeopleDirectory, PeoplePortraits, Value) in
                try flag.checkpoint()
                let service: PeopleDirectory, portraits: PeoplePortraits
                if let current {
                    (service, portraits) = current
                } else {
                    let library = try live ?? load()
                    service = try make(source, library, flag, sync)
                    if live != nil && !(service is NASPeople) { throw PeopleDirectoryError.changed }
                    portraits = PeoplePortraits(access: (service as? NASPeople)?.previewAccess ?? library.access, cache: crops,
                                                remote: (service as? NASPeople)?.portraitSource)
                }
                try flag.checkpoint()
                return try (service, portraits, work(service, flag))
            }
            let finish = { [weak self, weak browser] in
                guard let browser else { return }
                let unchanged = browser.peopleAccessGeneration == access && browser.root == root &&
                    browser.singlePhoto == singlePhoto && !browser.clearingAnalysis &&
                    browser.db.identities.corrections.events.count == correction
                if sync, browser.sharedSync === flag {
                    browser.sharedSync = nil
                    if resume, browser.root == root { browser.scheduleSemanticAnalysis() }
                }
                guard let self, self.active === flag else { return }
                let search = self.resolving === flag
                self.active = nil
                self.paging = false
                self.progress = ""
                defer { self.resumeDirectoryUpdate() }
                guard unchanged else {
                    if listing, self.retryInitialDirectory() { return }
                    self.invalidate()
                    return
                }
                let currentInventory = (pageRead ? self.liveLibrary?.checkpoint : nil) ?? browser.sharedCheckpoint
                if cursor != currentInventory?.cursor, !sync, listing || search || pageRead {
                    // The read used the old grant. Never replay a write.
                    self.request(message, listing: listing, directoryLimit: directoryLimit, pageRead: pageRead, recovering: recovering, work: work, then: then)
                    if search { self.resolving = self.active }
                    return
                }
                switch result {
                case let .success((service, portraits, response)):
                    self.loaded = (service, portraits)
                    if source == .local { self.cache.remember((service, portraits), for: generation) }
                    then(self, response)
                case .failure(let conflict as PeopleConflict):
                    self.issue = conflict.localizedDescription
                case .failure(PeopleDirectoryError.conflict) where self.mergeDraft != nil || self.managing:
                    self.issue = PeopleDirectoryError.conflict.localizedDescription
                case .failure(let error):
                    // The search strip, full directory, members and search
                    // submission all use the same paired inventory. A refusal
                    // requires a new cursor, not another call with the old one.
                    // Keep the displayed rows and draft. Never replay an edit.
                    if source == .nas, listing || pageRead || search, !sync,
                       browser.sharedCheckpoint?.protected == true, LibrarySettings().source == root,
                       error as? PeopleDirectoryError == .inventory {
                        self.retryInventoryRead(cursor, attempt: reconnectAttempt, message: message, search: search) { state in
                            state.request(message, listing: listing, refresh: true, directoryLimit: directoryLimit,
                                          pageRead: pageRead, recovering: recovering,
                                          reconnectAttempt: reconnectAttempt + 1, work: work, then: then)
                            if search { state.resolving = state.active }
                        }
                        return
                    }
                    // A server refusal precedes the edit. Recover with reads only.
                    if !recovering, self.managing, source == .nas, self.mergeDraft == nil,
                       browser.sharedCheckpoint != nil, pageRead || coverID != nil,
                       let reason = error as? PeopleDirectoryError, reason == .inventory || reason == .stale {
                        self.recoverManager(refreshInventory: reason == .inventory, coverID: coverID)
                        return
                    }
                    // Only retry directory reads, never writes or revocations.
                    // A local edit can invalidate the directory currently in use.
                    if pageRead, !self.managing, self.detail != nil, self.mergeDraft == nil,
                       source == .nas, error as? PeopleDirectoryError == .stale {
                        self.updateDirectory()
                        return
                    }
                    if let directoryLimit, self.version != nil, let reason = error as? PeopleDirectoryError,
                       reason == .stale || (reason == .changed && source == .local && self.pendingDirectoryCount != nil) {
                        self.updateDirectory(minimumCount: directoryLimit)
                        return
                    }
                    if listing, let reason = error as? PeopleDirectoryError,
                       reason == .changed || reason == .inventory, self.retryInitialDirectory() { return }
                    // Falling back is safe for a new listing only. Never reinterpret
                    // an existing NAS selection or replay a write against local groups.
                    let offline: Bool
                    switch error {
                    case DeviceFailure.connection, DeviceFailure.localNetworkDenied, SharedResultFailure.offline:
                        offline = true
                    default: offline = false
                    }
                    // Only retry read-only pages. A disconnect must not clear the
                    // wall, change sources or replay a cover/merge operation.
                    if self.managing, source == .nas, pageRead, !recovering, coverID == nil,
                       case DeviceFailure.connection = error {
                        let wait = [1, 2, 4, 8, 15][min(reconnectAttempt, 4)]
                        let retry = DispatchWorkItem { [weak self] in
                            guard let self, self.reconnect != nil, self.active == nil else { return }
                            self.request(message, listing: listing, refresh: refresh, directoryLimit: directoryLimit,
                                         pageRead: true, reconnectAttempt: reconnectAttempt + 1, work: work, then: then)
                        }
                        self.reconnect = retry
                        self.issue = "NAS 连接中断，正在自动重连…"
                        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(wait), execute: retry)
                        return
                    }
                    if offline, live == nil, self.source == .nas, listing, self.version == nil,
                       self.selection.groups.isEmpty, browser.peopleFilter == nil {
                        self.source = .local
                        self.notice = "人物服务暂不可用，显示本机人脸"
                        self.list()
                    } else { self.invalidate(error.localizedDescription) }
                }
            }
            DispatchQueue.main.async { [weak self, weak browser] in
                if !sync, browser?.checkingPeopleInventory == true, let self, self.active === flag,
                   !pageRead || self.liveLibrary == nil {
                    // Do not publish (or repeat) a read until the check completes.
                    self.afterInventory = finish
                } else { finish() }
            }
        }
    }

    // Hold only the selection identity across a rejected inventory. A fresh
    // grant and matching membership are mandatory before showing it again.
    private func recoverManager(refreshInventory: Bool, coverID: String?) {
        guard let browser else { return }
        let groupID = detail?.id, focus = coverID ?? focusedFace
        let prefix = groups.count, through = members.count
        let grid = photoGrid, q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let recent = cache.wall, ignored = showingIgnored
        reset()
        issue = ""
        let resume = { [weak self] in
            guard let self else { return }
            self.request("正在更新人物…", refresh: true, pageRead: true, recovering: true) { directory, flag in
                guard let nas = directory as? NASPeople else { throw PeopleDirectoryError.changed }
                var rows = [PeopleGroup](), faces = [PeopleFace]()
                var version: String?, total = 0
                repeat {
                    let page: PeopleDirectoryPage<PeopleGroup>
                    if ignored {
                        page = try nas.ignored(q: q, offset: rows.count, limit: 48, version: version, flag: flag)
                    } else if q.isEmpty {
                        page = try nas.wall(recent, offset: rows.count, version: version, flag: flag)
                    } else {
                        page = try nas.list(q: q, offset: rows.count, limit: 48, version: version, flag: flag)
                    }
                    version = page.version
                    total = page.total
                    rows += page.rows
                } while rows.count < min(total, prefix)
                guard let version else { throw PeopleDirectoryError.changed }
                for i in rows.indices { rows[i].number = i + 1 }
                let group = rows.first { $0.id == groupID }
                if let group {
                    repeat {
                        let page = try nas.members(group: group.id, offset: faces.count, limit: 80, version: version, flag: flag)
                        guard page.total == group.count else { throw PeopleDirectoryError.stale }
                        faces += page.rows
                    } while faces.count < min(group.count, through)
                }
                return (version, total, rows, group, faces)
            } then: { state, result in
                let (version, total, rows, group, faces) = result
                state.version = version
                state.total = total
                state.groups = rows
                if let group {
                    state.candidateName = group.profile.flatMap { id in
                        state.profiles().first { $0.id == id }?.profile?.cn
                    } ?? ""
                    state.detail = group
                    state.photoGrid = grid
                    state.memberTotal = group.count
                    state.focusedFace = focus
                    state.members = faces
                }
                if let coverID, group?.cover.id != coverID {
                    state.issue = state.focusedFace == coverID && group != nil
                        ? "封面未保存，已更新列表，请再次点「设为封面」。"
                        : "封面未保存，原照片已不可用，请重新选择。"
                }
            }
        }
        guard refreshInventory else { resume(); return }
        // A normal refresh alone would just resend the same rejected cursor.
        let request = StopFlag()
        active = request
        listing = false
        progress = "正在更新 NAS 照片清单…"
        refreshRejectedInventory(request, cursor: browser.sharedCheckpoint?.cursor, resume: resume)
    }

    // Back off during continuous uploads. Navigation, a new query or a
    // permission change cancels this specific read, including delayed retries.
    private func retryInventoryRead(_ cursor: String?, attempt: Int, message: String = "", search: Bool = false,
                                    resume: @escaping (PeopleSession) -> Void) {
        let pending = StopFlag()
        active = pending
        if search { resolving = pending }
        paging = !managing && !search && !groups.isEmpty
        if !paging { progress = message }
        let delay = [0.0, 0.25, 0.5, 1, 2, 5][min(attempt, 5)]
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.refreshRejectedInventory(pending, cursor: cursor) { [weak self] in
                guard let self, self.active === pending else { return }
                self.active = nil
                self.paging = false
                self.progress = ""
                resume(self)
            }
        }
    }

    // An in-flight rating-only poll can finish without updating the rejected
    // cursor. In that case request a protected inventory pass before reloading.
    private func refreshRejectedInventory(_ request: StopFlag, cursor: String?, attempt: Int = 0,
                                          resume: @escaping () -> Void) {
        guard active === request, !request.value, let browser else { return }
        guard browser.sharedCheckpoint?.revoked != true, !browser.clearingAnalysis, !browser.singlePhoto,
              source == .nas, browser.sharedCheckpoint != nil, LibrarySettings().source == browser.root
        else { invalidate(); return }
        if !browser.checkingPeopleInventory && browser.sharedCheckpoint?.cursor != cursor {
            resume()
            return
        }
        let retry = { [weak self] in
            self?.refreshRejectedInventory(request, cursor: cursor, attempt: attempt + 1, resume: resume)
        }
        if browser.checkingPeopleInventory || browser.checkingProtection {
            afterInventory = { retry() }
            return
        }
        browser.pollPairedLibrary(forPeople: true)
        if browser.checkingPeopleInventory || browser.checkingProtection {
            afterInventory = resume
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + min(5, 0.5 + Double(attempt) * 0.25)) { retry() }
        }
    }

    // Startup can publish a new inventory between capturing the browser
    // snapshot and opening the directory. Discard that snapshot and build
    // one new, independently authorized first page. Never replay a selection.
    private func retryInitialDirectory() -> Bool {
        guard !retriedInitialList, fromSearch, source == .nas, query.isEmpty,
              version == nil, selection.groups.isEmpty, pendingSubmission == nil,
              let browser, browser.peopleFilter == nil, !browser.clearingAnalysis,
              browser.sharedCheckpoint?.protected == true, browser.sharedCheckpoint?.revoked != true else { return false }
        retriedInitialList = true
        reset()
        list(delay: 0.4)
        return true
    }

    private func reset(keepWall: Bool = false) {
        pendingDirectoryCount = nil
        pendingSubmission = nil
        waitingForInventory = false
        cancel()
        version = nil
        history = nil
        resetTargets()
        refreshWall = false
        if !keepWall { loaded = nil; groups = []; total = 0; localChecks = [:] }
        detail = nil
        members = []
        memberTotal = 0
        clearFaces()
        mergeDraft = nil
        notice = ""
        keeperID = nil
        if !managing && !selection.groups.isEmpty { blocked = true }
        if !fromSearch { selection = PeopleSelection() }
    }

    func invalidate(_ reason: String = "人物分组或授权已变化，请刷新后重新选择。") {
        if source == .local { cache.clear() }
        reset()
        issue = reason
        if browser?.peopleFilter?.source == source { browser?.invalidatePeople() }
    }

    func accessChanged() {
        guard let browser, started, !browser.clearingAnalysis, browser.sharedCheckpoint?.revoked != true,
              detail == nil, mergeDraft == nil, !locked || active === resolving,
              browser.checkingPeopleInventory || (automaticSource && (source == .local || fromSearch) &&
                  browser.sharedCheckpoint?.protected == true && selection.groups.isEmpty) else {
            invalidate()
            return
        }
        // Suspend only catalogue reads. No edits or previous results survive
        // the change. A draft must revalidate its references before submission.
        let submission = pendingSubmission
        reset()
        if fromSearch { pendingSubmission = submission }
        waitingForInventory = true
        issue = ""
        progress = "正在核对共享图库，完成后自动加载…"
        if browser.sharedSync == nil {
            // showSharedInventory publishes the checkpoint before the photos.
            DispatchQueue.main.async { [weak self] in self?.resumeAfterSync() }
        }
    }

    func resumeAfterSync() {
        guard let browser, !browser.checkingPeopleInventory || (liveLibrary != nil && resolving == nil) else { return }
        if let action = afterInventory {
            afterInventory = nil
            action()
            return
        }
        guard waitingForInventory else {
            resumeDirectoryUpdate()
            if !busy, let done = pendingSubmission { resolve(done) }
            return
        }
        waitingForInventory = false
        guard browser.sharedCheckpoint?.revoked != true else { invalidate(); return }
        if automaticSource, browser.sharedCheckpoint != nil, selection.groups.isEmpty { source = .nas }
        list()
    }

    func reload() {
        let next: PeopleSource = browser?.sharedCheckpoint != nil && browser?.peopleFilter == nil ? .nas : source
        let keep = (managing || fromSearch) && next == source && detail == nil
        reset(keepWall: keep)
        source = next
        list(refresh: true, keepWall: keep)
    }

    func choose(_ value: PeopleSource) {
        guard source != value else { return }
        automaticSource = false
        reset()
        selection = PeopleSelection()
        source = value
        resetting = true
        query = ""
        resetting = false
        list(refresh: true)
    }

    private func list(offset: Int = 0, delay: TimeInterval = 0, refresh: Bool = false, keepWall: Bool = false) {
        if browser?.checkingPeopleInventory == true && liveLibrary == nil {
            if !started || loaded == nil && version == nil { accessChanged() }
            else {
                cancel()
                progress = "正在核对共享图库，完成后自动加载…"
                afterInventory = { [weak self] in self?.list(offset: offset, refresh: refresh, keepWall: keepWall) }
            }
            return
        }
        if offset == 0 && !keepWall { groups = []; total = 0 }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = source == .nas ? "正在读取 NAS 人物…" : "正在整理本机人脸…"
        let recheck = blocked && fromSearch && source == .nas && !selection.groups.isEmpty
        let recent = managing && !showingIgnored && q.isEmpty ? cache.wall : nil
        request(message, listing: true, delay: delay, refresh: refresh,
                directoryLimit: managing || showingIgnored ? nil : offset + 48, pageRead: true) { [version, showingIgnored, selection] directory, flag in
            let page: PeopleDirectoryPage<PeopleGroup>
            if let recent, let nas = directory as? NASPeople {
                page = try nas.wall(recent, offset: offset, version: version, flag: flag)
            } else if showingIgnored {
                page = try directory.ignored(q: q, offset: offset, limit: 48, version: version, flag: flag)
            } else {
                page = try directory.list(q: q, offset: offset, limit: 48, version: recheck ? nil : version, flag: flag)
            }
            let references = recheck ? try directory.currentGroups(selection.groups, version: page.version, flag: flag, refreshing: true) : nil
            return (page, references)
        } then: { state, result in
            let (page, references) = result
            if let references {
                if references.map(\.id) == state.selection.groups.map(\.id) {
                    state.selection.groups = references
                    state.blocked = false
                } else { state.issue = "所选人物已合并，请重新选择。" }
            } else if let version = state.version, version != page.version {
                state.invalidate()
                return
            } else if state.blocked, let saved = state.browser?.peopleFilter, saved.source == state.source,
               saved.matches != nil, saved.version == page.version {
                state.selection = saved.selection
                state.blocked = false
            }
            if offset == 0 {
                state.localChecks = (state.loaded?.directory as? LocalPeople)?.unresolved ?? [:]
            }
            if state.blocked, let issue = state.browser?.peopleFilter?.issue {
                state.issue = issue
            }
            state.version = page.version
            state.retriedInitialList = false
            state.total = page.total
            let rows = page.rows.enumerated().map { index, item in
                var row = item
                row.number = offset + index + 1
                return row
            }
            if offset == 0 { state.groups = rows } else { state.groups += rows }
            if let done = state.pendingSubmission {
                state.pendingSubmission = nil
                if !state.blocked { state.resolve(done) }
            }
        }
    }

    func nextPage() {
        guard active == nil, afterInventory == nil else { return }
        if browser?.checkingPeopleInventory == true && liveLibrary == nil {
            progress = "正在核对共享图库，完成后自动加载…"
            afterInventory = { [weak self] in
                self?.progress = ""
                self?.nextPage()
            }
            return
        }
        more()
        if active != nil {
            paging = true
            progress = ""
        }
    }

    func more() {
        guard active == nil else { return }
        if let draft = mergeDraft {
            if draft.groups.count < draft.total { mergePage(offset: draft.groups.count) }
        } else if let detail, members.count < memberTotal { open(detail, offset: members.count) }
        else if detail == nil, groups.count < total { list(offset: groups.count) }
    }

    func beginMerge(_ target: PeopleGroup? = nil, including selected: [PeopleGroup] = []) {
        guard !busy, version != nil else { return }
        if paging || afterInventory != nil { cancel() }
        issue = ""
        notice = ""
        mergeDraft = MergeDraft(target: target, selected: selected)
        if target == nil && query.isEmpty {
            mergeDraft?.groups = groups
            mergeDraft?.total = total
        } else { mergePage() }
    }

    func chooseKeeper(_ group: PeopleGroup) {
        guard let draft = mergeDraft, draft.target == nil, draft.groups.contains(where: { $0.id == group.id }) else { return }
        beginMerge(group)
    }

    func cancelMerge() {
        guard mergeDraft != nil, !locked else { return }
        cancel()
        mergeDraft = nil
        issue = ""
        if refreshWall && detail == nil { refreshWall = false; list() }
    }

    private func mergePage(offset: Int = 0, delay: TimeInterval = 0) {
        guard let version, let draft = mergeDraft else { return }
        if offset == 0 { mergeDraft?.groups = []; mergeDraft?.total = 0 }
        let q = draft.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.isEmpty || PhotoCollection.validText(q, limit: 48) else {
            cancel()
            issue = "请填写 48 字以内的组名。"
            return
        }
        let target = draft.target?.id
        request(target == nil ? "正在读取人物…" : "正在按相似度排序…", listing: true, delay: delay, pageRead: true) { directory, flag in
            if let target {
                return try directory.similar(group: target, q: q, offset: offset, limit: 48, version: version, flag: flag)
            }
            return try directory.list(q: q, offset: offset, limit: 48, version: version, flag: flag)
        } then: { state, page in
            guard var current = state.mergeDraft, current.target?.id == target, page.version == version,
                  current.groups.count == offset, offset == 0 || current.total == page.total,
                  Set(current.groups.map(\.id)).isDisjoint(with: page.rows.map(\.id)) else {
                state.invalidate()
                return
            }
            current.total = page.total
            for var row in page.rows {
                row.number = current.groups.count + 1
                current.groups.append(row)
            }
            state.mergeDraft = current
        }
    }

    func toggleMerge(_ group: PeopleGroup) {
        guard !busy, var draft = mergeDraft, let target = draft.target, target.id != group.id else { return }
        if let index = draft.selected.firstIndex(where: { $0.id == group.id }) {
            draft.selected.remove(at: index)
        } else {
            guard draft.groups.contains(where: { $0.id == group.id }) else { return }
            guard draft.selected.count < 11 else { issue = "含保留组在内，一次最多合并 12 组。"; return }
            draft.selected.append(group)
        }
        mergeDraft = draft
        issue = ""
    }

    func toggle(_ group: PeopleGroup) {
        guard !busy else { return }
        cancelSearch()
        if let position = selection.groups.firstIndex(where: { $0.id == group.id }) {
            if fromSearch && selection.excluded.insert(group.id).inserted {
                checkSelection()
                return
            }
            selection.excluded.remove(group.id)
            selection.groups.remove(at: position)
            if selection.groups.isEmpty { selection.mode = .all }
            if keeperID == group.id { keeperID = nil }
        } else {
            guard selection.groups.count < 12 else { issue = "一次最多选择 12 组人脸。"; return }
            selection.groups.append(group)
        }
        checkSelection()
    }

    func removeFromSelection(_ id: String) {
        cancelSearch()
        if keeperID == id { keeperID = nil }
        selection.excluded.remove(id)
        selection.groups.removeAll { $0.id == id }
        checkSelection()
        if selection.groups.isEmpty { clearSelection() }
    }

    func clearSelection() {
        cancelSearch()
        keeperID = nil
        selection = PeopleSelection()
        unresolved.removeAll()
        blocked = false
        if !groups.isEmpty { issue = "" }
    }

    var fromSearch: Bool { browser?.searchSession?.people === self }
    func returnToSearch() { browser?.closeWorkspace() }
    func manage() { browser?.showPeopleDirectory() }
    func samples() { browser?.showFaces() }
    func models() { browser?.showModels() }
    func tasks() { browser?.toggleTasks() }
    func annotate(_ face: PeopleFace) {
        guard let shot = face.shot else { return }
        browser?.showPeople(shot, initialBox: face.box)
    }

    func viewPhotos(_ group: PeopleGroup? = nil) {
        guard !busy, let browser else { return }
        if let group { selection = PeopleSelection(groups: [group]); blocked = false }
        guard !selection.groups.isEmpty else { return }
        if let search = browser.searchSession, search.people === self {
            browser.closeWorkspace()
            search.parse(applyNow: true)
        } else {
            resolve { [weak self] result in
                guard let self, let result, self.browser?.workspace?.tool === self else { return }
                self.browser?.showPeopleMatches(result)
            }
        }
    }

    func open(_ group: PeopleGroup, offset: Int = 0, replacingCover: Bool = false) {
        guard let version else { return }
        if offset == 0 {
            detail = group
            photoGrid = true
            members = []
            memberTotal = group.count
            clearFaces()
            candidateName = group.profile.flatMap { id in
                profiles().first { $0.id == id }?.profile?.cn
            } ?? ""
        }
        request("正在读取人脸…", pageRead: true) { directory, flag in
            try directory.members(group: group.id, offset: offset, limit: directory is NASPeople ? 80 : 48, version: version, flag: flag)
        } then: { state, page in
            guard page.version == version else { state.invalidate(); return }
            state.memberTotal = page.total
            state.members += page.rows
            if replacingCover, let first = state.members.first { state.detail?.cover = first }
        }
    }

    func back() {
        cancel()
        detail = nil
        members = []
        clearFaces()
        resetTargets()
        if refreshWall {
            refreshWall = false
            list()
        }
    }

    private func resetTargets() {
        targets = []
        targetOffset = 0
        targetTotal = 0
        targetQuery = ""
    }

    func findTargets(_ text: String, more: Bool = false) {
        guard !locked, let group = detail, let version else { return }
        if !more { resetTargets(); targetQuery = text }
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.isEmpty || PhotoCollection.validText(q, limit: 48) else {
            cancel()
            issue = "请填写 48 字以内的组名。"
            return
        }
        request("正在查找目标组…", listing: true, delay: more || q.isEmpty ? 0 : 0.18) { [targetOffset] directory, flag in
            try directory.targets(from: group.id, q: q, offset: targetOffset, limit: 48, version: version, flag: flag)
        } then: { state, page in
            guard page.version == version else { state.invalidate(); return }
            state.targetTotal = page.total
            state.targetOffset += page.rows.count
            state.targets += page.rows.filter { $0.id != group.id }
        }
    }

    func moveBlock(_ target: PeopleGroup) -> String? {
        if members.contains(where: { checked.contains($0.id) &&
            ($0.frame == target.cover.frame || target.frames.contains($0.frame)) }) {
            return "目标组已有同框的另一张人脸"
        }
        if let detail, target.denied.contains(detail.id) || detail.denied.contains(target.id) {
            return "已标记为不同的人"
        }
        return nil
    }

    private func resumeDirectoryUpdate() {
        if let count = pendingDirectoryCount, !busy { updateDirectory(minimumCount: count) }
    }

    // Fetch a consistent prefix off the main thread. A background read must
    // not disable the search field, announce loading, or publish partial pages.
    func updateDirectory(remote: String? = nil, minimumCount: Int = 48, attempt: Int = 0) {
        guard let browser, !managing, started, remote == nil || (source == .nas && remote != version),
              !browser.clearingAnalysis else { return }
        let count = max(minimumCount, groups.count, pendingDirectoryCount ?? 0)
        if active != nil || browser.checkingPeopleInventory {
            pendingDirectoryCount = count
            return
        }
        pendingDirectoryCount = nil
        guard let version, updating == nil || remote == nil || updatingVersion != remote else { return }
        let flag = StopFlag(), load = browser.peopleLibrary(), access = browser.peopleAccessGeneration
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cursor = browser.sharedCheckpoint?.cursor
        updating?.stop()
        updating = flag
        updatingVersion = remote
        let detailID = detail?.id, through = members.count + 1
        let submitted = browser.peopleFilter.flatMap { $0.source == source && $0.matches != nil ? $0 : nil }
        cache.queue.async { [weak self, make, source, selection] in
            let result = Result { () throws -> (PeopleDirectory, PeopleDirectoryPage<PeopleGroup>, [String: PeopleGroup], PeopleFilter?, [PeopleFace]?) in
                try flag.checkpoint()
                let library = try load()
                let directory = try make(source, library, flag, false)
                var rows = [PeopleGroup]()
                var pageVersion: String?
                while true {
                    let page = try directory.list(q: q, offset: rows.count, limit: 48, version: pageVersion, flag: flag)
                    pageVersion = page.version
                    for var group in page.rows {
                        group.number = rows.count + 1
                        rows.append(group)
                    }
                    if rows.count >= min(page.total, count) || page.rows.isEmpty {
                        let prior = selection.groups + (submitted?.selection.groups ?? [])
                        let groupsByPriorID = try directory.groupsByPriorID(prior, rows: rows, version: page.version, flag: flag)
                        let filter = submitted?.version == page.version ? nil :
                            try submitted?.updating(groupsByPriorID, in: directory, version: page.version, photos: library.photos, flag: flag)
                        // The server's directory version also includes the
                        // inventory. Never append a new member page to old rows.
                        var faces: [PeopleFace]?
                        if source == .nas, page.version != version, let detailID, let group = groupsByPriorID[detailID] {
                            var prefix = [PeopleFace]()
                            repeat {
                                let part = try directory.members(group: group.id, offset: prefix.count, limit: 80,
                                                                 version: page.version, flag: flag)
                                guard part.total == group.count, !part.rows.isEmpty else { throw PeopleDirectoryError.stale }
                                prefix += part.rows
                            } while prefix.count < min(through, group.count)
                            faces = prefix
                        }
                        return (directory, PeopleDirectoryPage(version: page.version, total: page.total, rows: rows), groupsByPriorID, filter, faces)
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self, self.updating === flag else { return }
                self.updating = nil
                guard let browser = self.browser, browser.peopleAccessGeneration == access,
                      self.version == version, !browser.clearingAnalysis else { return }
                if browser.checkingPeopleInventory || browser.sharedCheckpoint?.cursor != cursor {
                    self.updateDirectory(remote: remote, minimumCount: count)
                    return
                }
                if case .failure(PeopleDirectoryError.changed) = result { self.invalidate(); return }
                if case .failure(PeopleDirectoryError.inventory) = result, source == .nas,
                   browser.sharedCheckpoint?.protected == true, LibrarySettings().source == browser.root {
                    self.retryInventoryRead(cursor, attempt: attempt) { state in
                        state.updateDirectory(remote: remote, minimumCount: count, attempt: attempt + 1)
                    }
                    return
                }
                guard case let .success((directory, page, groupsByPriorID, filter, faces)) = result else { return }
                // A newly checked row may have left the query while the
                // response was in flight. Resolve it before publishing.
                let requested = Set(selection.groups.map(\.id))
                if self.selection.groups.contains(where: { !requested.contains($0.id) && groupsByPriorID[$0.id] == nil }) {
                    self.updateDirectory(remote: remote, minimumCount: count)
                    return
                }
                self.version = page.version
                if let nas = directory as? NASPeople {
                    self.loaded = (nas, PeoplePortraits(access: nas.previewAccess, cache: self.cache.portraits,
                                                        remote: nas.portraitSource))
                } else { self.loaded?.directory = directory }
                if source == .nas, page.version != version, let detailID, self.detail?.id == detailID {
                    if let group = groupsByPriorID[detailID], let faces {
                        self.detail = group
                        self.memberTotal = group.count
                        self.members = faces
                        self.checked.formIntersection(faces.map(\.id))
                    } else { self.back() }
                }
                self.unresolved = Set(self.selection.groups.map(\.id)).subtracting(groupsByPriorID.keys)
                let next = self.selection.following(self.selection.groups.map { groupsByPriorID[$0.id] ?? $0 })
                if let issue = next.issue {
                    self.blocked = true
                    self.issue = issue
                } else {
                    if !self.selection.groups.elementsEqual(next.selection.groups, by: PeopleGroup.sameOption) {
                        self.selection = next.selection
                    }
                    if !self.unresolved.isEmpty || self.blocked { self.checkSelection() }
                }
                if let submitted, let filter, let old = browser.peopleFilter,
                   old.version == submitted.version, old.source == submitted.source, old.matches != nil,
                   old.selection.mode == submitted.selection.mode, old.selection.excluded == submitted.selection.excluded,
                   old.selection.groups.map(\.id) == submitted.selection.groups.map(\.id) {
                    browser.peopleFilter = filter
                    if filter.matches?.cacheIDs != old.matches?.cacheIDs {
                        browser.rebuild(browser.current?.id, at: browser.index, preserveView: true)
                    } else if old.title != filter.title || old.detail != filter.detail {
                        browser.updateInspector()
                        browser.needsDisplay = true
                    }
                }
                if page.total != self.total { self.total = page.total }
                if !self.groups.elementsEqual(page.rows, by: PeopleGroup.sameOption) { self.groups = page.rows }
                if let done = self.pendingSubmission { self.resolve(done) }
            }
        }
    }

    func followUpdate(from old: PeopleFilter, to updated: PeopleFilter) {
        guard fromSearch, source == old.source, !locked else { return }
        if selection.groups.map(\.id) == old.selection.groups.map(\.id),
           selection.excluded == old.selection.excluded, selection.mode == old.selection.mode {
            selection = updated.selection
            issue = updated.issue ?? ""
            blocked = updated.issue != nil
        }
        if started, version != nil {
            if version != updated.version { updateDirectory() }
        } else { version = updated.version }
    }

    func cancelSearch() {
        pendingSubmission = nil
        if let resolving, active === resolving {
            cancel()
            resumeDirectoryUpdate()
        }
    }

    func resolve(_ done: @escaping (PeopleFilter?) -> Void) {
        cancelSearch()
        if !selection.groups.isEmpty, (browser?.checkingPeopleInventory == true && liveLibrary == nil) ||
            waitingForInventory || (fromSearch && busy && listing) {
            pendingSubmission = done
            return
        }
        guard !blocked else {
            if issue.isEmpty { issue = "请重新选择人物或清除人物筛选。" }
            return
        }
        if selection.groups.isEmpty { done(nil); return }
        guard let version, !busy else { return }
        let selection = selection, source = source
        let photos = selection.included.isEmpty ? browser?.combined.photos ?? [] : []
        request("正在查找照片…", pageRead: liveLibrary != nil) { directory, flag in
            do {
                return try selection.resolve(in: directory, version: version, source: source, photos: photos, flag: flag)
            } catch PeopleDirectoryError.stale {
                // A group review can advance the directory while the search
                // editor is open. Revalidate every reference under one new
                // version, discarding all partial results from the first read.
                let page = try directory.list(q: "", offset: 0, limit: 1, version: nil, flag: flag)
                return try selection.resolve(in: directory, version: page.version, source: source,
                                             photos: photos, flag: flag, refreshing: true)
            }
        } then: { state, filter in
            state.pendingSubmission = nil
            if state.version != filter.version {
                state.version = filter.version
                state.updateDirectory()
            }
            state.selection = filter.selection
            if let issue = filter.issue {
                state.issue = issue
                state.blocked = true
                return
            }
            if let matches = filter.matches, matches.total > 0, matches.represented == 0 {
                state.issue = "匹配 \(matches.total) 张，但当前图库没有已核验的对应照片。请载入原片或同步共享图库。"
                return
            }
            done(filter)
        }
        resolving = active
        if fromSearch, active != nil { pendingSubmission = done }
    }

    func check(_ face: PeopleFace, extending: Bool = false) {
        guard !busy, let end = members.firstIndex(where: { $0.id == face.id }) else { return }
        if extending, let start = members.firstIndex(where: { $0.id == anchor }) {
            checked.formUnion(members[min(start, end)...max(start, end)].map(\.id))
        } else {
            anchor = face.id
            if !checked.insert(face.id).inserted { checked.remove(face.id) }
        }
        issue = ""
        notice = ""
    }

    func clearFaces() {
        anchor = nil
        checked = []
    }

    func invertFaces() {
        guard !busy, let group = detail, let version else { return }
        anchor = nil
        if members.count == memberTotal {
            checked = Set(members.map(\.id)).subtracting(checked)
            return
        }
        // Invert the complete group, even before a user has scrolled to the end.
        request("正在读取其余人脸…", pageRead: true) { [members, memberTotal] directory, flag in
            var all = members
            while all.count < memberTotal {
                let page = try directory.members(group: group.id, offset: all.count, limit: 80, version: version, flag: flag)
                guard page.version == version, page.total == memberTotal, !page.rows.isEmpty else {
                    throw PeopleDirectoryError.changed
                }
                all += page.rows
            }
            return all
        } then: { state, all in
            state.members = all
            state.invertFaces()
        }
    }

    private func edit(_ change: PeopleChange, message: String,
                      saved: @escaping (PeopleSession, String) -> Void) {
        guard let version, !busy else { return }
        notice = ""
        let coverID: String?
        if case let .cover(_, member) = change { coverID = member } else { coverID = nil }
        request("正在保存…", coverID: coverID) { directory, flag in
            try directory.change(change, version: version, flag: flag)
        } then: { state, update in
            state.version = update.version
            state.checked = []
            state.notice = message
            if state.managing, state.browser?.sharedCheckpoint != nil { state.browser?.scheduleRatingCheck() }
            saved(state, update.group)
            if state.managing, let browser = state.browser {
                // A label or cover was already applied by replace(). Other
                // management edits can also change the committed matches.
                if let draft = browser.searchSession?.people, draft.source == state.source {
                    draft.updateDirectory()
                }
                switch change {
                case .rename, .cover: break
                default: browser.refreshFaceResults()
                }
            }
        }
    }

    private func replace(_ old: String, with group: PeopleGroup) {
        if let index = groups.firstIndex(where: { $0.id == old }) { groups[index] = group }
        if let index = selection.groups.firstIndex(where: { $0.id == old }) { selection.groups[index] = group }
        if detail?.id == old { detail = group }
        // Cover and label changes do not affect the qualifying photos.
        if let browser, let previous = browser.peopleFilter, previous.source == source,
           previous.matches != nil, let version {
            var retained = previous.selection
            if let row = retained.groups.firstIndex(where: { $0.id == old }) { retained.groups[row] = group }
            browser.peopleFilter = PeopleFilter(source: source, version: version,
                                                selection: retained, matches: previous.matches)
            browser.updateInspector()
        }
    }

    func rename(_ group: PeopleGroup, _ name: String) {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value != group.name else { return }
        guard (1...48).contains(value.unicodeScalars.count) else { issue = "请填写 1 到 48 字的组名。"; return }
        edit(.rename(group: group.id, name: value), message: "已更改组名") { state, id in
            var updated = group
            updated.id = id
            updated.name = value
            state.replace(group.id, with: updated)
            if !state.query.isEmpty {
                if state.detail == nil { state.list() } else { state.refreshWall = true }
            }
        }
    }

    func cover(_ face: PeopleFace) {
        guard let group = detail, face.id != group.cover.id else { return }
        edit(.cover(group: group.id, member: face.id), message: "已设为封面") { state, id in
            var updated = group
            updated.id = id
            updated.cover = face
            state.replace(group.id, with: updated)
            Task { @MainActor [weak state] in _ = await state?.portrait(face) }
        }
    }

    func move(to target: PeopleGroup) {
        guard targets.contains(where: { $0.id == target.id }), moveBlock(target) == nil else { return }
        separate(into: .existing(target.id), message: "已迁移 \(checked.count) 张到「\(target.title)」")
    }

    func split(name: String = "") {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty || PhotoCollection.validText(text, limit: 48) else {
            issue = "请填写 48 字以内的组名。"
            return
        }
        separate(into: .new(name: text), message: "已拆出 \(checked.count) 张人脸")
    }

    private func separate(into target: PeopleDestination, message: String) {
        guard let group = detail, canSeparate else { return }
        let moving = checked
        let selected = members.filter { moving.contains($0.id) }.map(\.id)
        edit(.split(group: group.id, members: selected, destination: target), message: message) { state, _ in
            state.clearFaces()
            state.resetTargets()
            state.members.removeAll { moving.contains($0.id) }
            state.memberTotal -= moving.count
            state.refreshWall = true
            state.clearSelection()
            var current = group
            current.count = state.memberTotal
            if moving.contains(group.cover.id), let first = state.members.first { current.cover = first }
            state.detail = current
            if state.members.isEmpty {
                // All loaded members moved, but the original group still has another page.
                state.open(current, replacingCover: moving.contains(group.cover.id))
            }
        }
    }

    func merge() {
        if managing, let reason = mergeBlock { issue = reason; return }
        if let draft = mergeDraft { performMerge(draft) }
    }

    private func performMerge(_ draft: MergeDraft) {
        guard let version, let target = draft.target, (1...11).contains(draft.selected.count) else { return }
        let ids = [target.id] + draft.selected.map(\.id)
        let affected = Set(ids)
        guard affected.count == ids.count else { return }
        edit(.merge(groups: ids), message: "已将 \(ids.count) 组合并到「\(target.title)」") { state, _ in
            state.mergeDraft = nil
            if state.managing {
                state.afterRegrouping()
                return
            }
            // A NAS merge returns the latest member horizon. New arrivals
            // can change counts and matches even outside the merged groups.
            if state.source == .nas, let updated = state.version,
               version.prefix(while: { $0 != "." }) != updated.prefix(while: { $0 != "." }) {
                state.afterRegrouping()
                return
            }
            state.back()
            let count = draft.selected.reduce(target.count) { $0 + $1.count }
            let kept = PeopleGroup(id: target.id, name: target.name, count: count, cover: target.cover, number: target.number)
            // Keep the search draft. A previously applied filter involving
            // these faces needs an explicit search before results can widen.
            var seen = Set<String>()
            state.selection.groups = state.selection.groups.map { affected.contains($0.id) ? kept : $0 }
                .filter { seen.insert($0.id).inserted }
            if let browser = state.browser, let old = browser.peopleFilter, old.source == state.source {
                if old.version == version, affected.isDisjoint(with: old.selection.groups.map(\.id)), let updated = state.version {
                    browser.peopleFilter = PeopleFilter(source: old.source, version: updated,
                                                        selection: old.selection, matches: old.matches)
                } else {
                    browser.invalidatePeople()
                    state.blocked = state.selection.groups.isEmpty
                }
            }
            if state.query.isEmpty { state.list() } else { state.query = "" }
        }
    }

    private func afterRegrouping() {
        refreshWall = false
        back()
        if !managing, browser?.peopleFilter?.source == source { browser?.invalidatePeople() }
        selection = PeopleSelection()
        keeperID = nil
        blocked = !managing && browser?.peopleFilter != nil
        if query.isEmpty { list(keepWall: managing) } else { query = "" }
    }
}
#endif
