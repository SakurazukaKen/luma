import Foundation

enum PhotoRule: Codable, Equatable {
    case text(String), filename(String), path(String), camera(String), lens(String)
    case model(String), work(String), character(String), costume(String), together(String)
    case hair(String), clothing(String), iris(String), pose(String)
    case pitch(CameraGeometry.Pitch), background(String)
    case day(String?, String?), stars(Int?, Int?)
    case focalLength(Double?, Double?), equivalent(Double?, Double?)

    func matches(_ shot: Shot, stars: Int?, sharedRoot: String?, scene: SceneMarks?) -> Bool? {
        func within<T: Comparable>(_ value: T?, _ lower: T?, _ upper: T?) -> Bool? {
            guard let value else { return nil }
            return (lower ?? value) <= value && value <= (upper ?? value)
        }
        func prefix() -> String {
            if shot.sharedRevision != nil, let root = sharedRoot, !root.isEmpty {
                if shot.folder == root { return "" }
                if shot.folder.hasPrefix(root + "/") { return String(shot.folder.dropFirst(root.count + 1)) + "/" }
            }
            return shot.folder + "/"
        }
        switch self {
        case .model, .work, .character, .costume, .together, .hair, .clothing, .iris, .pose: return nil
        case .pitch(let value): return scene?.pitch.map { $0 == value }
        case .background(let name): return scene?.matchesBackground(name)
        case .text(let text): return shot.files.contains { (prefix() + $0).localizedCaseInsensitiveContains(text) }
        case .lens(let text): return shot.capture?.lens?.localizedCaseInsensitiveContains(text)
        case .filename(let text): return shot.files.contains { $0.localizedCaseInsensitiveContains(text) }
        case .path(let text): return prefix().localizedCaseInsensitiveContains(text)
        case .camera(let text): return shot.capture?.camera?.localizedCaseInsensitiveContains(text)
        case .day(let a, let b): return within(shot.capture?.day, a, b)
        case .stars(let a, let b): return within(stars, a, b)
        case .focalLength(let a, let b): return within(shot.capture?.focalLength, a, b)
        case .equivalent(let a, let b): return within(shot.capture?.equivalent, a, b)
        }
    }
}

struct PhotoSearch: Codable, Equatable {
    var include = [PhotoRule]()
    var exclude = [PhotoRule]()
    var any = false
    var collection: String?
    var candidates: Bool?

    var isEmpty: Bool { include.isEmpty && exclude.isEmpty && collection == nil }

    var title: String {
        if let collection {
            let count = include.count + exclude.count
            return PhotoCollection.title(collection) + (count == 0 ? "" : " · \(count) 项筛选条件")
        }
        if include.count == 1, exclude.isEmpty, case .text(let text) = include[0] { return text }
        return "\(include.count + exclude.count) 项筛选条件"
    }

    var usesRating: Bool {
        (include + exclude).contains { if case .stars = $0 { return true }; return false }
    }

    var usesScene: Bool {
        (include + exclude).contains {
            switch $0 {
            case .pitch, .background: return true
            default: return false
            }
        }
    }

    func matches(_ shot: Shot, ratings: RatingSnapshot, sharedRoot: String?, people: PersonIndex? = nil) -> Bool {
        matcher(ratings: ratings, sharedRoot: sharedRoot, people: people)(shot, ratings.knownStars(shot))
    }

    // Callers with only a star value have no observation of scene tags.
    func matches(_ shot: Shot, stars: Int?, sharedRoot: String? = nil, people: PersonIndex? = nil) -> Bool {
        matcher(ratings: nil, sharedRoot: sharedRoot, people: people)(shot, stars)
    }

