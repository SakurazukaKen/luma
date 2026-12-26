import SwiftUI

final class PhotoSetSession: ObservableObject, WorkspaceTool {
    enum Entry { case library, search }
    let entry: Entry
    private weak var browser: Browser?
    private let access: AnalysisAccess
    private let analysis: UUID
    private var results: UUID
    private let original: String?
    private var epoch: Int64?
    private var peopleRevision: Int64?
    private var loading = 0
    private let paged: Bool
    private var pageVersion: SetPageVersion?
    private var opening: UUID?
    private var pageRequest = UUID()
    private var resultsChanged: (() -> Bool)?
    private var restoring = false
    private var revision: Int64?
    private var previewOnline = false
    private var checkingPreviews = false
    private var failedPreviews = Set<String>()
    fileprivate var visibleCards = Set<String>()
    private let flag = StopFlag()
    @Published private(set) var organizer: PhotoSetOrganizer?
    var organizing: PhotoSetDay? { organizer?.day }
    private var history = [PhotoSetUndo]()
    var canUndo: Bool { !history.isEmpty && organizer?.viewing == nil && !restoring }
    @Published private(set) var notice = ""
    @Published private(set) var wall: PhotoSetWall?
    var groups: [SemanticPhotoSet]? { wall?.groups }
    var days: [PhotoSetDay] { wall?.days ?? [] }
    @Published private(set) var issue = ""
    @Published private(set) var coverIndex = 0
    var visible: Int { wall?.count ?? 0 }
    private(set) var catalog: PhotoSetCatalog?
    let libraryID: String
    private let sourceAllowed: Bool

    init(_ browser: Browser, entry: Entry) throws {
        self.browser = browser
        self.entry = entry
        libraryID = browser.photoSetLibraryID
        sourceAllowed = browser.photoSetSourceAllowed
        analysis = browser.manualReadGeneration
        results = browser.resultGeneration
        original = browser.current?.cacheID
        access = try browser.browsingAnalysisAccess()
        paged = entry == .library && browser.usesSetPages && access.shared != nil
    }

    private var authorized: Bool {
        guard let browser, !flag.value else { return false }
        return browser.photoSetLibraryID == libraryID && browser.photoSetSourceAllowed == sourceAllowed &&
            browser.manualReadGeneration == analysis && !browser.clearingAnalysis &&
            (try? browser.browsingAnalysisAccess()) == access
    }

    private var valid: Bool {
        guard let browser, browser.workspace?.tool === self, !browser.transfers.busy else { return false }
        return authorized && (entry == .library || restoring || (!browser.searching && browser.resultGeneration == results))
    }

    func load(after: (() -> Void)? = nil) {
        guard let browser else { return }
        let picking = browser.setPicker?.id
        guard picking == nil ? valid : authorized else { invalidate(clearSelection: true); return }
        if paged {
            loadPage(after: after)
            return
        }
        let url = browser.db.url, ratings = RatingSnapshot(browser.db)
        let previews = PhotoSetPreviews(browser, failed: failedPreviews)
        // The toolbar opens the entire authorized library. Only an explicit
        // grouped search uses hits from the underlying photo browser.
        let allSets = entry == .library && !browser.singlePhoto
        let query = allSets || browser.semanticQuery == nil ? nil : browser.resultCounts.setQuery
        let canExpand = !allSets && picking == nil && browser.hasPhotoSetStarFilter && (browser.semanticQuery == nil || query != nil)
        let scope = canExpand ? SearchScope(browser, withoutStars: true) : nil
        let candidates: [Shot]
        if allSets {
            candidates = []
        } else if picking != nil, let catalog {
            // The hidden wall still belongs to the entry search, even if the
            // picker currently has no hits or a nested tool covers it.
            candidates = catalog.allGroups.flatMap(\.photos).filter { catalog.matched.contains(browser.db.identity($0)) }
        } else { candidates = scope == nil ? browser.list : browser.selectionPhotos }
        let priorHits = query == nil ? [] : browser.list
        let local = browser.singlePhoto ? [] : browser.combined.local.photos
        #if LUMA2
        // A page is a listing filter. SourceFolder already carries all
        // verified versions from that level, with no extra filesystem read.
        let source: [Shot]
        if !sourceAllowed { source = [] }
        else if browser.singlePhoto { source = candidates }
        else { source = browser.currentSource?.folder.photos ?? browser.combined.source.photos }
        #else
        let source = browser.combined.source.photos
        #endif
        loading += 1
        browser.semantic.queries.async { [weak self, flag, access, original, libraryID] in
            let work = Result {
                try flag.checkpoint()
                let db = try Ratings(url)
                try db.watchPeopleEdits()
                let people = try db.peopleEditRevision()
                let index = try SemanticIndex(directory: db.directory)
                let epoch = try index.analysisGeneration()
                let changed = try index.resultChanges()
                let ranked: [Shot]?
                if allSets { ranked = nil }
                else if let scope {
                    // A remote match can precede the local mirror. Keep it too.
                    ranked = try scope.photoSetMatches(candidates, query: query, url: url,
                                                       access: access, flag: flag) + priorHits
                } else { ranked = candidates }
                let revision = try db.photoSetRevision(libraryID)
                let groups = try db.photoSetCatalog(local + source, matching: ranked, libraryID: libraryID,
                                                    access: access, flag: flag, previews: previews)
                let catalog = try db.selectingCovers(in: groups, libraryID: libraryID, using: ratings, flag: flag)
                if catalog.records.sets != groups.records.sets || catalog.records.members != groups.records.members {
                    DispatchQueue.main.async { [weak self] in self?.browser?.scheduleRatingCheck() }
                }
                return (catalog, PhotoSetWall(catalog, focusing: original), epoch, revision, people, changed)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading -= 1
                guard !flag.value, previews.failed == self.failedPreviews else { return }
                guard let browser = self.browser, browser.setPicker?.id == picking else { return }
                guard picking == nil ? self.valid : self.authorized else { self.invalidate(clearSelection: true); return }
                do {
                    let (catalog, wall, epoch, revision, people, changed) = try work.get()
                    guard try self.browser?.db.photoSetRevision(libraryID) == revision else {
                        self.load(after: after)
                        return
                    }
                    self.revision = revision
                    self.issue = ""
                    self.epoch = epoch
                    self.peopleRevision = people
                    self.resultsChanged = changed
                    self.previewOnline = previews.online
                    if self.catalog == nil {
                        self.catalog = catalog
                        self.coverIndex = wall.focus
                        self.wall = wall
                    } else {
                        let previous = self.organizer
                        self.display(catalog, selecting: previous?.current.id)
                        if let previous, previous.current.photos.map(\.cacheID) == self.organizer?.current.photos.map(\.cacheID) {
                            self.organizer?.selected = previous.selected
                            self.organizer?.anchor = previous.anchor
                            self.organizer?.previewIndex = previous.previewIndex
                        } else if let previous, self.organizer?.current.id == previous.current.id {
                            let visible = Set(self.organizer?.current.photos.map(\.cacheID) ?? [])
                            self.organizer?.selected = previous.selected.intersection(visible)
                        }
                    }
                    if let picking {
                        browser.setPicker?.photos = catalog.allGroups.first { $0.id == picking }?.photos ?? []
                        browser.rebuild(browser.current?.id, at: browser.index, preserveView: true)
                    }
                    self.checkAccess()
                    if self.valid { after?() }
                } catch { self.issue = error.localizedDescription }
            }
        }
    }

