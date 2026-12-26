import AppKit

// Persisted IDs are shared with deploy/views.py and the Web picker.
// Never recycle an ID or derive one from the current display order.
enum Filter: Int, CaseIterable, Codable {
    case all = 0, unrated = 1, rated = 2, three = 3, four = 4, five = 5, pairs = 6
    case done = 7, catalogued = 8, lrZero = 9, unmanaged = 10
    case pendingBackup = 11, backedUp = 12, archived = 13, backupConflict = 14, unchecked = 15
    case ratingConflict = 16
    var title: String {
        [
            "全部照片", "未评分", "已评分", "3 星及以上", "4 星及以上", "5 星", "RAW + JPG", "已拷到 Mac", "已导入 LrC", "LrC 0 星",
            "未导入 LrC", "待备份", "已备份", "已归档", "备份冲突", "尚未核验", "评分冲突",
        ][rawValue]
    }
    var usesBackupState: Bool { [.pendingBackup, .backedUp, .archived, .backupConflict, .unchecked].contains(self) }
    var requiresCatalog: Bool { [.catalogued, .unmanaged, .lrZero].contains(self) }
    var usesRating: Bool {
        [.unrated, .rated, .three, .four, .five, .lrZero].contains(self)
    }
    func accepts(_ s: Shot, _ db: Ratings) -> Bool {
        accepts(s, RatingSnapshot(db))
    }
    func accepts(_ s: Shot, _ db: RatingSnapshot) -> Bool {
        let v = usesRating ? db.knownStars(s) : nil
        switch self {
        case .pendingBackup, .backedUp, .archived, .backupConflict, .unchecked: return (db.backupState[s.id] ?? .unchecked) == self
        case .all: return true
        case .ratingConflict: return db.rating(s).conflict != nil
        case .unrated: return v == 0
        case .rated: return (v ?? 0) > 0
        case .three: return (v ?? 0) >= 3
        case .four: return (v ?? 0) >= 4
        case .five: return v == 5
        case .pairs: return s.paired
        case .done: return db.onDisk(s)
        case .catalogued: return db.catalogStars[s.id] != nil
        case .lrZero: return db.catalogStars[s.id] == 0 && v == 0
        case .unmanaged: return db.catalogStars[s.id] == nil
        }
    }
}
enum LocationFilter: Int, CaseIterable {
    case all, onMac, localOnly, sourceOnly
    var title: String {
        switch self {
        case .all: return "全部位置"
        case .onMac: return "已拷到 Mac"
        case .localOnly: return "仅在本地"
        case .sourceOnly: return "仅在来源"
        }
    }
}