    // Partition person rules once per query. They must be evaluated together
    // on the same subject, while metadata applies to the individual copy.
    fileprivate func matcher(ratings: RatingSnapshot?, sharedRoot: String?, people: PersonIndex?) -> (Shot, Int?) -> Bool {
        if include.isEmpty && exclude.isEmpty { return { _, _ in true } }
        let omit = exclude.compactMap(\.person), positive = include.compactMap(\.person)
        let rejected = exclude.filter { $0.person == nil }, required = include.filter { $0.person == nil }
        let alternatives = any && !include.isEmpty
        let sceneRatings = usesScene ? ratings : nil
        return { shot, stars in
            let scene = sceneRatings.map { SceneMarks($0, on: shot) }
            // Unknown observations cannot satisfy negative conditions either.
            if !omit.isEmpty && people?.matches(omit, on: shot, any: false, candidates: candidates == true, excluded: true) != true { return false }
            for rule in rejected {
                guard rule.matches(shot, stars: stars, sharedRoot: sharedRoot, scene: scene) == false else { return false }
            }
            if !positive.isEmpty {
                let matched = people?.matches(positive, on: shot, any: any, candidates: candidates == true) == true
                if matched == alternatives { return matched }
            }
            for rule in required {
                let matched = rule.matches(shot, stars: stars, sharedRoot: sharedRoot, scene: scene) == true
                if matched == alternatives { return matched }
            }
            return !alternatives
        }
    }
}

enum SemanticQuery: Equatable {
    case pending, personCandidates
    case similar(String)
    case reference(id: String, frame: String)
    case temporary(URL)

    var title: String {
        switch self {
        case .personCandidates: return "含本机 AI 候选"
        case .pending: return "未分析"
        case .similar(let text): return "相似度 · " + text
        case .reference: return "相似内容 · 图库参考"
        case .temporary: return "相似内容 · 临时截图"
        }
    }

    func vector(in photos: [Shot], service: SemanticService, access: AnalysisAccess,
                index: SemanticIndex) throws -> SemanticVector? {
        switch self {
        case .pending, .personCandidates: return nil
        case .similar(let text): return try service.query(text)
        case .temporary(let url): return try service.screenshot(url, access: access)
        case let .reference(id, frame):
            guard let shot = photos.first(where: { $0.id == id && $0.frameVersion == frame }) else {
                throw fault("参考照片已变化或不在当前图库")
            }
            return try index.reference(shot, access: access)
        }
    }

    var text: String? {
        if case .similar(let text) = self { return text }
        return nil
    }
}

struct RatingChoices {
    var members = Set<String>()
    var rated = 0
}

struct SearchCounts {
    var offline = 0, migratable = 0
    var coverage = 0, eligible = 0
    var choices: RatingChoices?

    mutating func remove(_ shot: Shot, from scope: SearchScope) {
        if !scope.available(shot) { offline -= 1 }
        else if scope.migratable(shot) { migratable -= 1 }
    }
}

struct SearchScope {
    let ratings: RatingSnapshot
    let excluded: Set<String>
    let unified: Bool
    let connected: Bool
    let filter: Filter
    let search: PhotoSearch
    var order: SavedView.Order?
    var sharedRoot: String?
    #if LUMA2
    private var faceCopies: Set<String>?
    #endif
    var people: PersonIndex?
    var colors: ColorIndex?
    var locationFilter = LocationFilter.all
    var localCopies = [String: Int]()
    var sourceCopies = [String: Int]()
    var observedSource = Set<String>(), recordedSource = Set<String>()
    var macKnown = true, sourceKnown = true
    var preserveSelection = false
    var readOnly = Set<String>()
    var countChoices = false, catalogUnknown = false

    func migratable(_ shot: Shot) -> Bool {
        !readOnly.contains(shot.id) && (excluded.isEmpty || excluded.excludingFolder(shot.folder) == nil)
    }

    // Match location on the identity. The path, metadata and exclusion rules
    // below still apply together to each individual candidate.
    private func matchesLocation(_ shot: Shot) -> Bool {
        guard locationFilter != .all else { return true }
        guard shot.canRate, shot.unidentified != true else { return false }
        let id = ratings.corrections.identity(shot)
        let local = localCopies[id] != nil
        let source = sourceCopies[id] != nil
        switch locationFilter {
        case .all: return true
        case .onMac: return local
        case .localOnly:
            return sourceKnown && local && !source && !observedSource.contains(id) &&
                !recordedSource.contains(id) && ratings.backupState[shot.id] != .backedUp
        case .sourceOnly: return macKnown && source && !local && ratings.backupState[shot.id] != .backedUp
        }
    }