    func nextPage() {
        guard paged, wall?.cursor != nil, organizer == nil, loading == 0, valid else { return }
        loadPage(append: true)
    }

    private func loadPage(append: Bool = false, after: (() -> Void)? = nil) {
        guard let browser, !flag.value else { return }
        let request = UUID()
        pageRequest = request
        let source = SetPageSource(browser, access: access, failed: failedPreviews)
        let version = try? source.version(browser.db)
        let previous = append && version == pageVersion ? wall : nil
        let through = max(SetPageSource.pageSize, days.count + (append ? SetPageSource.pageSize : 0))
        loading += 1
        browser.setPageQueue.async { [weak self, flag] in
            let work = Result { try source.read(version, previous: previous, through: through, flag: flag) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.loading -= 1
                guard request == self.pageRequest, !flag.value, let browser = self.browser else { return }
                guard self.authorized else { self.invalidate(clearSelection: true); return }
                do {
                    let (page, current, repaired) = try work.get()
                    if repaired { browser.scheduleRatingCheck() }
                    guard (try? source.version(browser.db)) == current else { self.loadPage(after: after); return }
                    let changed = self.pageVersion != current || previous == nil
                    self.pageVersion = current
                    self.revision = current.edits
                    self.peopleRevision = current.people
                    self.previewOnline = source.previews.online
                    self.issue = ""
                    let focus = self.wall.flatMap { $0.cards.indices.contains(self.coverIndex) ? $0.cards[self.coverIndex].id : nil }
                    self.wall = page
                    if changed {
                        self.coverIndex = page.cards.firstIndex { $0.id == focus } ?? 0
                        self.catalog = nil
                        if let picker = browser.setPicker, picker.covers.tool === self {
                            if page.cards.contains(where: { $0.id == picker.id }) || page.cursor != nil {
                                self.readMembers(id: picker.id)
                            } else { browser.returnToPhotoSets() }
                        } else if let day = self.organizer?.day {
                            if page.days.contains(where: { $0.id == day.id }) { self.readMembers(day: day) }
                            else { self.backToWall() }
                        }
                    }
                    after?()
                } catch SetPageError.outdated {
                    // A prepared day was published during a cold build.
                    self.loadPage(after: after)
                } catch {
                    self.issue = error.localizedDescription
                    if self.wall != nil { self.notify("套图加载失败，请重试") }
                }
            }
        }
    }