final class Browser: NSView {
    lazy var catalogSync = CatalogSync(store: prefs, folder: Lightroom.folder)
    lazy var transfers = Manager(self)
    #if LUMA_PREVIEW
    var root = LibrarySettings().source
    var target = defaultTarget
    var replacePreview: ((Browser) -> Void)?
    var usesSharedIndex = false
    #else
    var root = LibrarySettings().source
    var target = importRoot(prefs.string(forKey: "target"))
    #endif
    #if LUMA2
    lazy var cardPanel = CardPanel(self)
    var singlePhoto = LibrarySettings().singlePhoto
    var sourceSidebar = SourceSidebar()
    var folderTree = FolderTree()
    var folderPath = ""
    var previousFolderPath = ""
    var indexedFolders: Set<String>?
    var indexingFolders: StopFlag?
    var folderMatches: FolderMatches?
    var browseOrder: BrowseOrder?
    var openingPosition: BrowsePosition?
    var networkFolder = false
    var hasNAS: Bool { sharedCheckpoint != nil || networkFolder }
    let folderProgress = FolderProgress()
    let visibleThumbnails = VisibleThumbnails()
    let offlineThumbnails = OfflineThumbnails()
    var thumbnailGeneration: UUID?
    var localThumbnails: StopFlag?
    var sourceFolder: SourceFolder? {
        didSet {
            if let sourceFolder {
                if sourceFolder.relative.isEmpty {
                    folderProgress.reset()
                    sourceSidebar.includeLocal(Set(combined.local.progress.keys))
                }
                sourceSidebar.record(sourceFolder)
            } else {
                folderProgress.reset()
                indexedFolders = nil
                loadedSource = nil
                networkFolder = false
                sourceSidebar = SourceSidebar()
                observedSourceIdentities = []
            }
        }
    }
    var copyCheck: StopFlag?
    var loadedSource: SourceSelection?
    var observedSourceIdentities = Set<String>()
    var previousSourceFolder: (root: String, relative: String, sidebar: SourceSidebar)?
    #else
    let singlePhoto = false
    #endif
    let db: Ratings
    let pipe: Pipeline
    #if LUMA2
    weak var memberViewer: Browser?
    var faceSession: PeopleSession?
    var displayedFaces = [PeopleFace]()
    var displayedRevision: UUID?
    var requestingMembers = false
    #endif
    var embedded: Bool {
        #if LUMA2
        return faceSession != nil
        #else
        return false
        #endif
    }
    var excluded = Set(LibrarySettings().exclusions)
    var localAIExcluded = Set(LibrarySettings().aiExclusions) {
        didSet {
            photoPoseRulesChanged()
            #if LUMA2
            if oldValue != localAIExcluded { peopleAccessChanged() }
            #endif
        }
    }
    var sharedSync: StopFlag? {
        didSet {
            guidedPreview?.recheckPresentation()
            #if LUMA2
            if sharedSync == nil {
                photoPoseSync?.leave()
                photoPoseSync = nil
            }
            if !checkingPeopleInventory { resumePeopleAfterSync() }
            #endif
        }
    }
    let setPageQueue = DispatchQueue(label: "luma.set.pages", qos: .userInitiated)
    var warmingSetPages = false
    var sharedDevice: () throws -> MacDevice? = { try MacDevice.saved() }
    #if LUMA2
    lazy var holds = TaskHolds(db.url)
    lazy var ratingPeer: () throws -> MacRatingDevice? = { [weak self] in try self?.sharedDevice() }
    private var sendingSelection = false
    private var selectionChanged = false
    var pairedRetry: DispatchWorkItem?
    var pairedFailures = 0
    var pairedBackupChecked = false
    var pairedSync: StopFlag? {
        didSet { if pairedSync !== oldValue { pairedPeopleLibrary = nil } }
    }
    var pairedPeopleLibrary: PeopleLibrary?
    var watchingRatings = false
    var pendingRatingCheck = false
    var checkingMount = false
    var resultSync: StopFlag? { didSet { needsDisplay = true } }
    var resultProgress = "" { didSet { needsDisplay = true } }
    var resultSummary = ""
    var remoteBadge = (running: 0, issues: false)
    var badgeLoading = false
    var indexExchange: (root: String, report: SharedResultReport)?
    var faceExchange: (root: String, frames: Set<String>, review: Set<String>)?
    var faceSync: StopFlag?
    var preparingSets = false
    var preparedMirror: MirrorState?
    var indexSync: StopFlag?
    var syncingRatings: StopFlag?
    var dispatchSession: NASDispatchSession?
    var peopleFilter: PeopleFilter?
    var peopleCache: PeopleCache?
    var peopleAccessGeneration = UUID()
    var publishingPeopleInventory = false
    var checkingPeopleInventory: Bool { sharedSync != nil || publishingPeopleInventory }
    #endif
    var sharedRatingMessage = "" { didSet { needsDisplay = true } }
    var ratingExchange: StopFlag? { didSet { needsDisplay = true } }
    var ratingWakeup: DispatchWorkItem?
    var checkingProtection = false
    var sharedCheckpoint: LibraryCheckpoint? {
        didSet {
            if oldValue?.cursor != sharedCheckpoint?.cursor || oldValue?.ratingMode != sharedCheckpoint?.ratingMode {
                ratingExchange?.stop()
                ratingWakeup?.cancel()
                sharedRatingMessage = ""
            }
            sharedExcluded = sharedCheckpoint.map { $0.folders($0.excluded) } ?? []
            #if LUMA2
            let previousAI = sharedAIExcluded
            if let rules = folderRules, let state = sharedCheckpoint {
                sharedAIExcluded = rules.projected(Set(state.aiExcluded), target: target.standardizedFileURL.path)
            } else {
                sharedAIExcluded = sharedCheckpoint.map { $0.folders($0.aiExcluded) } ?? []
            }
            if oldValue?.excluded != sharedCheckpoint?.excluded { stopExcludedAutomaticTransfer() }
            if sharedCheckpoint == nil || sharedCheckpoint?.revoked == true {
                offlineThumbnails.cancel()
                localThumbnails?.stop()
                localThumbnails = nil
                thumbnailGeneration = nil
            }
            // A new page cursor can publish the same authorized copies.
            if oldValue?.root != sharedCheckpoint?.root ||
                oldValue?.complete != sharedCheckpoint?.complete ||
                oldValue?.ratingService != sharedCheckpoint?.ratingService ||
                oldValue?.revoked != sharedCheckpoint?.revoked ||
                oldValue?.protected != sharedCheckpoint?.protected ||
                previousAI != sharedAIExcluded {
                photoSetSession?.checkAccess()
                peopleAccessChanged()
            }
            #else
            sharedAIExcluded = sharedCheckpoint.map { $0.folders($0.aiExcluded) } ?? []
            #endif
        }
    }
    var sharedExcluded = Set<String>()
    var sharedAIExcluded = Set<String>() {
        didSet { if oldValue != sharedAIExcluded { photoPoseRulesChanged() } }
    }
    var eligibleCount = 0, macEligibleCount = 0
    var backupTask: StopFlag?
    var backupRows: [String: Int]?
    var library = [Shot]() { didSet { backupTask?.stop() } }
    private(set) var resultGeneration = UUID()
    // A background recount can publish the same rows again. Keep open
    // tools on their snapshot unless the order or photo data actually changed.
    var list = [Shot]() {
        didSet { if list != oldValue { resultGeneration = UUID() } }
    }
    var byDate = [String: [Shot]](), dates = [String]()
    var filter = Filter.all, day: String?
    var locationFilter = LocationFilter.all
    var resultCounts = SearchCounts()
    var searchEvidence = [String: [String]]()
    var offlineCount: Int { resultCounts.offline }
    var migratableCount: Int { singlePhoto ? 0 : resultCounts.migratable }
    var pendingSearch: StopFlag?
    var searching: Bool { pendingSearch != nil }
    lazy var semantic = SemanticService(directory: db.directory)
    var semanticTask: StopFlag?
    var faceErrors = [String: String]()
    var clearingAnalysis = false {
        didSet {
            #if LUMA2
            if clearingAnalysis { peopleAccessChanged() }
            #endif
        }
    }
    var analysisGeneration = UUID()
    var analysisExpiry: Timer?
    var scannedSource: String?
    #if LUMA2
    var folderLocalAI: FolderLocalAnalysis?
    var submission = SubmittedGemma()
    var semanticQuery: SemanticQuery? {
        didSet { submission = SubmittedGemma() }
    }
    #else
    var semanticQuery: SemanticQuery?
    #endif
    var query: String {
        get {
            var title = photoSearch.isEmpty ? [] : [photoSearch.title]
            #if LUMA2
            if let peopleFilter { title.insert(peopleFilter.title, at: 0) }
            #endif
            if let semanticQuery { title.append(semanticQuery.title) }
            return title.joined(separator: " · ")
        }
        set {
            #if LUMA2
            resetSearchEditor()
            peopleFilter = nil
            #endif
            semanticQuery = nil
            if newValue.isEmpty { searchOrder = nil }
            photoSearch = PhotoSearch(include: newValue.isEmpty ? [] : [.text(newValue)])
        }
    }
    var photoSearch = PhotoSearch()
    var searchOrder: SavedView.Order?
    var countRated = 0, countCopied = 0
    var lrZeroCount = 0
    var mac = LocalIndex() { didSet { backupTask?.stop(); backupRows = nil } }
    var macDays = [String: [Shot]](), macDates = [String]()
    var macLoading = false, macGeneration = UUID(), macRated = 0, onMac = false
    var unified = false, combined = UnifiedLibrary()
    var history = [UndoEntry]()
    var index = 0, direction = 1
    var current: Shot? { list.indices.contains(index) ? list[index] : nil }
    var inspectorMode: InspectorMode? = prefs.bool(forKey: "photoInfo") ? .info : nil {
        didSet {
            #if LUMA2
            if inspectorMode != .tasks { closeNASDispatch() }
            #endif
        }
    }
    var inspectorView: NSView?
    var beforeTasks: InspectorMode?
    #if LUMA2
    var pathSession: PathPreview?
    #endif
    var workspace: Workspace?
    var setPicker: PhotoSetPicker?
    var requestedPerson: (photo: String, id: UUID?, box: [Double])?
    var searchSession: SearchSession?
    #if LUMA2
    var searchPanel: FloatingSearch?
    var searchOrigin: NSPoint?
    var beforeSearch: SearchPosition?
    var checkedPhotos = Set<String>()
    var activeAlbum: SavedView?
    #endif
    var organizer: Organizer?
    var albums: AlbumSession?
    let peopleDrafts = PeopleDrafts()
    var peopleEditor: PeopleEditor?
    lazy var searchField = StudioSearchField(self)
    var keepBothSidebars = false
    var infoScroll: CGFloat = 0, infoLimit: CGFloat = 0
    var moreInfo = false
    #if LUMA2
    var photoPoseSync: DispatchGroup?
    var photoPoseScan: DispatchGroup?
    #endif
    var photoPoseTask: StopFlag? { didSet { needsDisplay = true } }
    #if LUMA2
    var clearingPoseCache = false
    #endif
    weak var guidedPreview: PosePhotoBridge?
    var manualReadGeneration = UUID() { didSet { guidedPreview?.recheckPresentation() } }
    var inspection: PhotographyInspection?
    var editOriginal: (photo: Shot, library: String)?
    var markedDates: Set<String> { unified ? markedLocal.union(markedRemote) : onMac ? markedLocal : markedRemote }
    var markedLocal = Set<String>(), markedRemote = Set<String>()
    var folderRows = [(R, DateRow)]()
    var grid = false {
        didSet {
            #if LUMA2
            if faceSession?.photoGrid != grid { faceSession?.photoGrid = grid }
            dispatchSession?.update()
            #endif
        }
    }
    var zoom = false, auto = prefs.bool(forKey: "auto")
    var side = true { didSet { stopSlide() } }
    var strip = true { didSet { stopSlide() } }
    var stroke: Stroke?
    var slide: Slide?
    var lastSwitch: TimeInterval = 0
    var offset = NSPoint.zero, pan = NSPoint.zero
    var sideY: CGFloat = 0, gridY: CGFloat = 0, stripX: CGFloat = 0, maxSide: CGFloat = 0
    private var scrollbarDrag: (horizontal: Bool, grab: CGFloat)?
    var folded = Set<String>()
    var hits = [(NSRect, () -> Void)](), hover = NSPoint(x: -10, y: -10)
    var media = NSRect.zero, rail = NSRect.zero
    var notice = "", status = "正在打开图库", job = "", batchStatus = ""
    var scanning: StopFlag? {
        didSet {
            #if LUMA2
            if scanning !== oldValue {
                visibleThumbnails.cancel()
                photoPoseScan?.leave()
                photoPoseScan = nil
            }
            if scanning == nil, publishingPeopleInventory {
                // The load callback publishes photos just after releasing its scan.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.scanning == nil, self.publishingPeopleInventory else { return }
                    self.publishingPeopleInventory = false
                    self.resumePeopleAfterSync()
                }
            }
            if scanning != nil {
                folderProgress.cancel()
                copyCheck?.stop()
                copyCheck = nil
            }
            if oldValue?.value == true { discardPendingSourceNames() }
            #endif
        }
    }
    var copying: StopFlag?, warming: StopFlag?
    var warmStatus = ""
    var online = false, firstOpen = true
    var toastID = 0
    var sidebar: CGFloat {
        if setPicker != nil { return 0 }
        #if LUMA2
        if !singlePhoto { return side ? (bounds.width <= 1120 ? 214 : bounds.width < 1300 ? 245 : 274) : 0 }
        #endif
        return side && (inspectorWidth == 0 || bounds.width >= 1390 || keepBothSidebars) ? 214 : 0
    }
    var width: CGFloat { bounds.width - sidebar - inspectorWidth }
    var columns: Int { max(2, Int((width - 24) / 192)) }
    var cell: CGFloat { (width - 24) / CGFloat(columns) }
    var gridStep: CGFloat { floor(cell * 0.69) + 32 }
    var gridMax: CGFloat { max(0, CGFloat((list.count + columns - 1) / columns) * gridStep + 24 - media.height) }
    var stripMax: CGFloat { max(0, CGFloat(list.count) * 112 + 24 - width) }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    #if LUMA2
    // The embedded browser only owns its viewport. Share the regular render
    // pipeline and rating store without replacing their callbacks or observers.
    init(people: PeopleSession, parent: Browser) {
        db = parent.db
        pipe = parent.pipe
        super.init(frame: .zero)
        faceSession = people
        parent.memberViewer = self
        inspectorMode = nil
        side = false
        grid = people.photoGrid
        wantsLayer = true
    }
    #endif
    init(_ db: Ratings) {
        self.db = db
        pipe = Pipeline()
        super.init(frame: NSRect(x: 0, y: 0, width: 1330, height: 840))
        NotificationCenter.default.addObserver(self, selector: #selector(refreshCandidateSearch),
            name: .cosHistoryInvalidated, object: nil)
        #if LUMA2
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            workspace.addObserver(self, selector: #selector(resumePairedLibrary), name: name, object: nil)
        }
        #endif
        wantsLayer = true
        addSubview(searchField)
        if let depth = prefs.object(forKey: "depth") as? Int, [0, 4, 8, 16].contains(depth) {
            pipe.preload = depth
        }
        pipe.changed = { [weak self] in
            #if LUMA2
            self?.memberViewer?.needsDisplay = true
            self?.recoverOriginal()
            #endif
            self?.needsDisplay = true
        }
        db.identities.localRatingsCommitted = { [weak self] edits in self?.sharedRatingsEdited(edits) }
        #if LUMA2
        db.identities.localPeopleCommitted = { [weak self] in
            DispatchQueue.main.async { self?.scheduleRatingCheck() }
        }
        #endif
    }
    @objc private func refreshCandidateSearch() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.refreshCandidateSearch() }
            return
        }
        guard semanticQuery == .personCandidates else { return }
        semanticQuery = nil
        rebuild(current?.id, at: index)
        toast("分析条件已变化，已移除本机 AI 候选")
    }
    required init?(coder: NSCoder) { fatalError() }
    func toast(_ text: String) {
        notice = text
        toastID += 1
        let n = toastID
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + (text.count > 20 ? 6 : 2.5)) { [weak self] in
            guard let self, self.toastID == n else { return }
            self.notice = ""
            self.needsDisplay = true
        }
    }
    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
    func sharedSourceConnected() {
        #if LUMA2
        guard sharedCheckpoint?.revoked != true else { return }
        #endif
        online = true
        scheduleSemanticAnalysis()
        status = "来源已连接"
        #if LUMA2
        resumeTransfers()
        receiveRatedOriginals()
        #endif
        // Mounting changes availability, not the current search or its anchor.
        if !onMac && !searching { updateAvailability() }
        needsDisplay = true
    }
    func showSharedInventory(_ state: LibraryCheckpoint, photos visible: [Shot], groups: [String: [Shot]]) {
        scannedSource = state.complete ? state.root : nil
        sharedCheckpoint = state
        #if LUMA2
        if !onMac { unified = true }
        sourceFolder = nil
        #endif
        library = visible
        byDate = groups
        dates = groups.keys.sorted(by: >)
        refreshBackupStates()
        recount()
        warmSetPages()
        if sharedSync == nil { scheduleSemanticAnalysis() }
        let restoring = firstOpen
        let last = restoring ? prefs.string(forKey: lastKey) : current?.id
        if firstOpen && !onMac {
            day = prefs.string(forKey: dayKey)
            #if LUMA2
            if day == nil { openingPosition = BrowsePosition(lastKey: lastKey) }
            #endif
        }
        firstOpen = false
        if !onMac {
            if let day, scopeDays[day] == nil { self.day = nil }
            rebuild(last, at: index, preserveView: !restoring)
        } else { rebuild(current?.id, at: index, preserveView: true) }
    }

    func load(_ refresh: Bool = false, report: Bool = false, checkShared: Bool = true,
              folder: String? = nil, picker: Bool = false, refreshFolderPreviews: Bool = false,
              afterMount: Bool = false) {
        guard !root.isEmpty else { if !welcomesSelection { settings() }; return }
        if !afterMount {
            ratingExchange?.stop()
            cancelWarm()
        }
        scanning?.stop()
        let flag = StopFlag()
        let path = root
        let cached = db.identities.cached
        let jobs = transfers.jobs
        #if LUMA2
        let browse = !singlePhoto
        let mount = transfers.volumes.mount
        let relative = picker ? folder ?? "" : ""
        #endif
        #if LUMA_PREVIEW
        let readShared = usesSharedIndex && path == LibrarySettings.demo
        #else
        let readShared = !singlePhoto
        let selectedFile = singlePhoto
        #endif
        scanning = flag
        job = refresh ? "正在重新扫描" : "正在加载索引"
        needsDisplay = true
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let url = db.directory.appendingPathComponent(indexURL(path).lastPathComponent)
            do {
                if readShared, let snapshot = try SharedLibrary(db.url).snapshot(root: path) {
                    let visible = RecycledCopies(directory: db.directory).visible(snapshot.photos)
                    let groups = Dictionary(grouping: visible, by: \.date)
                    let receipts = photoReceipts(jobs)
                    DispatchQueue.main.async { [self] in
                        guard scanning === flag else { return }
                        scanning = nil
                        job = ""
                        do { try db.index([], receipts: receipts) } catch { alert("无法打开身份索引", error.localizedDescription); return }
                        #if LUMA2
                        // A completed page is not a disconnect. Keep the
                        // mounted selection until the asynchronous check.
                        if firstOpen || snapshot.state.revoked == true { online = false }
                        #else
                        online = false
                        #endif
                        showSharedInventory(snapshot.state, photos: visible, groups: groups)
                        status = online ? "来源已连接" : "原片离线"
                        #if LUMA2
                        reconcileCopies()
                        cacheLocalThumbnails()
                        #endif
                        if checkShared { pollProtection() }
                        needsDisplay = true
                        if report { sharedDialog(completed: true) }
                    }
                    #if LUMA2
                    if snapshot.state.revoked == true { return }
                    #endif
                    // Never block cold browsing on an unresponsive SMB mount.
                    #if LUMA2
                    let actual = mount(path)
                    #else
                    let mounted = access(path, R_OK) == 0
                    #endif
                    DispatchQueue.main.async { [self] in
                        guard sharedCheckpoint?.cursor == snapshot.state.cursor, root == path,
                              scanning == nil, !flag.value else { return }
                        #if LUMA2
                        let mounted = OriginalMount.matches(actual, service: snapshot.state.ratingService, path: path)
                        #endif
                        if mounted { sharedSourceConnected() }
                        else if online {
                            online = false
                            status = "原片离线"
                            if !searching { updateAvailability() }
                            needsDisplay = true
                        }
                    }
                    return
                }
                #if LUMA2
                if browse {
                    let listing = try SourceFolder(root: path, relative: relative, flag: flag, cached: cached)
                    // Resolve storage once with the directory listing, never while drawing or opening menus.
                    let network = relative.isEmpty && BrowseDirectory.smbVolume(path)
                    DispatchQueue.main.async { [self] in
                        guard scanning === flag, !flag.value else { return }
                        scanning = nil
                        job = ""
                        // Maintenance also rescans folders. Only an explicit
                        // refresh should invalidate this source's path previews.
                        if refreshFolderPreviews { pipe.reset(path) }
                        sourceFolder = listing
                        if relative.isEmpty { networkFolder = network }
                        if checkShared, relative.isEmpty { pollProtection() }
                        if firstOpen && !onMac && (!afterMount || current == nil) { unified = false }
                        firstOpen = false
                        online = true
                        scannedSource = nil
                        status = loadedSource?.title ?? "已连接 · 按文件夹浏览"
                        if picker && !onMac && workspace == nil { showSourceFolders() }
                        else if showsSourceSidebar && loadedSource == nil {
                            openInitialDate(resume: folder)
                        } else if refresh, let source = currentSource {
                            let previous = source.folder.relative
                            if previous.isEmpty && !listing.photos.isEmpty {
                                do { try openSourcePage(source.page, in: listing, fresh: true, preserving: true) }
                                catch { toast(error.localizedDescription) }
                            } else if sourceSidebar.contains(previous) {
                                selectSourceFolder(previous, preserving: true)
                            } else { sourceUnavailable("当前文件夹已移出，请选择其他日期") }
                        }
                        needsDisplay = true
                    }
                    return
                }
                #endif
                #if LUMA_PREVIEW || LUMA2
                // Choosing a file grants access only to that rendition. Do not
                // scan its neighbours, pair siblings or cache a directory index.
                #if LUMA_PREVIEW
                let selectedFile = path != LibrarySettings.demo &&
                    (try? file(path).resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
                #endif
                if selectedFile {
                    let url = file(path)
                    var info = stat()
                    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                          url.resolvingSymlinksInPath().path == path else { throw fault("所选照片不可用") }
                    let selection = assemble([["", url.lastPathComponent]], root: url.deletingLastPathComponent().path)
                    #if LUMA2
                    let photos = selection.map { $0.browsed(cached[$0.id]) }
                    guard photos.first?.browseVersion != nil else { throw fault("所选照片不可读") }
                    #else
                    let photos = selection.map { $0.identified(nil) }
                    guard photos.first?.evidence != nil else { throw fault("所选照片不可读") }
                    #endif
                    DispatchQueue.main.async { [self] in
                        guard scanning === flag, !flag.value else { return }
                        scanning = nil
                        job = ""
                        if refresh { pipe.reset(path) }
                        do { try db.index(photos, receipts: [:]) }
                        catch { toast(error.localizedDescription); return }
                        library = photos
                        byDate = Dictionary(grouping: photos, by: \.date)
                        dates = byDate.keys.sorted()
                        online = true
                        #if LUMA2
                        status = prefs.string(forKey: "root")?.isEmpty == false ? "单张只读 · ⌘1 返回图库" : "单张照片 · 只读"
                        #else
                        status = "单张照片 · 只读"
                        #endif
                        firstOpen = false
                        day = nil
                        filter = .all
                        query = ""
                        recount()
                        rebuild()
                    }
                    return
                }
                #endif
                let cache = refresh ? nil : try? JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
                let connected = access(path, R_OK) == 0
                let rows: Snapshot
                if let cache {
                    // A new transfer may be adding members to a cached group.
                    // Keep offline browsing independent of the mounted volume.
                    rows = try !connected ? cache : cache.compactMap { row in
                        try flag.checkpoint()
                        guard let rel = row.first else { return nil }
                        let folder = rel.isEmpty ? path : path + "/" + rel
                        guard let current = try? fm.contentsOfDirectory(atPath: folder) else { return nil }
                        let present = Set(current)
                        let names = row.dropFirst().filter(present.contains)
                        let markers = Set(current.filter { $0.hasPrefix(".luma-transfer-") })
                        return [rel] + TransferReceipt.visible(names, in: folder, markers: markers)
                    }
                } else {
                    rows = try scan(
                        path,
                        progress: { rel in
                            DispatchQueue.main.async {
                                if self.scanning === flag {
                                    self.job = "扫描中  " + rel
                                    self.needsDisplay = true
                                }
                            }
                        }, cancelled: { flag.value })
                    if flag.value { return }
                    try JSONEncoder().encode(rows).write(to: url, options: .atomic)
                }
                let receipts = photoReceipts(jobs)
                let scanned = try assemble(rows, root: path).map { s in
                    try flag.checkpoint()
                    return autoreleasepool {
                        var evidence = refresh ? nil : cached[s.id]
                        if !connected, evidence == nil, let copy = receipts[s.id], copy.original.lastPathComponent == s.photoName {
                            evidence = PhotoEvidence(digest: copy.digest.base64EncodedString(), stamp: copy.stamp,
                                                     changeSeconds: -1, changeNanos: -1)
                        }
                        return s.identified(evidence, offline: !connected, checkGroup: true)
                    }
                }
                let photos = RecycledCopies(directory: db.directory).visible(scanned)
                let days = Dictionary(grouping: photos, by: \.date)
                DispatchQueue.main.async { [self] in
                    guard scanning === flag else { return }
                    if refresh { pipe.reset(path) }
                    scanning = nil
                    job = ""
                    do { try db.index(photos, receipts: receipts) } catch { alert("身份索引未保存", error.localizedDescription); return }
                    online = connected
                    scannedSource = cache == nil && connected ? path : nil
                    library = photos
                    byDate = days
                    dates = days.keys.sorted(by: >)
                    refreshBackupStates()
                    recount()
                    scheduleSemanticAnalysis()

                    let last = firstOpen ? prefs.string(forKey: lastKey) : current?.id
                    if firstOpen {
                        if !onMac { day = prefs.string(forKey: dayKey) }
                        firstOpen = false
                    }
                    if !onMac {
                        if let d = day, scopeDays[d] == nil { day = nil }
                        rebuild(last)
                    } else if filter.usesBackupState || photoSearch.hasCollections { rebuild(current?.id) }
                    status = connected ? (path.hasPrefix("/Volumes/") ? "已连接" : "本机图库") : "离线 · 使用缓存"
                    needsDisplay = true
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    guard scanning === flag else { return }
                    scanning = nil
                    job = ""
                    online = false
                    if singlePhoto {
                        library = []
                        byDate = [:]
                        dates = []
                        recount()
                        rebuild()
                        status = "所选照片不可读"
                        toast("请检查原片，或用 ⌘O 重新选择照片")
                        return
                    }
                    #if LUMA2
                    // Let a local index arriving on either side of this
                    // failure supply the dates until the source is mounted.
                    if firstOpen && sourceFolder == nil && !onMac { unified = true }
                    if checkShared { pollProtection() }
                    #endif
                    if !onMac { rebuild(current?.id, at: index) }
                    status = library.isEmpty ? "离线或不可读" : "离线 · 使用缓存"
                    if !onMac && !awaitsConnection && !checkingProtection { toast("请连接 NAS 或更换照片目录，也可筛选 Mac 副本") }
                    needsDisplay = true
                }
            }
        }
    }
    // Send the first gesture immediately and coalesce continuous scrolling
    // into bounded updates, including the last gesture. Never wait for TLS
    // or read the pairing from the AppKit event loop.
    func selectingPhotos() {
        #if LUMA2
        if let faceSession { faceSession.browser?.selectingPhotos(); return }
        MacWorkerController.shared.activity.editing()
        guard !singlePhoto, !root.isEmpty, sharedCheckpoint?.revoked != true else { return }
        if sendingSelection { selectionChanged = true; return }
        let path = root, peer = ratingPeer, checkpoint = sharedCheckpoint
        let library = db.identities.ratingLibrary?.uuidString.lowercased()
        let grant = macRatingGrant
        sendingSelection = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self else { return }
                    sendingSelection = false
                    let changed = selectionChanged
                    selectionChanged = false
                    if changed && root == path { selectingPhotos() }
                }
            }
            guard let owner = try? peer(),
                  checkpoint == nil || (checkpoint?.root == path && checkpoint?.ratingService == owner.serviceID),
                  checkpoint != nil || grant?.pairing == owner.pairingID else { return }
            var fields: [String: Any] = ["active": true]
            fields["library"] = library
            _ = try? owner.call("jobs.selection", fields)
        }
        #endif
    }
    func setDay(_ d: String?) {
        if day != d { selectingPhotos() }
        #if LUMA2
        if showsSourceSidebar { stopSourceNavigation() }
        #endif
        day = d
        prefs.set(d, forKey: dayKey)
        query = ""
        filter = .all
        rebuild()
    }
    func setFilter(_ f: Filter) {
        guard setPicker?.allows(f) != false else { return }
        if f == .done {
            setLocationFilter(.onMac)
            return
        }
        filter = f
        rebuild(current?.id)
    }
    func setLocationFilter(_ value: LocationFilter) {
        guard canFilterByLocation else { return }
        if !combinesCopies && !root.isEmpty {
            onMac = false
            unified = true
            pipe.source = root
        }
        locationFilter = value
        rebuild(current?.id)
    }
    func select(_ idx: Int, reset: Bool = false, removed: Shot? = nil, gesture: Bool = false) {
        if !reset && removed == nil && list.indices.contains(idx) && idx != index { selectingPhotos() }
        let old = removed ?? current
        let next = min(max(0, idx), max(0, list.count - 1))
        if next != index || removed != nil { direction = next >= index ? 1 : -1 }
        if reset {
            stopSlide()
        } else if next != index || removed != nil {
            animateChange(
                from: old, to: list.indices.contains(next) ? list[next] : nil, step: direction, gesture: gesture)
        }
        index = next
        #if LUMA2
        if let faceSession {
            if displayedFaces.indices.contains(index) { faceSession.focusedFace = displayedFaces[index].id }
            reveal()
            needsDisplay = true
            return
        }
        if old?.id != current?.id {
            checkSelectedSourceName()
            recoverOriginal()
        }
        #endif
        if reset || old?.cacheID != current?.cacheID { cancelPhotoPose() }
        updateInspector()
        if let inspection, !inspection.current(in: self) { self.inspection = nil }
        if reset {
            zoom = false
            offset = .zero
        }
        if setPicker == nil, let s = current {
            var position = s.id
            #if LUMA2
            rememberBrowsePosition(s)
            // Restore by source path even if a verified Mac copy won the
            // first frame. The stored path is checked again when reopening.
            if let path = currentSource?.folder.relative,
               db.identities.corrections.previousCopies.inSourceFolder(s, path) {
                position = root + "/" + path + "/" + s.stem.lowercased()
            }
            #endif
            prefs.set(position, forKey: lastKey)
        }
        reveal()
        needsDisplay = true
    }
    func cancelPhotoPose() {
        guidedPreview?.recheckPresentation()
        guard let photoPoseTask else { return }
        photoPoseTask.stop()
        self.photoPoseTask = nil
    }
    func reveal() {
        stripX = min(stripMax, max(0, CGFloat(index) * 112 + 68 - width * 0.5))
        let y = CGFloat(index / columns) * gridStep
        if y < gridY { gridY = y }
        if y + gridStep + 24 > gridY + media.height { gridY = y + gridStep + 24 - media.height }
        gridY = min(gridMax, max(0, gridY))
    }
    func switchMode(_ value: Bool) {
        if value != grid && current != nil { selectingPhotos() }
        stopSlide()
        grid = value
        needsLayout = true
        zoom = false
        offset = .zero
        reveal()
        needsDisplay = true
    }
    func toggleZoom() {
        if current != nil { selectingPhotos() }
        stopSlide()
        grid = false
        needsLayout = true
        zoom.toggle()
        offset = .zero
        reveal()
        needsDisplay = true
    }
    func save(_ s: Shot, _ write: () throws -> RatingChange) -> RatingChange? {
        let revision = db.identities.ratingRevision
        let old = db.value(s)
        let resolving = db.conflict(s) != nil
        let edit: RatingChange
        do { edit = try write() } catch {
            recount()
            rebuild(s.id, at: index)
            toast("修改未保存 · " + error.localizedDescription)
            return nil
        }
        if resolving || db.conflict(s) != nil {
            recount()
            if resultCounts.choices != nil { rebuild(s.id, at: index) }
            return edit
        }
        if combined.ratingRevision == revision { combined.ratingRevision = db.identities.ratingRevision }
        let change = (db.value(s) > 0 ? 1 : 0) - (old > 0 ? 1 : 0)
        if resultCounts.choices?.members.contains(db.identity(s)) == true { resultCounts.choices?.rated += change }
        #if LUMA2
        if change != 0 {
            updateDateRating(db.identity(s), rated: change > 0)
            folderTree.update(copies(of: s), id: db.identity(s), rated: change > 0)
        }
        #endif
        let eligible = copies(of: s).filter { exclusion($0.folder) == nil }
        if !eligible.isEmpty { combined.rated += change }
        if eligible.contains(where: { db.present.contains($0.id) }) { combined.local.rated += change }
        for copy in eligible {
            if db.present.contains(copy.id) || (onMac && copy.id == s.id) {
                macRated += change
                if combined.overlap.contains(copy.id) { countRated += change }
                if db.catalogStars[copy.id] == 0 { lrZeroCount -= change }
            } else {
                countRated += change
            }
        }
        return edit
    }
    func rate(_ v: Int, advance: Bool = false) {
        guard canEditSetSelection, let s = current else { return }
        selectingPhotos()
        #if LUMA2
        if let faceSession {
            guard let owner = faceSession.browser else { return }
            if db.value(s) != v || db.conflict(s) != nil || (v == 0 && db.rating(s).choices.isEmpty) {
                guard let edit = owner.save(s, { try db.set(s, v) }) else { toast(owner.notice); return }
                owner.history.append(UndoEntry(s, edit))
                owner.rebuild(owner.current?.id, at: owner.index)
            }
            if owner.auto || advance { select(index + 1) }
            needsDisplay = true
            return
        }
        #endif
        let old = db.value(s)
        if old != v || db.conflict(s) != nil || (v == 0 && db.rating(s).choices.isEmpty) {
            guard let edit = save(s, { try db.set(s, v) }) else { return }
            history.append(UndoEntry(s, edit))
        }
        if setPicker != nil {
            // The original search may no longer match this photo. Only the
            // filter inside the set can remove it or choose its successor.
            if !filter.accepts(s, db) { rebuild(s.id, at: index) }
            else if auto || advance { select(index + 1) }
            needsDisplay = true
            return
        }
        // Ratings alone cannot change a person, path or other non-rating match.
        if !photoSearch.usesRating && !filter.usesRating && filter != .ratingConflict {
            if auto || advance { select(index + 1) }
            needsDisplay = true
            return
        }
        // One shared rating may join or leave the results for different paths independently.
        #if LUMA2
        if folderMatches != nil {
            rebuild(s.id, at: index)
            return
        }
        #endif
        if photoSearch.usesPeople || (photoSearch.any && photoSearch.usesRating && copies(of: s).count > 1) ||
            (semanticQuery != nil && (photoSearch.usesRating || filter.usesRating)) {
            let keep = (auto || advance) && list.indices.contains(index + 1) ? list[index + 1].id : s.id
            rebuild(keep, at: index)
            return
        }
        if !filter.accepts(s, db) || !photoSearch.matches(s, ratings: RatingSnapshot(db), sharedRoot: root) {
            var counts = resultCounts
            let scope = SearchScope(self)
            var next = index
            if !unified && copies(of: s).count > 1 {
                let key = db.identity(s)
                next -= list.prefix(index).filter { db.identity($0) == key }.count
                list.removeAll {
                    guard db.identity($0) == key else { return false }
                    counts.remove($0, from: scope)
                    return true
                }
            } else {
                counts.remove(s, from: scope)
                list.remove(at: index)
            }
            resultCounts = counts
            select(next, removed: s)
        } else if auto || advance {
            select(index + 1)
        }
        needsDisplay = true
    }
    func undo() {
        guard canEditSetSelection, let entry = history.last, setPicker?.canUndo(in: self) != false else {
            toast("没有可撤销的评分或整理记录")
            return
        }
        selectingPhotos()
        if let batch = entry.batch { undoBatch(batch); return }
        let s = entry.shot, edit = entry.edit, expected = entry.expected
        guard let undo = save(s, { try db.undo(edit, expecting: expected) }) else { return }
        history.removeLast()
        if let index = history.lastIndex(where: { $0.edit.key == edit.key }),
           edit.base == [history[index].expected] {
            history[index].expected = undo.id
        }
        if setPicker != nil {
            rebuild(s.id, at: index)
            toast("已撤销  " + s.stem)
            return
        }
        if let d = day, d != s.date {
            day = s.date
            prefs.set(day, forKey: dayKey)
        }
        if !filter.accepts(s, db) || (filter.usesRating && exclusion(s.folder) != nil) { filter = .all }
        if (!photoSearch.usesPeople && !photoSearch.matches(s, ratings: RatingSnapshot(db), sharedRoot: root)) || (photoSearch.usesRating && exclusion(s.folder) != nil) {
            query = ""
        }
        if let field = photoSearch.collection, !db.collections(s).contains(field) { photoSearch.collection = nil }
        rebuild(s.id)
        toast("已撤销  " + s.stem)
    }
    func toggleAuto() {
        auto.toggle()
        prefs.set(auto, forKey: "auto")
        needsDisplay = true
    }
    func folderPanel(_ title: String) -> URL? {
        let p = NSOpenPanel()
        p.title = title
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        return p.runModal() == .OK ? p.url : nil
    }
    func source() {
        guard copying == nil else {
            toast("拷贝完成后可切换图库")
            return
        }
        #if LUMA2
        let picker = NSOpenPanel()
        picker.title = "打开照片或文件夹"
        picker.message = "选择照片只读取该文件。选择文件夹会浏览其中的照片及子文件夹。"
        picker.canChooseFiles = true
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        guard picker.runModal() == .OK, let url = picker.url else { return }
        do { try openSource(url) }
        catch { toast(error.localizedDescription) }
        #else
        #if LUMA_PREVIEW
        guard sharedSync == nil else { toast("请等待共享图库同步完成"); return }
        let picker = NSOpenPanel()
        picker.title = "只读打开照片或文件夹"
        picker.canChooseFiles = true
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        guard picker.runModal() == .OK, let u = picker.url?.resolvingSymlinksInPath() else { return }
        guard u.hasDirectoryPath || rawTypes.contains(ext(u.path)) || otherTypes.contains(ext(u.path)) else {
            toast("请选择照片文件或照片目录")
            return
        }
        guard u.path != "/", u.path != home.path else { toast("请选择具体的照片目录"); return }
        #else
        guard let u = folderPanel("选择已挂载的 NAS 或本机照片文件夹") else { return }
        #endif
        var draft = LibrarySettings()
        if draft.source != u.path { draft.name = "" }
        draft.source = u.path
        draft.save()
        applySettings()
        #endif
    }
    #if LUMA2
    func openSource(_ selection: URL) throws {
        guard copying == nil, sharedSync == nil, !transfers.busy else { throw fault("请等待传输或同步完成") }
        let url = selection.standardizedFileURL.resolvingSymlinksInPath()
        var info = stat()
        guard url.isFileURL, url.path != "/", url.path != home.path, !isRecyclePath(url.path),
              lstat(url.path, &info) == 0 else { throw fault("请选择可读取的照片或具体文件夹") }
        let photo = info.st_mode & S_IFMT == S_IFREG
        guard info.st_mode & S_IFMT == S_IFDIR ||
                (photo && (rawTypes.contains(ext(url.path)) || otherTypes.contains(ext(url.path)))) else {
            throw fault("请选择支持的照片文件或文件夹")
        }
        var draft = LibrarySettings()
        if !photo, prefs.string(forKey: "root") != url.path { draft.name = "" }
        draft.source = url.path
        draft.singlePhoto = photo
        closeWorkspace(forSelection: true)
        draft.save()
        applySettings(opening: true)
    }
    #endif
    func connect() {
        guard let url = LibrarySettings().share else { settings(tab: 2); return }
        NSWorkspace.shared.open(url)
        toast("挂载后点击刷新，或选择新的照片文件夹")
    }
    func help() {
        #if LUMA_PREVIEW
        alert("Luma Preview · 快捷键", """
            ↑ ↓ 或 ← →　切换照片
            1–5　评分　　0　清除　　⇧ 数字　评分并前进
            ⌘ Z　撤销评分或整理　　A　评分后前进
            G / E　网格 / 单张　　空格　切换模式
            Z　原大查看　　I　照片信息　　M　人物标注
            Tab / F　侧栏 / 胶片带　　⌘ F　搜索与筛选
            ⌘ O　只读打开照片或目录　　⇧⌘ P　照片转白模
            ⌘ R　刷新
            ⌘ 1　返回内置示例　　⌘ K　配对测试服务

            个人目录的评分和标注仅保存在试用版的本机图库。
            """)
        #else
        #if LUMA2
        let datesShortcut = "返回文件夹"
        #else
        let datesShortcut = "照片来源"
        #endif
        alert(
            applicationName + "   ·   快捷键",
            "↑ ↓   或   ← →       上一张 / 下一张\n双指滑动                 单张模式切图\n1 – 5                        评分\n·  或  0                    清除评分（1 左侧键）\n⇧ 数字                    评分并前进\nA                               切换评分后前进\n⌘ Z                          撤销上次评分或整理并返回\nG  /  E                      网格 / 单张\n空格                         切换网格与单张\nZ                               原大查看，拖动平移\nI                               照片信息栏\nM                             人物标注\nTab  /  F                  隐藏侧栏 / 胶片带\n⌘ F                          搜索与组合筛选\n⌘ P                          预读设置和缓存当天预览\n⌘ 1                          \(datesShortcut)\n⌘ 2                          切换 Mac 副本筛选\n⌘ 3                          LrC 0 星\n⌘ R                          刷新当前来源\n⌘ ⇧ E                      拷到 Mac 或同步到 NAS\n\n评分保存在本机。按 ? 随时打开此窗口。"
        )
        #endif
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if embedded { return super.performKeyEquivalent(with: event) }
        #if LUMA2
        if let page = workspace?.tool as? TaskWorkspace, page.showingBin,
           event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
           event.charactersIgnoringModifiers == "a" {
            page.bin.selectAll(transfers.trash)
            return true
        }
        if workspace == nil, event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
           event.charactersIgnoringModifiers == "f" {
            if !event.isARepeat { search() }
            return true
        }
        if event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
           event.charactersIgnoringModifiers == "t" {
            if !event.isARepeat { toggleTasks() }
            return true
        }
        #endif
        if setPicker != nil, event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command,
           ["1", "2", "3"].contains(event.charactersIgnoringModifiers ?? "") { return true }
        #if !LUMA_PREVIEW
        if workspace == nil, event.modifierFlags.intersection([.command, .option, .shift, .control]) == .command {
            #if LUMA2
            if event.charactersIgnoringModifiers == "1" {
                if !event.isARepeat { returnToDates() }
                return true
            }
            #endif
            if !singlePhoto && event.charactersIgnoringModifiers == "2" {
                if !event.isARepeat { setLocationFilter(locationFilter == .onMac ? .all : .onMac) }
                return true
            }
        }
        #endif
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with e: NSEvent) {
        let k = e.keyCode
        if let workspace {
            if workspace.tool?.handle(e) == true { return }
            if k == 53 { closeWorkspace() }
            else { super.keyDown(with: e) }
            return
        }
        let shift = e.modifierFlags.contains(.shift)
        if e.modifierFlags.contains(.command) {
            super.keyDown(with: e)
            return
        }
        if k == 53, setPicker != nil {
            if grid { returnToPhotoSets() } else { switchMode(true) }
            return
        }
        #if LUMA2
        if let faceSession {
            if k == 53 {
                if zoom { toggleZoom() }
                else if !grid { switchMode(true) }
                else if !faceSession.locked { faceSession.back() }
                return
            }
            if k == 48 { super.keyDown(with: e); return }
            if e.charactersIgnoringModifiers?.lowercased() == "m", displayedFaces.indices.contains(index) {
                faceSession.annotate(displayedFaces[index])
                return
            }
            if ["i", "a"].contains(e.charactersIgnoringModifiers?.lowercased() ?? "") { return }
        }
        if k == 53 && beforeSearch != nil { exitSearch(); return }
        if k == 53 && readingSourceFolder { refresh(); return }
        if setPicker == nil, e.modifierFlags.contains(.option), (k == 123 || k == 124 || k == 0), let page = currentSource?.page {
            if !e.isARepeat { browseLoadedSource(k == 0 ? nil : page + (k == 123 ? -1 : 1)) }
            return
        }
        #endif
        // The key to the left of 1 can produce a middle dot or a grave accent, depending on the input source.
        if !e.modifierFlags.contains(.control)
            && (k == 50 || k == 10 || e.characters == "·" || e.charactersIgnoringModifiers == "·")
        {
            if !e.isARepeat { rate(0, advance: shift) }
            return
        }
        let values: [UInt16: Int] = [
            29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 82: 0, 83: 1, 84: 2, 85: 3, 86: 4, 87: 5,
        ]
        if let n = values[k] {
            if !e.isARepeat { rate(n, advance: shift) }
            return
        }
        switch k {
        case 123, 126: select(index - 1)
        case 124, 125: select(index + 1)
        case 115: select(0)
        case 119: select(list.count - 1)
        case 116: select(index - columns * 3)
        case 121: select(index + columns * 3)
        case 48: toggleSidebar()
        case 49: switchMode(!grid)
        case 36: switchMode(false)
        case 53:
            if inspectorWidth > 0 {
                closeInspector()
            } else if zoom {
                toggleZoom()
            } else if grid {
                switchMode(false)
            } else if !query.isEmpty {
                query = ""
                rebuild(current?.id)
            }
        default:
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "i": toggleInfo()
            case "m": togglePeople()
            case "g": switchMode(true)
            case "e": switchMode(false)
            case "z": toggleZoom()
            case "a": toggleAuto()
            case "f": strip.toggle()
            case "?", "/": help()
            default: super.keyDown(with: e)
            }
        }
        needsDisplay = true
    }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? {
        if embedded { return (grid ? "人物照片网格" : "人物照片大图") + " · 第 \(current == nil ? 0 : index + 1) 张，共 \(list.count) 张" }
        if welcomesSelection { return "按 ⌘O 打开照片或文件夹，评分与标注保存在本机" }
        if awaitsConnection { return sourceTitle + " 未连接，按 ⌘K 连接 NAS，或按 ⌘O 打开照片或文件夹" }
        let info =
            current.map {
                "\($0.stem) · \($0.format) · \(db.value($0)) 星 · 第 \(index+1) 张，共 \(list.count) 张"
            } ?? "没有照片"
        #if LUMA2
        let source = libraryTitle + " · " + librarySubtitle
        #else
        let source =
            onMac
            ? mac.catalog == nil ? "本机 · LrC 导入状态未知" : "本机 · \(filter.title) · LrC \(mac.catalogIDs.count) 组 · LrC 0 星 \(lrZeroCount) 组"
            : "照片来源 · " + status
        #endif
        var summary = (grid ? "网格 " : "单张 ") + info + " · " + source + " · " + searchSummary + " " + batchStatus
        #if LUMA2
        if !singlePhoto && currentSource == nil && day == nil {
            summary += " · 文件夹 · " + (folderPath.isEmpty ? "全部" : folderPath) + (query.isEmpty ? " · 已评分 " : " · 命中 ") + folderLabel(folderPath)
        }
        if let loaded = currentSource {
            summary += " · " + loaded.heading
            if let progress = currentDateProgress { summary += " · 已评分 " + progress.label }
            summary += " · " + loaded.rangeDescription
            if !loaded.folder.relative.isEmpty { summary += " · " + loaded.folder.relative }
            summary += " · " + SourceSelection.scope
        }
        if let day, let progress = currentDateProgress {
            summary += " · " + (SourceDate(day)?.heading ?? day) + " · 已评分 " + progress.label
        }
        if !checkedPhotos.isEmpty { summary += " · 已勾选 \(checkedPhotos.count)" }
        if let searchSession {
            summary += " · " + (searchSession.changed ? "待提交" : "搜索条件") + " · " + searchSession.tags.map(\.title).joined(separator: " · ")
        }
        if readingSourceFolder { summary += " · " + job + " · Esc 停止" }
        #endif
        return summary
    }
    override func isAccessibilityElement() -> Bool { true }
    override func layout() {
        super.layout()
        workspace?.content.frame = workspaceFrame
        inspectorView?.frame = inspectorBody
        #if LUMA2
        if let searchPanel { searchPanel.resize() }
        else { searchField.frame = searchFrame }
        #else
        searchField.frame = searchFrame
        #endif
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, window != nil, !embedded {
            #if LUMA2
            resetSearchEditor()
            folderProgress.cancel()
            visibleThumbnails.cancel()
            #endif
            cancelPhotoPose()
            discardSetPicker()
            closeWorkspace(forSelection: true)
            openInspector(nil)
        }
        super.viewWillMove(toWindow: newWindow)
    }
    override func setFrameSize(_ newSize: NSSize) {
        stopSlide()
        peopleEditor?.endBox(cancel: true)
        super.setFrameSize(newSize)
        needsLayout = true
        if !embedded { reveal() }
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner as AnyObject? === self { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited],
                owner: self, userInfo: nil))
        removeAllToolTips()
        if !embedded { addToolTip(photoPoseButton, owner: self, userData: nil) }
    }
    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let gutter = thumbnailScrollbar?.hitRect
        if gutter?.contains(p) != gutter?.contains(hover) ||
           hits.last(where: { $0.0.contains(p) })?.0 != hits.last(where: { $0.0.contains(hover) })?.0 {
            needsDisplay = true
        }
        hover = p
    }
    override func mouseExited(with event: NSEvent) {
        hover = NSPoint(x: -1, y: -1)
        needsDisplay = true
    }
    private func scrollThumbnails(to point: NSPoint) {
        guard let drag = scrollbarDrag, let bar = thumbnailScrollbar,
              bar.horizontal == drag.horizontal, bar.maxOffset > 0 else { return }
        let value = bar.offset(at: point, grabOffset: drag.grab)
        if bar.horizontal { stripX = value } else { gridY = value }
        needsDisplay = true
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        scrollbarDrag = nil
        if let bar = thumbnailScrollbar, bar.hitRect.contains(p) {
            scrollbarDrag = (bar.horizontal, bar.grabOffset(at: p))
            guard bar.maxOffset > 0 else { return }
            stopSlide()
            selectingPhotos()
            hover = p
            if !bar.thumb.contains(p) { scrollThumbnails(to: p) }
            needsDisplay = true
            return
        }
        if grid && media.contains(p) && event.clickCount == 2 {
            switchMode(false)
            return
        }
        if let h = hits.last(where: { $0.0.contains(p) }) {
            h.1()
            needsDisplay = true
            return
        }
        if !embedded, p.y >= 0, p.y < 58, let window, !window.styleMask.contains(.fullScreen) {
            if event.clickCount == 2 {
                window.performZoom(self)
            } else if event.clickCount == 1 {
                window.performDrag(with: event)
            }
            return
        }
        if media.contains(p) && !grid {
            if !zoom && inspectorMode == .people && event.clickCount == 1 { peopleEditor?.beginBox(at: p, in: media.insetBy(dx: 14, dy: 12)) }
            if event.clickCount == 2 {
                if setPicker != nil { switchMode(true) } else { toggleZoom() }
            }
            pan = NSPoint(x: p.x - offset.x, y: p.y - offset.y)
        }
    }
    override func mouseUp(with event: NSEvent) {
        if scrollbarDrag != nil {
            scrollbarDrag = nil
            hover = convert(event.locationInWindow, from: nil)
            needsDisplay = true
            return
        }
        peopleEditor?.endBox()
    }
    override func mouseDragged(with event: NSEvent) {
        if scrollbarDrag != nil {
            scrollThumbnails(to: convert(event.locationInWindow, from: nil))
            return
        }
        if !grid && !zoom { peopleEditor?.dragBox(to: convert(event.locationInWindow, from: nil)) }
        if zoom {
            selectingPhotos()
            let p = convert(event.locationInWindow, from: nil)
            offset = NSPoint(x: p.x - pan.x, y: p.y - pan.y)
            needsDisplay = true
        }
    }
    override func scrollWheel(with event: NSEvent) {
        guard workspace == nil, scrollbarDrag == nil else { return }
        let p = convert(event.locationInWindow, from: nil)
        let dy = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 24)
        let dx = event.scrollingDeltaX * (event.hasPreciseScrollingDeltas ? 1 : 24)
        if showInfo && inspectorBody.contains(p) {
            infoScroll = min(infoLimit, max(0, infoScroll - dy))
            needsDisplay = true
            return
        }
        if (dx != 0 || dy != 0) && (media.contains(p) || rail.contains(p)) && current != nil {
            selectingPhotos()
        }
        if event.hasPreciseScrollingDeltas && !grid && !zoom && (stroke != nil || media.contains(p)) {
            swipeDelta(dx, dy, phase: event.phase, momentum: event.momentumPhase, time: event.timestamp)
            return
        }
        if p.x < sidebar {
            sideY = min(maxSide, max(0, sideY - dy))
        } else if grid {
            gridY = min(gridMax, max(0, gridY - dy))
        } else if rail.contains(p) {
            stripX = min(stripMax, max(0, stripX - (abs(dx) > abs(dy) ? dx : dy)))
        } else if zoom {
            offset.x += dx
            offset.y += dy
        }
        needsDisplay = true
    }
}