    func available(_ shot: Shot) -> Bool {
        #if LUMA_PREVIEW
        // The bundled directory is always reachable, even when a newer
        // server inventory includes photos absent from this demo.
        if shot.sharedDigests != nil && !fm.isReadableFile(atPath: shot.path(shot.main)) { return false }
        #endif
        return shot.unidentified != true && (connected || (unified && ratings.present.contains(shot.id)))
    }

    struct Results {
        var photos = [Shot]()
        var counts = SearchCounts()
        var selected: Int?
        var evidence = [String: [String]]()
        #if LUMA2
        var qualifyingPaths = Set<String>()
        #endif
    }

    private func select(_ source: [Shot], keep: String?, flag: StopFlag, resume: String?,
                        access: AnalysisAccess?, merge: Bool, sorted: Bool = true, paths: inout Set<String>) -> ([Int], String?, RatingChoices?)? {
        let needsStars = search.usesRating
        let skipExcluded = needsStars || filter.usesRating
        let accepts = colors?.matcher(search, corrections: ratings.corrections)
            ?? search.matcher(ratings: ratings, sharedRoot: sharedRoot ?? access?.shared?.root, people: people)
        // A saved order includes bookmarks with no rules. Outside shared
        // queries, physical folder and transfer views keep every copy.
        let portable = filter.supportsSavedView
        #if LUMA2
        let filtered = !search.isEmpty || faceCopies != nil
        #else
        let filtered = !search.isEmpty
        #endif
        let shared = merge && !unified && portable && (order != nil || filtered)
            && source.first?.sharedRevision != nil
        let combine = merge && (unified || shared || (portable && search.collection != nil))
        var target = resume
        var slots = [String: Int]()
        var matches = [Int]()
        matches.reserveCapacity(source.count)
        // Adjacent copies typically share a folder. Only the folder decision
        // is reusable. Tombstones still apply to each exact path and version.
        let checkFolders = access?.folders.isEmpty == false || ((skipExcluded || countChoices) && !excluded.isEmpty)
        var lastFolder: String?, allowedFolder = true, ratingFolder = true
        var choices = countChoices ? RatingChoices() : nil
        for index in source.indices {
            let shot = source[index]
            if index % 128 == 0 && flag.value { return nil }
            if combine, target == nil, let keep, shot.id == keep {
                target = ratings.corrections.identity(shot)
            }
            if checkFolders && lastFolder != shot.folder {
                lastFolder = shot.folder
                ratingFolder = excluded.isEmpty || excluded.excludingFolder(shot.folder) == nil
                allowedFolder = access?.exclusion(shot.folder) == nil && (!skipExcluded || ratingFolder)
            }
            guard matchesLocation(shot) else { continue }
            // The sidebar resets the query and star filter but keeps this date and location.
            if countChoices, ratingFolder, let stars = ratings.knownStars(shot),
               choices?.members.insert(ratings.corrections.identity(shot)).inserted == true, stars > 0 {
                choices?.rated += 1
            }
            #if LUMA2
            // Resolve on the qualifying copy, before deduplicating a RAW
            // identity or ranking a semantic query. An empty set matches none.
            guard faceCopies?.contains(shot.cacheID) != false else { continue }
            #endif
            guard !catalogUnknown, allowedFolder, access?.visible(shot) != false,
                  !filter.requiresCatalog || !unified || ratings.present.contains(shot.id),
                  filter == .all || filter.accepts(shot, ratings) else { continue }
            guard accepts(shot, needsStars ? ratings.knownStars(shot) : nil) else { continue }
            if combine || search.collection != nil {
                let photo = ratings.corrections.identity(shot)
                if let field = search.collection, ratings.current[RatingChange.key(photo, field)]?.stars != 1 { continue }
                #if LUMA2
                if filtered { paths.insert(shot.id) }
                #endif
                if combine {
                    if let slot = slots[photo] {
                        // Web uses max(location) among qualifying copies, even in ascending views.
                        // A local original still has priority in the unified library.
                        let previous = source[matches[slot]]
                        if preserveSelection && previous.id == keep { continue }
                        if (preserveSelection && shot.id == keep) ||
                            (unified && ratings.present.contains(shot.id) && !ratings.present.contains(previous.id)) ||
                            (previous.sharedRevision != nil && shot.sharedRevision != nil && previous.id < shot.id) {
                            matches[slot] = index
                        }
                        continue
                    }
                    slots[photo] = matches.count
                }
            }
            matches.append(index)
        }
        if flag.value { return nil }
        if sorted, let order = order ?? (shared ? .descending : nil) {
            matches.sort { order == .ascending ? source[$0].id < source[$1].id : source[$0].id > source[$1].id }
        }
        return (matches, target, choices)
    }