    private func readMembers(id: String? = nil, day: PhotoSetDay? = nil) {
        guard let browser, let version = pageVersion, !flag.value else { return }
        let request = UUID()
        opening = request
        let source = SetPageSource(browser, access: access, failed: failedPreviews)
        let ratings = RatingSnapshot(browser.db)
        browser.setPageQueue.async { [weak self, flag] in
            let work = Result { try source.groups(version: version, id: id, day: day?.id, ratings: ratings, flag: flag) }
            DispatchQueue.main.async {
                guard let self, !flag.value, self.opening == request, let browser = self.browser else { return }
                self.opening = nil
                guard self.authorized else { self.invalidate(clearSelection: true); return }
                guard (try? source.version(browser.db)) == version else { self.reloadMembership(); return }
                do {
                    let groups = try work.get()
                    if let id, let group = groups.first {
                        if browser.setPicker?.id == id {
                            browser.setPicker?.photos = group.photos
                            browser.rebuild(browser.current?.id, at: browser.index, preserveView: true)
                        } else if self.valid && self.organizer == nil {
                            browser.pickPhotoSet(group)
                        }
                    } else if let day, self.valid {
                        let records = try browser.db.photoSetRecords(source.libraryID)
                        let others = self.catalog?.allGroups.filter { $0.day != day.date } ?? []
                        let active = others + groups
                        let matched = Set(active.flatMap { $0.photos.map(ratings.corrections.identity) })
                        let catalog = PhotoSetCatalog(allGroups: active, matching: Set(active.map(\.id)),
                                                      matched: matched, records: records)
                        self.catalog = catalog
                        self.organizer = PhotoSetOrganizer(date: day.date, catalog: catalog, selecting: self.organizer?.current.id)
                        browser.needsDisplay = true
                    }
                } catch SetPageError.outdated {
                    if browser.setPicker?.id == id, id != nil { browser.returnToPhotoSets() }
                    self.organizer = nil
                    self.notify("套图信息已更新")
                    self.load()
                } catch { self.notify(error.localizedDescription) }
            }
        }
    }

    func stop() { flag.stop() }

    func failedCover(_ shot: Shot) {
        guard valid, !restoring, failedPreviews.insert(shot.cacheID).inserted else { return }
        if paged, let wall, let card = wall.cards.first(where: { $0.cover.cacheID == shot.cacheID }),
           let day = days.first(where: { day in wall.cards[day.cards].contains { $0.id == card.id } }) {
            refreshDayCover(day)
        } else if !paged { load() }
    }

    private func refreshDayCover(_ day: PhotoSetDay) {
        guard let browser, let version = pageVersion else { return }
        let source = SetPageSource(browser, access: access, failed: failedPreviews)
        let ratings = RatingSnapshot(browser.db)
        browser.setPageQueue.async { [weak self, flag] in
            guard let groups = try? source.groups(version: version, day: day.id, ratings: ratings, flag: flag) else { return }
            let catalog = PhotoSetCatalog(allGroups: groups, matching: Set(groups.map(\.id)), matched: [], records: PhotoSetRecords())
            let changes = PhotoSetWall(catalog, focusing: nil)
            DispatchQueue.main.async {
                guard let self, self.pageVersion == version, self.valid else { return }
                self.wall?.update(changes)
            }
        }
    }

