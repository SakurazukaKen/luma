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
        return PeopleFilter(source: source, version: "", selection: selection, matches: nil, needsRefresh: true)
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
    var needsRefresh = false
    var issue: String?

    var title: String {
        if let issue { return issue }
        guard matches != nil else { return needsRefresh ? "正在核对人物…" : "人物筛选已失效" }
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
    func resolve(in directory: PeopleDirectory, version: String, source: PeopleSource,
                 photos: [Shot], flag: StopFlag, refreshing: Bool = false) throws -> PeopleFilter {
        var current = self
        let updated: [PeopleGroup]?
        if let local = directory as? LocalPeople {
            updated = try groups.map(local.currentGroup)
        } else if refreshing, let nas = directory as? NASPeople {
            updated = try nas.currentGroups(groups, version: version, flag: flag)
        } else { updated = nil }
        if let updated {
            var seen = Set<String>()
            current.groups = []
            current.excluded = []
            for (old, item) in zip(groups, updated) {
                if excluded.contains(old.id) { current.excluded.insert(item.id) }
                if seen.insert(item.id).inserted { current.groups.append(item) }
            }
            let required = Set(zip(groups, updated).compactMap { excluded.contains($0.0.id) ? nil : $0.1.id })
            if !required.isDisjoint(with: current.excluded) {
                return PeopleFilter(source: source, version: version, selection: self, matches: nil,
                                    issue: "包含与排除的人物已合并，请修正人物条件")
            }
            if mode == .all && current.included.count < included.count {
                return PeopleFilter(source: source, version: version, selection: self, matches: nil,
                                    issue: "同框人物已合并，请修正人物条件")
            }
        }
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
        peopleCache?.clear()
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

    func refreshFaceResults() {
        peopleCache?.clear()
        guard peopleFilter != nil, !clearingAnalysis else { return }
        peopleFilter?.needsRefresh = true
        guard sharedSync == nil else { return }
        rebuild(current?.id, at: index, preserveView: true)
    }

    func localFacesChanged() {
        peopleCache?.clear()
        if let draft = searchSession?.people, draft.source == .local { draft.invalidate() }
        if peopleFilter?.source == .local { invalidatePeople() }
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