    func run(_ source: [Shot], keep: String?, flag: StopFlag, resume: String? = nil,
             access: AnalysisAccess? = nil, merge: Bool = true) -> Results? {
        var paths = Set<String>()
        guard let (matches, target, choices) = select(source, keep: keep, flag: flag, resume: resume,
                                             access: access, merge: merge, paths: &paths) else { return nil }
        var result = results(source, matches: matches, keep: keep, target: target, flag: flag, choices: choices)
        #if LUMA2
        result?.qualifyingPaths = paths
        #endif
        return result
    }

    private func results(_ source: [Shot], matches: [Int], keep: String?, target: String?, flag: StopFlag,
                         choices: RatingChoices?, evidenceFor: [Int]? = nil) -> Results? {
        var results = Results()
        results.counts.choices = choices
        results.photos.reserveCapacity(matches.count)
        for index in matches {
            if results.photos.count % 128 == 0 && flag.value { return nil }
            let shot = source[index]
            if !available(shot) { results.counts.offline += 1 }
            else if migratable(shot) {
                results.counts.migratable += 1
            }
            results.photos.append(shot)
        }
        if search.candidates == true, let people {
            for (i, index) in (evidenceFor ?? matches).enumerated() {
                if i % 128 == 0 && flag.value { return nil }
                let shot = source[index]
                let notes = people.evidence(search, on: shot)
                if !notes.isEmpty { results.evidence[shot.id] = notes }
            }
        }
        if let target {
            results.selected = results.photos.firstIndex { ratings.corrections.identity($0) == target }
        } else if let keep {
            results.selected = results.photos.firstIndex { $0.id == keep }
        }
        return flag.value ? nil : results
    }
}

extension SearchScope {
    func semanticResults(_ source: [Shot], access: AnalysisAccess, index: SemanticIndex,
                         vector: SemanticVector?, keep: String?, flag: StopFlag) throws -> Results {
        guard try index.policyToken() == access.token else { throw fault("语义索引的授权已过期，请同步共享图库") }
        // Only pending physical copies retain the saved path order. Every
        // other result has its own final score/identity ordering.
        let merge = unified || source.first?.sharedRevision != nil || search.collection != nil
        var paths = Set<String>()
        guard let (strict, _, choices) = select(source, keep: nil, flag: flag, resume: nil,
                                       access: access, merge: false, sorted: vector == nil && !merge, paths: &paths)
        else { throw fault("检索已取消") }
        let selection = SemanticIndex.Selection(offsets: strict, access: access,
                                                corrections: merge ? ratings.corrections : nil)
        return try index.rank(source, query: vector, flag: flag, selection: selection) { hits in
            guard var result = results(source, matches: hits.offsets, keep: keep, target: nil,
                                       flag: flag, choices: choices, evidenceFor: strict) else { throw fault("检索已取消") }
            #if LUMA2
            result.qualifyingPaths = Set(strict.map { source[$0].id })
            #endif
            result.counts.eligible = hits.eligible
            result.counts.coverage = hits.coverage
            return result
        }
    }

    init(_ browser: Browser, preserveSelection: Bool = false) {
        ratings = RatingSnapshot(browser.db)
        excluded = browser.effectiveExclusions
        unified = browser.combinesCopies
        connected = browser.onMac || browser.online
        self.preserveSelection = preserveSelection && connected
        filter = browser.filter
        locationFilter = browser.locationFilter
        catalogUnknown = browser.mac.catalog == nil && filter.requiresCatalog
        countChoices = browser.day != nil || locationFilter != .all || (unified && !browser.unified)
        localCopies = browser.combined.local.first
        sourceCopies = browser.combined.source.first
        recordedSource = browser.mac.knownSourceIdentities
        readOnly = browser.mac.previousOnly
        macKnown = !browser.macLoading && !browser.mac.incomplete
        sourceKnown = browser.sharedSync == nil && (browser.root.isEmpty ||
            (browser.sharedCheckpoint?.complete ?? browser.online))
        #if LUMA2
        if !browser.folderPath.isEmpty { countChoices = true }
        faceCopies = browser.peopleFilter.map { $0.matches?.cacheIDs ?? [] }
        observedSource = browser.observedSourceIdentities
        if browser.loadedSource?.firstScreen == true { sourceKnown = false }
        #endif
        search = browser.photoSearch
        order = browser.searchOrder
        sharedRoot = browser.root
    }