    // Only visible cards may probe a remote file. Keep these probes off
    // both the main queue and the semantic query queue.
    func refreshCovers() {
        checkAccess()
        guard valid, !restoring, loading == 0, !checkingPreviews, let browser else { return }
        if paged {
            guard let version = pageVersion, opening == nil else { return }
            let source = SetPageSource(browser, access: access)
            if let current = try? source.version(browser.db), current != version {
                if current.edits != version.edits { try? refreshSharedSets(libraryID) }
                else { reloadMembership() }
                return
            }
            // Check the small projection header, never every album member
            // or a NAS path on a timer. Unrelated WAL writes do not count.
            checkingPreviews = true
            browser.setPageQueue.async { [weak self, access] in
                let fresh = try? SemanticIndex.hasSetList(in: source.directory, access: access, version: version)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.checkingPreviews = false
                    if fresh == false, self.pageVersion == version, self.loading == 0, self.valid,
                       self.organizer == nil { self.load() }
                }
            }
            return
        }
        guard let catalog else { return }
        // Keep the displayed wall and organizer usable while changed
        // annotations are regrouped. Ignore an unrelated transfer commit.
        if let peopleRevision, let current = try? browser.db.peopleEditRevision(), current != peopleRevision {
            load()
            return
        }
        if previewOnline != browser.online { load(); return }
        var visible = visibleCards
        if let groups, groups.indices.contains(coverIndex) { visible.insert(groups[coverIndex].id) }
        if let organizer { visible.insert(organizer.current.id) }
        let previews = PhotoSetPreviews(browser, failed: failedPreviews)
        let cards = catalog.allGroups.filter {
            !$0.isPending && (visible.contains($0.id) || (!previews.network && catalog.matching.contains($0.id)))
        }
        let corrections = browser.db.identities.corrections
        checkingPreviews = true
        DispatchQueue.global(qos: .utility).async { [weak self, flag, resultsChanged] in
            // The existing per-day fingerprints skip unchanged suggestions,
            // including days unaffected by new faces or image features.
            let refreshed = resultsChanged?() == true
            var lost = [Shot](), recovered = [String]()
            for card in cards where !flag.value {
                if let cover = card.coverPhoto, !previews.available(cover, checkingCover: true) {
                    lost.append(cover)
                }
                for shot in card.photos where card.unavailable.contains(shot.cacheID) &&
                    (card.coverIdentity == nil || corrections.identity(shot) == card.coverIdentity) {
                    if previews.available(shot, checkingCover: true) { recovered.append(shot.cacheID) }
                }
            }
            DispatchQueue.main.async { [lost, recovered] in
                guard let self else { return }
                self.checkingPreviews = false
                guard self.valid, !self.restoring, self.loading == 0,
                      refreshed || !lost.isEmpty || !recovered.isEmpty else { return }
                self.failedPreviews.formUnion(lost.map(\.cacheID))
                self.failedPreviews.subtract(recovered)
                self.load()
            }
        }
    }

    private func invalidate(clearSelection: Bool = false) {
        guard !flag.value else { return }
        stop()
        if clearSelection, let browser {
            let picker = browser.setPicker?.covers.tool === self ? browser.revealSetList() : nil
            picker?.restoreView(in: browser)
            browser.pendingSearch?.stop()
            browser.pendingSearch = nil
            let sameLibrary = browser.photoSetLibraryID == libraryID
            browser.list = sameLibrary && picker == nil ? browser.visibleSetMembers(browser.list) : []
            browser.resultCounts = SearchCounts()
            #if LUMA2
            browser.checkedPhotos = []
            #endif
            browser.updateInspector()
            browser.needsDisplay = true
            // Never expose the picker's wider membership as ordinary search
            // results. A revoked source cannot supply even the entry hits.
            if sameLibrary, picker != nil, browser.photoSetSourceAllowed {
                browser.rebuild { [weak browser] in
                    guard let browser else { return }
                    let allowed = browser.visibleSetMembers(browser.list)
                    if allowed.count != browser.list.count {
                        browser.list = allowed
                        browser.select(browser.index, reset: true)
                    }
                }
            }
        }
        history.removeAll()
        catalog = nil
        organizer = nil
        wall = nil
        issue = "检索结果或分析授权已变化，请返回选片后重新打开套图。"
    }

    private var catalogAllowed: Bool {
        guard let browser, let epoch, let catalog else { return false }
        // The picker and organizer can both reveal members outside the hit list.
        // Recheck the whole catalog with one recycle snapshot, including non-covers.
        let directory = browser.db.directory
        let trash = RecycledCopies(directory: directory)
        guard trash.records.isEmpty || catalog.allGroups.allSatisfy({
            trash.visible($0.photos).count == $0.photos.count
        }) else { return false }
        return (try? SemanticIndex.browsingEpoch(in: directory, access: access)) == epoch
    }

    func beginRestore() { restoring = true }

    func resume() {
        restoring = false
        guard !flag.value, let browser, browser.workspace?.tool === self else { return }
        results = browser.resultGeneration
        checkAccess()
        if !flag.value && revision == nil { load() }
    }

    // A second window can commit just before a rating, undo or batch apply,
    // before the sync callback has had a chance to narrow the selection.
    func checkMembership() -> Bool {
        checkAccess()
        guard let browser, !flag.value, let revision else { return false }
        if (try? browser.db.photoSetRevision(libraryID)) == revision { return true }
        try? refreshSharedSets(libraryID)
        return false
    }

    func refreshPreparedDays() {
        guard valid, organizer == nil, loading == 0 else { return }
        load()
    }

    func refreshSharedSets(_ library: String) throws {
        guard let browser, library == libraryID else { return }
        let current = try browser.db.photoSetRevision(library)
        guard current != revision else { return }
        guard let catalog else {
            if paged { reloadMembership() }
            return
        }
        let updated = try browser.db.photoSetRecords(library)
        guard updated.members == catalog.records.members, updated.sets == catalog.records.sets,
              updated.links == catalog.records.links else { reloadMembership(); return }
        // Receiving our own operation advances the sync revision without
        // changing the day. Preserve its selection and local undo stack.
        revision = current
        if paged, let totals = wall?.totals {
            writePages(PhotoSetWall(totals: totals), groups: [], totals: totals)
        }
    }

    func reloadMembership() {
        // Undo snapshots contain whole days. Never restore a day captured
        // before an edit link changed or another Mac organized the set.
        history.removeAll()
        revision = nil
        if let browser, browser.setPicker?.covers.tool === self {
            // Do not let a stale batch, selection or undo survive the gap
            // before the refreshed, authorized members are available.
            browser.setPicker?.photos = []
            browser.list = []
            browser.resultCounts = SearchCounts()
            browser.select(0, reset: true)
            load()
        } else if valid { load() }
    }

    func checkAccess() {
        guard !flag.value else { return }
        let picking = browser?.setPicker?.covers.tool === self
        guard authorized, paged || catalog == nil || catalogAllowed else { invalidate(clearSelection: true); return }
        if !picking && !valid { invalidate() }
    }

    func organize(_ day: PhotoSetDay) {
        guard !restoring, browser?.workspace?.tool === self else { return }
        checkAccess()
        guard !flag.value, days.contains(where: { $0.id == day.id }) else { return }
        if paged { readMembers(day: day); return }
        guard let catalog else { return }
        organizer = PhotoSetOrganizer(date: day.date, catalog: catalog)
        browser?.needsDisplay = true
    }

    func openGroup(_ id: String) {
        checkAccess()
        guard let catalog, let organizer, organizer.groups.contains(where: { $0.id == id }) else { return }
        self.organizer = PhotoSetOrganizer(date: organizer.day.date, catalog: catalog, selecting: id)
    }

    func preview(_ shot: Shot) {
        checkAccess()
        let index = organizer?.current.photos.firstIndex { $0.cacheID == shot.cacheID }
        organizer?.previewIndex = index
    }

    var previewReferences: [Shot] {
        guard let browser, let organizer, let photo = organizer.viewing,
              let evidence = organizer.current.evidence[photo.cacheID],
              evidence.basis.needsReview || !organizer.current.adjusted.contains(photo.cacheID),
              !evidence.supportingIdentities.isEmpty else { return [] }
        let visible = (catalog?.allGroups ?? []).lazy.flatMap(\.photos)
        return evidence.supportingIdentities.compactMap { id in visible.first { browser.db.identity($0) == id } }
    }

    func stepPreview(_ delta: Int) {
        guard let state = organizer, let i = state.previewIndex else { return }
        let count = state.current.photos.count
        organizer?.previewIndex = (i + delta + count) % count
    }

    func closePreview() { organizer?.previewIndex = nil }

    func toggle(_ shot: Shot, extending: Bool = false) {
        organizer?.toggle(shot, extending: extending)
    }

    func selectAll() {
        guard let state = organizer, state.viewing == nil else { return }
        organizer?.selected = Set(state.current.photos.map(\.cacheID))
    }

    func clearSelection() {
        organizer?.selected = []
        organizer?.anchor = nil
    }

    func acceptRecommendation() {
        if let target = organizer?.recommendedTarget { move(to: target.id) }
    }

    func setCover() {
        checkAccess()
        guard valid, !restoring, let browser, let organizer, let shot = organizer.coverCandidate,
              var updated = catalog, let index = updated.allGroups.firstIndex(where: { $0.id == organizer.current.id })
        else { return }
        guard shot.evidence != nil else { notify("请先核验照片"); return }
        var operation = PhotoSetOperation(moved: [], offset: browser.db.identities.clockOffset)
        let identity = browser.db.identity(shot)
        operation.chooseCover(identity, for: organizer.current, in: updated.records)
        updated.records.apply(operation)
        updated.allGroups[index].coverIdentity = identity
        if !organizer.current.unavailable.contains(shot.cacheID) { updated.allGroups[index].displayCover(shot) }
        commit(operation, updated: updated, selecting: organizer.current.id, message: "已更换封面")
    }

    func split() {
        checkAccess()
        guard let organizer, organizer.canSplit else { return }
        let target = SemanticPhotoSet(id: hashName(UUID().uuidString), day: organizer.current.day, photos: [], isPending: false)
        move(organizer.selected, from: organizer.current, to: target)
    }

    func merge(into id: String) {
        checkAccess()
        guard let organizer, !organizer.current.isPending, organizer.selected.isEmpty,
              let target = organizer.destinations.first(where: { $0.id == id }) else { return }
        let source = organizer.current
        move(Set(source.photos.map(\.cacheID)), from: source, to: target)
    }

    func move(to id: String?) {
        checkAccess()
        guard let organizer, !organizer.selected.isEmpty else { return }
        let source = organizer.current
        let destination: SemanticPhotoSet
        if let id {
            guard let target = organizer.destinations.first(where: { $0.id == id }) else { return }
            destination = target
        } else {
            guard !source.isPending else { return }
            destination = organizer.groups.first(where: \.isPending) ??
                SemanticPhotoSet(id: "pending:" + libraryID + ":" + organizer.day.id,
                                 day: source.day, photos: [], isPending: true)
        }
        move(organizer.selected, from: source, to: destination)
    }

    private func move(_ selected: Set<String>, from source: SemanticPhotoSet, to destination: SemanticPhotoSet) {
        guard valid, !restoring, let browser, let catalog else { return }
        // Unknown-day browsing may expose names or temporary rating keys.
        // Only an explicit edit resolves the selected versions, never a cold
        // wall load. Rebuild first: EXIF, copies and placement may now differ.
        let intended = source.photos.filter { selected.contains($0.cacheID) }
        if intended.contains(where: { $0.evidence == nil }) {
            guard source.isPending, intended.allSatisfy(\.canRate) else {
                notify("照片暂时无法核验，请刷新后重试")
                return
            }
            let observed = revision
            notify("正在核验所选照片…")
            browser.withIdentified(intended) { [weak self] verified in
                guard let self, !self.flag.value, browser.workspace?.tool === self else { return }
                self.results = browser.resultGeneration
                guard self.organizer?.current.id == source.id, self.organizer?.selected == selected,
                      self.revision == observed else { self.load(); return }
                let identities = Set(verified.map(browser.db.identity))
                self.load { [weak self] in
                    guard let self, self.revision == observed, let catalog = self.catalog,
                          let pending = catalog.allGroups.first(where: { group in
                              group.isPending && Set(group.photos.map(browser.db.identity)).isSuperset(of: identities)
                          }), var state = PhotoSetOrganizer(date: pending.day, catalog: catalog, selecting: pending.id)
                    else { self?.notify("核验后日期或归属已变化，请重新核对"); return }
                    state.selected = Set(pending.photos.filter { identities.contains(browser.db.identity($0)) }.map(\.cacheID))
                    self.organizer = state
                    if destination.photos.isEmpty { self.split() }
                    else { self.move(to: destination.id) }
                }
            } unavailable: { [weak self] in self?.notify("照片已变化或暂时无法核验，请刷新后重试") }
            return
        }
        let moved = source.movingSelection(selected, db: browser.db)
        var operation = PhotoSetOperation(moved: moved.manual, offset: browser.db.identities.clockOffset)
        let updated = catalog.moving(from: source, to: destination, selected: moved.photos,
                                     db: browser.db, operation: &operation)
        let focus = updated.allGroups.contains { $0.id == source.id } ? source.id : destination.id
        let name = updated.allGroups.first(where: { $0.id == destination.id })?.name ?? destination.name
        commit(operation, updated: updated, selecting: focus, message: "\(moved.photos.count) 张已移入" + name)
    }

    private func notify(_ message: String) {
        notice = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            if self?.notice == message { self?.notice = "" }
        }
    }

    func commit(_ operation: PhotoSetOperation, updated: PhotoSetCatalog, selecting id: String, message: String) {
        guard valid, !restoring, let browser, let catalog, let organizer else { return }
        do {
            try browser.db.commitPhotoSet(operation, library: libraryID)
            revision = revision.map { $0 + 1 }
            browser.scheduleRatingCheck()
            history.append(PhotoSetUndo(operation, from: organizer.current, catalog: catalog))
            if history.count > 50 { history.removeFirst() }
            display(updated, selecting: id)
            notify(message)
        } catch { notify(error.localizedDescription) }
    }

    func undo() {
        checkAccess()
        guard canUndo, valid, let browser, let catalog, let entry = history.last else { return }
        do {
            let (updated, inverse) = try entry.restoring(catalog, offset: browser.db.identities.clockOffset)
            try browser.db.commitPhotoSet(inverse, library: libraryID)
            revision = revision.map { $0 + 1 }
            browser.scheduleRatingCheck()
            history.removeLast()
            display(updated, selecting: organizer?.day.date == entry.day ? entry.group : organizer?.current.id)
            notify((entry.day ?? "日期未知") + " 已撤销上次调整")
        } catch { notify("无法撤销 · " + error.localizedDescription) }
    }

    private func display(_ updated: PhotoSetCatalog, selecting id: String?) {
        let focused = wall.flatMap { $0.cards.indices.contains(coverIndex) ? $0.cards[coverIndex].id : nil }
        let changes = PhotoSetWall(updated, focusing: paged ? nil : original)
        catalog = updated
        if paged, var page = wall {
            page.update(changes)
            wall = page
            writePages(changes, groups: updated.allGroups, totals: page.totals)
        } else { wall = changes }
        coverIndex = wall?.cards.firstIndex(where: { $0.id == focused }) ?? changes.focus
        if let day = organizer?.day {
            organizer = PhotoSetOrganizer(date: day.date, catalog: updated, selecting: id)
        }
    }

    private func writePages(_ changes: PhotoSetWall, groups: [SemanticPhotoSet], totals: PhotoSetTotals) {
        guard let browser, let prior = pageVersion, let revision else { return }
        let current = SetPageVersion(scope: prior.scope, edits: revision, people: prior.people, recycle: prior.recycle)
        pageVersion = current
        let directory = browser.db.directory, corrections = browser.db.identities.corrections
        browser.setPageQueue.async { [access] in
            // The edit journal is authoritative. If another device won
            // this race the next page request rebuilds from that journal.
            guard let index = try? SemanticIndex(directory: directory) else { return }
            try? index.saveSetList(changes, groups: groups, version: current,
                                   generation: index.setListGeneration(), access: access, corrections: corrections,
                                   flag: StopFlag(), replacing: prior, totals: totals)
        }
    }

    func backToWall() {
        opening = nil
        organizer = nil
        browser?.needsDisplay = true
    }

    func escape() {
        guard let state = organizer else { leave(); return }
        if state.viewing != nil { closePreview() }
        else if !state.selected.isEmpty { clearSelection() }
        else { backToWall() }
    }

    func activate(_ i: Int) {
        guard organizer == nil, !restoring, revision != nil, let browser, browser.workspace?.tool === self else { return }
        checkAccess()
        guard let wall, wall.cards.indices.contains(i), !flag.value else { return }
        coverIndex = i
        if paged { readMembers(id: wall.cards[i].id) }
        else { browser.pickPhotoSet(wall.groups[i]) }
    }

    func leave() {
        guard let browser, browser.workspace?.tool === self else { return }
        browser.closeWorkspace()
    }

    private func verticalMove(from index: Int, by delta: Int, columns: Int) -> Int {
        let rows = days.flatMap { day in
            stride(from: day.cards.lowerBound, to: day.cards.upperBound, by: columns).map {
                $0..<min($0 + columns, day.cards.upperBound)
            }
        }
        guard let row = rows.firstIndex(where: { $0.contains(index) }), rows.indices.contains(row + delta)
        else { return index }
        let target = rows[row + delta]
        return min(target.upperBound - 1, target.lowerBound + index - rows[row].lowerBound)
    }

    func handle(_ event: NSEvent) -> Bool {
        guard let browser, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if event.keyCode == 53 { escape(); return true }
        if organizer != nil {
            if event.keyCode == 123 { stepPreview(-1) }
            if event.keyCode == 124 { stepPreview(1) }
            return true
        }
        guard let groups = wall?.cards, !groups.isEmpty else { return false }
        let index = coverIndex
        let step = WallLayout(browser.bounds.width).columns
        let next: Int
        switch event.keyCode {
        case 123: next = index - 1
        case 124: next = index + 1
        case 126, 125: next = verticalMove(from: index, by: event.keyCode == 126 ? -1 : 1, columns: step)
        case 36, 76: if !event.isARepeat { activate(index) }; return true
        default: return false
        }
        coverIndex = min(max(0, next), groups.count - 1)
        return true
    }
}

