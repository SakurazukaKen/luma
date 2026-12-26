#if LUMA2
import Foundation

enum PeopleSource: String, Codable { case local = "本机", nas = "NAS" }

extension PeopleGroup {
    var title: String {
        if !name.isEmpty { return name }
        if cover.shot == nil, let number { return "人物 \(number)" }
        return "未命名"
    }
}

// Prefer the following item in a tie. The photo being inspected and the
// first item visible in each scroll view may be three different anchors.
struct PeoplePositions {
    let before: [String]
    private let indices: [String: Int]

    init(_ before: [String], _ after: [String]) {
        self.before = before
        indices = Dictionary(after.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func nearest(to first: Int) -> Int? {
        guard before.indices.contains(first) else { return nil }
        for distance in 0..<max(first + 1, before.count - first) {
            if first + distance < before.count, let found = indices[before[first + distance]] { return found }
            if distance > 0, first >= distance, let found = indices[before[first - distance]] { return found }
        }
        return nil
    }

    func offset(_ offset: CGFloat, step: CGFloat, columns: Int = 1) -> CGFloat {
        let first = min(before.count - 1, max(0, Int(offset / step)) * columns)
        guard let index = nearest(to: first) else { return offset }
        return max(0, offset + CGFloat(index / columns - first / columns) * step)
    }
}

struct PeopleSelection {
    var groups = [PeopleGroup]()
    var mode = PeopleMode.all
    var excluded = Set<String>()
    var included: [PeopleGroup] { groups.filter { !excluded.contains($0.id) } }
}

// Only stable references go into the album. Recheck the current names,
// member visibility and allowed copies each time it opens.
struct SavedPeople: Codable {
    let source: PeopleSource
    let ids: [String]
    let excluded: Set<String>
    let mode: PeopleMode
    let anchors: [String]

    init(_ filter: PeopleFilter) {
        source = filter.source
        ids = filter.selection.groups.map(\.id)
        excluded = filter.selection.excluded
        mode = filter.selection.mode
        anchors = filter.selection.groups.map { $0.cover.id }
    }

    var filter: PeopleFilter {
        let groups = zip(ids, anchors).map { id, anchor in
            PeopleGroup(id: id, name: "", count: 0, cover: PeopleFace(id: anchor, frame: "", box: [], shot: nil))
        }
        let selection = PeopleSelection(groups: groups, mode: mode, excluded: excluded)
        return PeopleFilter(source: source, version: "", selection: selection, matches: nil, refresh: .copies)
    }
}

struct PeopleFilter {
    let source: PeopleSource
    let version: String
    let selection: PeopleSelection
    let matches: PeopleMatches?
    // A permission refresh hides all old results. Retain only the viewing
    // position and explicit checks until the same frames qualify again.
    struct Position {
        let photo: Shot?
        let checked: [Shot]
        let zoom: Bool
        let offset: NSPoint
        let gridY, stripX: CGFloat

        init(_ browser: Browser) {
            photo = browser.current
            checked = browser.list.filter { browser.checkedPhotos.contains($0.cacheID) }
            zoom = browser.zoom
            offset = browser.offset
            gridY = browser.gridY
            stripX = browser.stripX
        }
    }
    var suspended: Position?
    enum Refresh { case directory, copies }
    var refresh: Refresh?
    var issue: String?

    // A new name or cover changes a label but does not change a search.
    // Compare membership, including exclusions, even when counts are equal.
    func updating(_ current: [String: PeopleGroup], in directory: PeopleDirectory, version: String,
                  photos: [Shot], flag: StopFlag) throws -> PeopleFilter {
        if let missing = selection.groups.first(where: { current[$0.id] == nil }) {
            return PeopleFilter(source: source, version: version, selection: selection, matches: nil,
                                issue: "请核对「\(missing.title)」的归属并修正人物条件")
        }
        let next = selection.following(selection.groups.compactMap { current[$0.id] })
        if let issue = next.issue {
            return PeopleFilter(source: source, version: version, selection: selection, matches: nil, issue: issue)
        }
        if let matches, selection.groups.allSatisfy({ group in
            guard let updated = current[group.id], let stamp = group.membership else { return false }
            return stamp == updated.membership && group.id == updated.id
        }) {
            return PeopleFilter(source: source, version: version, selection: next.selection, matches: matches)
        }
        return try next.selection.resolve(in: directory, version: version, source: source, photos: photos, flag: flag)
    }

    var title: String {
        if let issue { return issue }
        guard matches != nil else { return refresh != nil ? "正在核对人物…" : "人物筛选已失效" }
        let names = selection.groups.prefix(2).map { (selection.excluded.contains($0.id) ? "排除 " : "") + $0.title }
        let extra = selection.groups.count > 2 ? " 等 \(selection.groups.count) 人" : ""
        return names.joined(separator: selection.mode == .all ? " + " : " / ") + extra
    }

    var detail: String {
        if let issue { return issue }
        guard let matches else { return "请重新选择人物或清除筛选" }
        let absent = matches.total - matches.represented
        return absent > 0 ? "\(absent) 张未载入" : ""
    }
}

extension PeopleSelection {
    func following(_ updated: [PeopleGroup]) -> (selection: Self, issue: String?) {
        var current = PeopleSelection(mode: mode)
        var seen = Set<String>(), required = Set<String>()
        for (old, item) in zip(groups, updated) {
            if excluded.contains(old.id) { current.excluded.insert(item.id) }
            else { required.insert(item.id) }
            if seen.insert(item.id).inserted { current.groups.append(item) }
        }
        if !required.isDisjoint(with: current.excluded) {
            return (self, "包含与排除的人物已合并，请修正人物条件")
        }
        if mode == .all && current.included.count < included.count {
            return (self, "同框人物已合并，请修正人物条件")
        }
        return (current, nil)
    }

    func resolve(in directory: PeopleDirectory, version: String, source: PeopleSource,
                 photos: [Shot], flag: StopFlag, refreshing: Bool = false) throws -> PeopleFilter {
        let updated: [PeopleGroup]
        var version = version
        if !refreshing, let nas = directory as? NASPeople, nas.liveReferences {
            (updated, version) = try nas.references(groups, version: nil, flag: flag)
        } else {
            updated = try directory.currentGroups(groups, version: version, flag: flag, refreshing: refreshing)
        }
        let next = following(updated)
        if let issue = next.issue {
            return PeopleFilter(source: source, version: version, selection: self, matches: nil, issue: issue)
        }
        let current = next.selection
        let ids = current.included.map(\.id)
        var result = try ids.isEmpty
            ? PeopleMatches(cacheIDs: Set(photos.lazy.map(\.cacheID)), total: 0, represented: 0)
            : directory.search(groups: ids, mode: mode, version: version, flag: flag)
        if !current.excluded.isEmpty {
            let hidden = try directory.search(groups: current.excluded.sorted(), mode: .any, version: version, flag: flag)
            result = PeopleMatches(cacheIDs: result.cacheIDs.subtracting(hidden.cacheIDs),
                                   total: result.total, represented: result.represented)
        }
        return PeopleFilter(source: source, version: version, selection: current, matches: result)
    }
}

extension UnifiedLibrary {
    // Recounting ratings does not change the eligible copies of a face.
    func samePeopleCopies(as previous: UnifiedLibrary) -> Bool {
        func same(_ left: Shot, _ right: Shot) -> Bool {
            left.id == right.id && left.files == right.files && left.frameVersion == right.frameVersion &&
            left.sharedRevision == right.sharedRevision && left.inheritedAIExclusion == right.inheritedAIExclusion &&
            left.browseVersion == right.browseVersion && left.evidence == right.evidence
        }
        return peopleCorrections == previous.peopleCorrections && browseOnly == previous.browseOnly &&
            local.photos.elementsEqual(previous.local.photos, by: same) &&
            source.photos.elementsEqual(previous.source.photos, by: same)
    }
}

extension Browser {
    func refreshPeople(_ filter: PeopleFilter, flag: StopFlag, then: @escaping () -> Void) {
        let load = peopleLibrary(), make = PeopleSession.directory(ratingPeer)
        let path = root, generation = peopleAccessGeneration, revision = db.identities.corrections.events.count
        let cache = peopleCache ?? PeopleCache()
        peopleCache = cache
        cache.clear()
        cache.queue.async { [weak self] in
            let result = Result { () throws -> PeopleFilter in
                try flag.checkpoint()
                let library = try load()
                let directory = try make(filter.source, library, flag, false)
                let page = try directory.list(q: "", offset: 0, limit: 1, version: nil, flag: flag)
                if filter.refresh == .directory, filter.matches != nil {
                    let references = try directory.groupsByPriorID(filter.selection.groups, rows: [],
                                                                  version: page.version, flag: flag)
                    return try filter.updating(references, in: directory, version: page.version, photos: library.photos, flag: flag)
                }
                return try filter.selection.resolve(in: directory, version: page.version, source: filter.source,
                                                     photos: library.photos, flag: flag, refreshing: true)
            }
            DispatchQueue.main.async {
                guard let self, self.pendingSearch === flag else { return }
                if case .success(let updated) = result, self.root == path, self.peopleAccessGeneration == generation,
                   self.db.identities.corrections.events.count == revision,
                   self.sharedSync == nil, !self.clearingAnalysis {
                    self.peopleFilter = updated
                    self.peopleFilter?.suspended = filter.suspended
                    self.searchSession?.people.followUpdate(from: filter, to: updated)
                } else {
                    self.peopleFilter = PeopleFilter(source: filter.source, version: "", selection: filter.selection,
                                                     matches: nil, issue: "人物筛选暂不可用，请刷新或修正条件")
                }
                then()
            }
        }
    }

    func applyPeople(_ filter: PeopleFilter?, search: PhotoSearch, semantic: SemanticQuery? = nil, grouped: Bool = false) {
        peopleFilter = filter
        applySearch(search, semantic: semantic, grouped: grouped, preservingPeople: true)
    }

    func invalidatePeople() {
        guard let previous = peopleFilter, previous.matches != nil else { return }
        peopleFilter = PeopleFilter(source: previous.source, version: "", selection: previous.selection, matches: nil,
                                    suspended: PeopleFilter.Position(self))
        rebuild()
    }

    func peopleAccessChanged() {
        peopleAccessGeneration = UUID()
        NotificationCenter.default.post(name: FaceCheck.accessChanged, object: self)
        pairedPeopleLibrary = nil
        peopleCache?.clear(revoke: true)
        let active = workspace?.tool as? PeopleSession
        active?.accessChanged()
        if let draft = searchSession?.people, draft !== active { draft.accessChanged() }
        invalidatePeople()
    }

    func resumePeopleAfterSync() {
        let active = workspace?.tool as? PeopleSession
        active?.resumeAfterSync()
        if let draft = searchSession?.people, draft !== active { draft.resumeAfterSync() }
    }

    var peopleSearch: PeopleSession? {
        if let tool = workspace?.tool as? PeopleSession, !tool.managing { return tool }
        return searchSession?.people
    }

    func remoteFacesChanged(_ version: String) {
        if let draft = peopleSearch, draft.source == .nas, draft.hasDirectory, !checkingPeopleInventory {
            draft.updateDirectory(remote: version)
        } else if let filter = peopleFilter, filter.source == .nas, filter.version != version {
            refreshFaceResults(.directory)
        } else if checkingPeopleInventory, peopleSearch?.source == .nas {
            peopleSearch?.updateDirectory(remote: version)
        }
    }

    func refreshFaceResults(_ reason: PeopleFilter.Refresh = .copies) {
        peopleCache?.clear()
        guard peopleFilter != nil, !clearingAnalysis else { return }
        if peopleFilter?.refresh != .copies { peopleFilter?.refresh = reason }
        guard sharedSync == nil else { return }
        rebuild(current?.id, at: index, preserveView: true)
    }

    func localFacesChanged() {
        peopleCache?.clear()
        if let draft = peopleSearch, draft.source == .local {
            draft.updateDirectory()
        } else if peopleFilter?.source == .local { refreshFaceResults() }
    }

    func showFaceManagement() {
        let session = PeopleSession(self, managing: true)
        openWorkspace("全部人脸管理", tool: session, PeopleManager(session: session))
        session.start()
    }

    func showPeopleDirectory() {
        let draft = searchPanel != nil ? searchSession?.people : nil
        let session = draft ?? PeopleSession(self)
        openWorkspace("人物", tool: session, PeopleManager(session: session))
        session.start()
    }

    func showPeopleMatches(_ matches: PeopleFilter) {
        closeWorkspace(forSelection: true)
        openInspector(nil)
        if !singlePhoto {
            stopSourceNavigation()
            if !unified || onMac { cancelWarm(); history.removeAll() }
            unified = true
            onMac = false
            day = nil
            locationFilter = .all
            filter = .all
            pipe.source = root
        }
        applyPeople(matches, search: PhotoSearch())
    }
}
#endif