    func withPeople(from url: URL, flag: StopFlag = StopFlag()) throws -> Self {
        guard search.usesPeople else { return self }
        var copy = self
        if search.strictColors {
            copy.colors = try ratings.colorSearch.index(from: url, flag: flag)
        } else {
            copy.people = try Ratings(url).personIndex()
        }
        return copy
    }
}

extension Browser {
    func updateAvailability() {
        let scope = SearchScope(self)
        resultCounts.offline = 0
        resultCounts.migratable = 0
        for shot in list {
            if !scope.available(shot) { resultCounts.offline += 1 }
            else if scope.migratable(shot) { resultCounts.migratable += 1 }
        }
    }

    func applySearch(_ search: PhotoSearch, semantic: SemanticQuery? = nil, grouped: Bool = false,
                     preservingPeople: Bool = false) {
        selectingPhotos()
        #if LUMA2
        if !preservingPeople {
            resetSearchEditor()
            peopleFilter = nil
        }
        checkedPhotos = []
        if !singlePhoto && (!search.isEmpty || semantic != nil || peopleFilter != nil || beforeSearch != nil) {
            folderPath = ""
            day = nil
            sideY = 0
            if !root.isEmpty && (sourceFolder != nil || sharedCheckpoint != nil || beforeSearch != nil) {
                if scanning !== indexingFolders { stopSourceNavigation() }
                unified = true
                onMac = false
                if indexedFolders == nil { indexFolders() }
            }
        }
        #endif
        semanticQuery = semantic
        if search.isEmpty && semantic == nil { searchOrder = nil }
        photoSearch = search
        rebuild(grouped: grouped)
    }