private struct WallLayout {
    let width, gap, cardWidth: CGFloat
    let columns: Int
    init(_ viewport: CGFloat) {
        let margin = min(48, max(18, viewport * 0.03))
        width = max(1, min(1460, viewport - 2 * margin))
        gap = viewport < 740 ? 10 : 18
        let minimum: CGFloat = viewport < 1000 ? 208 : 266
        columns = viewport < 740 ? (viewport < 410 ? 1 : 2) : max(1, Int((width + gap) / (minimum + gap)))
        cardWidth = (width - CGFloat(columns - 1) * gap) / CGFloat(columns)
    }
}

private struct DayLine: View {
    let day: PhotoSetDay
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(day.title).font(.system(size: 16, weight: .semibold))
                ViewThatFits(in: .horizontal) {
                    Text("\(day.cards.count) 套 · \(day.total) 张")
                    Text("\(day.cards.count) 套")
                }.foregroundStyle(.secondary)
                Rectangle().fill(hovered ? Color(nsColor: gold).opacity(0.5) : Color.primary.opacity(0.16))
                    .frame(height: 1)
                if day.pending > 0 { Text("\(day.pending) 张待整理").foregroundStyle(.secondary) }
                HStack(spacing: 5) {
                    Text(day.date == nil ? "整理照片" : "整理当天")
                    Image(systemName: "arrow.right")
                }.fontWeight(.medium).foregroundStyle(Color(nsColor: gold))
            }
            .lineLimit(1).monospacedDigit().padding(.horizontal, 5).frame(height: 40)
            .background(Color(nsColor: gold).opacity(hovered ? 0.07 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovered = $0 }
    }
}