    func rebuild(_ keep: String? = nil, at fallback: Int = 0, resume: String? = nil, grouped: Bool = false,
                 preserveView: Bool = false, afterSelection: (() -> Void)? = nil) {
        let requester = grouped ? searchSession : nil
        pendingSearch?.stop()
        let flag = StopFlag()
        pendingSearch = flag
        let scope = SearchScope(self, preserveSelection: preserveView || afterSelection != nil)
        #if LUMA2
        let acrossFolders = !query.isEmpty && !singlePhoto && day == nil && (unified || root.isEmpty)
        folderMatches = nil
        let source = acrossFolders ? scopePhotos : selectionPhotos
        #else
        let source = selectionPhotos
        #endif
        let anchor = preserveView ? current : nil
        func publish(_ result: SearchScope.Results) {
            guard pendingSearch === flag else { return }
            pendingSearch = nil
            let active = preserveView ? current ?? anchor : nil
            #if LUMA2
            var result = result
            includeSourceOrder(&result, keep: keep)
            if acrossFolders {
                let matches = FolderMatches(self, result)
                folderMatches = matches
                result = matches.selection(folderPath, scope: scope)
            }
            #endif
            list = result.photos
            resultCounts = result.counts
            if scope.connected != (onMac || online) { updateAvailability() }
            searchEvidence = result.evidence
            func position(of photo: Shot) -> Int? {
                if list.indices.contains(index), list[index].cacheID == photo.cacheID { return index }
                if let exact = list.firstIndex(where: { $0.cacheID == photo.cacheID }) { return exact }
                guard let frame = photo.frameVersion else { return nil }
                let id = db.identity(photo)
                return list.firstIndex { $0.frameVersion == frame && db.identity($0) == id }
            }
            if let active, let selected = position(of: active) {
                // Navigation during the refresh wins over the original anchor.
                index = selected
                updateInspector()
                needsDisplay = true
                return
            }
            index = 0
            gridY = 0
            stripX = 0
            direction = 1
            select(result.selected ?? fallback, reset: true)
            afterSelection?()
            if let requester, requester === searchSession, workspace == nil, !list.isEmpty {
                showPhotoSets()
            }
            if let resume, result.selected == nil {
                toast(scopePhotos.contains { db.identity($0) == resume } ?
                      "上次照片不再符合当前日期、相册或筛选条件" : "上次照片在此范围不可见，可能已移出或尚未同步")
            }
        }
        #if LUMA2
        if let peopleFilter, peopleFilter.matches == nil {
            publish(SearchScope.Results())
            return
        }
        #endif
        if semanticQuery == nil && !scope.search.usesPeople && source.count < 512 {
            if let result = scope.run(source, keep: keep, flag: flag, resume: resume) { publish(result) }
            return
        }
        // A new scope or a changed version must never expose the old photo
        // to commands. Same-scope refreshes can keep verified members live.
        if preserveView, semanticQuery == nil, let active = current?.cacheID {
            let valid = Set(source.map(\.cacheID))
            list.removeAll { !valid.contains($0.cacheID) }
            if let position = list.firstIndex(where: { $0.cacheID == active }) {
                index = position
            } else { list = [] }
        } else { list = [] }
        if list.isEmpty {
            stopSlide()
            cancelPhotoPose()
            resultCounts = SearchCounts()
            searchEvidence = [:]
        }
        updateInspector()
        needsDisplay = true
        if let query = semanticQuery {
            guard !clearingAnalysis else { publish(SearchScope.Results()); return }
            guard sharedSync == nil else {
                publish(SearchScope.Results())
                toast("正在核对共享排除范围，语义搜索暂停")
                return
            }
            let service = semantic, photos = scopePhotos, url = db.url, generation = analysisGeneration
            let policy = Result { try currentAnalysisAccess() }
            service.queries.async {
                do {
                    try flag.checkpoint()
                    let access = try policy.get()
                    if let runtime = service.settings?.runtime { try access.checkRuntime(runtime) }
                    let result: SearchScope.Results
                    if query == .personCandidates {
                        guard let settings = service.settings, !settings.paused else {
                            throw fault("请先启用并继续本机语义分析")
                        }
                        let encoder = try settings.characterEncoder(resources: service.resources, access: access)
                        var local = scope
                        local.people = try Ratings(url).candidateIndex(source, search: scope.search,
                            access: access, encoder: encoder, flag: flag) { [self] in
                            try self.analysisAllowed(access, generation, flag)
                        }
                        guard let hits = local.run(source, keep: keep, flag: flag, access: access) else { return }
                        result = hits
                    } else {
                        let index: SemanticIndex
                        switch query {
                        case .pending, .reference:
                            // Both read stored vectors. An offline paired Mac may
                            // have a complete mirror and no encoder installation.
                            index = try service.settings == nil ? SemanticIndex(directory: service.directory) : service.activeIndex()
                        default: index = try service.activeIndex()
                        }
                        let vector = try query.vector(in: photos, service: service, access: access, index: index)
                        result = try scope.withPeople(from: url, flag: flag).semanticResults(source, access: access,
                            index: index, vector: vector, keep: keep, flag: flag)
                    }
                    DispatchQueue.main.async { [self] in
                        guard pendingSearch === flag else { return }
                        guard (query != .personCandidates || generation == analysisGeneration),
                              (try? currentAnalysisAccess()) == access else {
                            publish(SearchScope.Results())
                            toast("AI 排除范围已变化，请重试")
                            return
                        }
                        publish(result)
                    }
                } catch {
                    DispatchQueue.main.async { [self] in
                        guard pendingSearch === flag else { return }
                        publish(SearchScope.Results())
                        toast(error.localizedDescription)
                    }
                }
            }
            return
        }
        let url = db.url
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try flag.checkpoint()
                let local = try scope.withPeople(from: url, flag: flag)
                guard let result = local.run(source, keep: keep, flag: flag, resume: resume) else { return }
                DispatchQueue.main.async { publish(result) }
            } catch {
                DispatchQueue.main.async { [self] in
                    guard pendingSearch === flag else { return }
                    publish(SearchScope.Results())
                    toast(error.localizedDescription)
                }
            }
        }
    }
}