private struct SetCard: View, Equatable {
    let pipeline: Pipeline
    let group: PhotoSetCard
    let width: CGFloat
    let selected: Bool
    let session: PhotoSetSession
    let index: Int
    @State private var hovered = false

    static func == (lhs: SetCard, rhs: SetCard) -> Bool {
        let a = lhs.group, b = rhs.group
        return lhs.session === rhs.session && lhs.index == rhs.index && lhs.width == rhs.width &&
            lhs.selected == rhs.selected && a.id == b.id && a.total == b.total &&
            a.name == b.name && a.timeRange == b.timeRange && a.cover.cacheID == b.cover.cacheID &&
            a.previews.elementsEqual(b.previews) { $0.cacheID == $1.cacheID }
    }

    var body: some View {
        let height = width * 1.02
        let strip = (height - 3) * 0.23
        let outline = RoundedRectangle(cornerRadius: 11)
        Button(action: { session.activate(index) }) {
            VStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    WorkspaceThumbnail(pipeline: pipeline, shot: group.cover, fill: true, onFailure: session.failedCover)
                        .frame(width: width, height: height - strip - 3)
                    HStack(spacing: 3) {
                        ForEach(group.previews, id: \.cacheID) { photo in
                            WorkspaceThumbnail(pipeline: pipeline, shot: photo, fill: true)
                                .frame(width: (width - 9) / 4, height: strip)
                        }
                    }.frame(height: strip)
                }
                .background(Color.white.opacity(0.06))
                .overlay(alignment: .topTrailing) {
                    Text("\(group.total) 张").font(.system(size: 12, weight: .medium))
                        .monospacedDigit().foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6)).padding(11)
                }
                .clipShape(outline)
                .overlay(outline.strokeBorder(Color(nsColor: gold).opacity(selected || hovered ? 1 : 0), lineWidth: 2))
                HStack {
                    Text(group.name).font(.system(size: width < 220 ? 14 : 16, weight: .semibold))
                        .foregroundStyle(selected ? Color(nsColor: gold) : .primary)
                    Spacer(minLength: 0)
                    Text(group.timeRange).monospacedDigit().foregroundStyle(.secondary)
                }.padding(.horizontal, 3).lineLimit(1)
            }
            .frame(width: width).padding(.bottom, 4)
            .background(Color.white.opacity(hovered ? 0.035 : 0), in: RoundedRectangle(cornerRadius: 11))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityLabel("\(group.name)，\(group.total) 张，\(group.timeRange)")
        .accessibilityHint("进入选片")
        .onAppear { session.visibleCards.insert(group.id) }
        .onDisappear { session.visibleCards.remove(group.id) }
    }
}

private struct PhotoSetPanel: View {
    let pipeline: Pipeline
    @ObservedObject var session: PhotoSetSession

    private func header(_ wall: PhotoSetWall) -> some View {
        let count = wall.totals.days, pending = wall.totals.pending
        return HStack(alignment: .firstTextBaseline) {
            Text(session.entry == .library ? "全部套图" : "搜索结果").font(.system(size: 26, weight: .semibold))
            Button("撤销", systemImage: "arrow.uturn.backward", action: session.undo)
                .disabled(!session.canUndo).help("撤销上次调整 ⌘Z")
            Spacer()
            ViewThatFits(in: .horizontal) {
                Text("\(count) 个拍摄日　·　\(wall.totals.sets) 套　·　\(wall.count) 张　·　\(pending) 张待整理")
                Text("\(wall.totals.sets) 套 · \(wall.count) 张 · \(pending) 张待整理")
            }.foregroundStyle(.secondary).monospacedDigit()
                .accessibilityValue("已加载 \(wall.cards.count) 套")
        }.padding(.bottom, 16)
    }

    private func grid(_ wall: PhotoSetWall) -> some View {
        let focus = session.coverIndex
        return GeometryReader { geometry in
            let layout = WallLayout(geometry.size.width)
            let column = GridItem(.fixed(layout.cardWidth), spacing: layout.gap)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        header(wall)
                        LazyVGrid(columns: Array(repeating: column, count: layout.columns), spacing: 18) {
                            ForEach(wall.days) { day in
                                Section {
                                    ForEach(day.cards, id: \.self) { i in
                                        SetCard(pipeline: pipeline, group: wall.cards[i], width: layout.cardWidth,
                                                selected: i == focus, session: session, index: i).equatable().id(i)
                                    }
                                } header: {
                                    DayLine(day: day) { session.organize(day) }.id(day.id)
                                        .onAppear {
                                            if wall.days.suffix(2).contains(where: { $0.id == day.id }) { session.nextPage() }
                                        }
                                }
                            }
                            if let cursor = wall.cursor {
                                Section {
                                    if !session.issue.isEmpty {
                                        Button("重试加载更多", action: session.nextPage).padding()
                                    } else {
                                        ProgressView().controlSize(.small).padding().id("next-" + cursor)
                                            .onAppear(perform: session.nextPage)
                                    }
                                }
                            }
                        }
                    }
                    .frame(width: layout.width)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24).padding(.bottom, 70)
                }
                .onAppear { if focus > 0 { proxy.scrollTo(focus, anchor: .center) } }
                .onChange(of: focus) { _, position in
                    if session.organizer == nil { proxy.scrollTo(position) }
                }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let wall = session.wall {
                if wall.days.isEmpty {
                    if session.entry == .search {
                        ContentUnavailableView("没有匹配的套图", systemImage: "square.stack",
                            description: Text("请调整搜索条件，或从顶部「套图」查看全部套图。"))
                    } else {
                        ContentUnavailableView("暂无套图", systemImage: "square.stack",
                            description: Text("有可用的搜索特征后，照片会按拍摄日自动整理。"))
                    }
                } else {
                    grid(wall)
                        .opacity(session.organizer == nil ? 1 : 0)
                        .allowsHitTesting(session.organizer == nil)
                        .accessibilityHidden(session.organizer != nil)
                        .overlay {
                            if let organizer = session.organizer {
                                PhotoSetOrganizerPanel(pipeline: pipeline, session: session, organizer: organizer)
                            }
                        }
                }
            } else if session.issue.isEmpty {
                ProgressView("正在读取套图…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("套图暂不可用", systemImage: "square.stack")
                } description: { Text(session.issue) } actions: { Button("返回逐张浏览", action: session.leave) }
            }
        }
        .background(Color(nsColor: bg))
        .overlay(alignment: .top) {
            if !session.notice.isEmpty {
                Text(session.notice).foregroundStyle(.black).padding(.vertical, 8).padding(.horizontal, 16)
                    .background(Color(nsColor: gold), in: RoundedRectangle(cornerRadius: 9))
                    .padding(.top, 8).allowsHitTesting(false)
            }
        }
        .onExitCommand(perform: session.escape)
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in session.refreshCovers() }
    }
}

extension Browser {
    fileprivate var hasPhotoSetStarFilter: Bool { filter.usesRating || photoSearch.usesRating }

    func showPhotoSets(_ entry: PhotoSetSession.Entry = .library) {
        if setPicker != nil { returnToPhotoSets(); return }
        guard entry == .library || !searching, !transfers.busy, !clearingAnalysis else { toast("请等待当前任务完成"); return }
        do {
            let session = try PhotoSetSession(self, entry: entry)
            openWorkspace("按套图浏览", tool: session, PhotoSetPanel(pipeline: pipe, session: session))
            session.load()
        } catch { toast(error.localizedDescription) }
    }
}
