import Foundation

enum PhotoRule: Codable, Equatable {
    case text(String), filename(String), path(String), camera(String), lens(String)
    case model(String), work(String), character(String), costume(String), together(String)
    case hair(String), clothing(String), iris(String), pose(String)
    case pitch(CameraGeometry.Pitch), background(String)
    case day(String?, String?), stars(Int?, Int?)
    case focalLength(Double?, Double?), equivalent(Double?, Double?)

    var isRating: Bool {
        if case .stars = self { return true }
        return false
    }

    var isDate: Bool {
        if case .day = self { return true }
        return false
    }

    func matches(_ shot: Shot, stars: Int?, sharedRoot: String?, scene: SceneMarks?, capture: Capture?) -> Bool? {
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
        case .lens(let text): return capture?.lens?.localizedCaseInsensitiveContains(text)
        case .filename(let text): return shot.files.contains { $0.localizedCaseInsensitiveContains(text) }
        case .path(let text): return prefix().localizedCaseInsensitiveContains(text)
        case .camera(let text): return capture?.camera?.localizedCaseInsensitiveContains(text)
        case .day(let a, let b):
            #if LUMA2
            return capture?.inRange(a, b)
            #else
            return within(capture?.day, a, b)
            #endif
        case .stars(let a, let b): return within(stars, a, b)
        case .focalLength(let a, let b): return within(capture?.focalLength, a, b)
        case .equivalent(let a, let b): return within(capture?.equivalent, a, b)
        }
    }
}

struct AlbumRules: Codable, Equatable {
    var included = Set<String>()
    var excluded = Set<String>()
    var requireAll = false

    var isEmpty: Bool { included.isEmpty && excluded.isEmpty }
    func accepts(_ photo: String, ratings: RatingSnapshot) -> Bool {
        func membership(_ field: String) -> Int? {
            let state = ratings.current[RatingChange.key(photo, field)]
            return state?.conflict == nil ? state?.stars ?? 0 : nil
        }
        guard excluded.allSatisfy({ membership($0) == 0 }) else { return false }
        return included.isEmpty || (requireAll ? included.allSatisfy { membership($0) == 1 }
                                                : included.contains { membership($0) == 1 })
    }
}

struct PhotoSearch: Codable, Equatable {
    var include = [PhotoRule]()
    var exclude = [PhotoRule]()
    var any = false
    var collection: String?
    var candidates: Bool?
    var albums: AlbumRules?

    var hasCollections: Bool { collection != nil || albums != nil }
    var isEmpty: Bool { include.isEmpty && exclude.isEmpty && !hasCollections }

    func usesCollection(_ field: String) -> Bool {
        field == collection || albums?.included.contains(field) == true || albums?.excluded.contains(field) == true
    }

    var title: String {
        if let albums { return "普通相册 · " + (albums.requireAll ? "全部满足" : "任一命中") }
        if let collection {
            let count = include.count + exclude.count
            return PhotoCollection.title(collection) + (count == 0 ? "" : " · \(count) 项筛选条件")
        }
        if include.count == 1, exclude.isEmpty, case .text(let text) = include[0] { return text }
        return "\(include.count + exclude.count) 项筛选条件"
    }

    var usesRating: Bool { (include + exclude).contains(where: \.isRating) }

    var withoutStars: Self {
        var copy = self
        copy.include.removeAll(where: \.isRating)
        copy.exclude.removeAll(where: \.isRating)
        return copy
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
        matcher(ratings: ratings, sharedRoot: sharedRoot, people: people)(shot, ratings.knownStars(shot), shot.capture)
    }

    // Callers with only a star value have no observation of scene tags.
    func matches(_ shot: Shot, stars: Int?, sharedRoot: String? = nil, people: PersonIndex? = nil) -> Bool {
        matcher(ratings: nil, sharedRoot: sharedRoot, people: people)(shot, stars, shot.capture)
    }

    // Partition person rules once per query. They must be evaluated together
    // on the same subject, while metadata applies to the individual copy.
    fileprivate func matcher(ratings: RatingSnapshot?, sharedRoot: String?, people: PersonIndex?) -> (Shot, Int?, Capture?) -> Bool {
        if include.isEmpty && exclude.isEmpty { return { _, _, _ in true } }
        let omit = exclude.compactMap(\.person), positive = include.compactMap(\.person)
        let rejected = exclude.filter { $0.person == nil }
        #if LUMA2
        // A choice between filenames cannot bypass an independent star
        // threshold. Repeated dates always form one set of allowed ranges.
        let groups = Dictionary(grouping: include.filter { $0.person == nil }) { SearchDraft.Row($0).field }
        let personAlternatives = any && Set(positive.map { $0.0 }).count == 1
        #else
        let required = include.filter { $0.person == nil }
        let alternatives = any && !include.isEmpty
        #endif
        let sceneRatings = usesScene ? ratings : nil
        return { shot, stars, capture in
            let scene = sceneRatings.map { SceneMarks($0, on: shot) }
            // Unknown observations cannot satisfy negative conditions either.
            if !omit.isEmpty && people?.matches(omit, on: shot, any: false, candidates: candidates == true, excluded: true) != true { return false }
            for rule in rejected {
                guard rule.matches(shot, stars: stars, sharedRoot: sharedRoot, scene: scene, capture: capture) == false else { return false }
            }
            #if LUMA2
            for (field, rules) in groups {
                func matches(_ rule: PhotoRule) -> Bool {
                    rule.matches(shot, stars: stars, sharedRoot: sharedRoot, scene: scene, capture: capture) == true
                }
                guard (field == .day || any) ? rules.contains(where: matches) : rules.allSatisfy(matches) else { return false }
            }
            return positive.isEmpty || people?.matches(positive, on: shot, any: personAlternatives, candidates: candidates == true) == true
            #else
            if !positive.isEmpty {
                let matched = people?.matches(positive, on: shot, any: any, candidates: candidates == true) == true
                if matched == alternatives { return matched }
            }
            for rule in required {
                let matched = rule.matches(shot, stars: stars, sharedRoot: sharedRoot, scene: scene, capture: capture) == true
                if matched == alternatives { return matched }
            }
            return !alternatives
            #endif
        }
    }
}

enum SemanticQuery: Codable, Equatable {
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
    #if LUMA2
    var semanticIssue, encoding: String?
    var localSearch = false
    #endif
    var choices: RatingChoices?
    var setQuery: PhotoSetQuery?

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
    private var fallbackText: PhotoRule?
    var browseOrder: BrowseOrder?
    var gemma: GemmaSearch?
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
        var browseOrder: BrowseOrder?
        #endif
    }

    private func select(_ source: [Shot], keep: String?, flag: StopFlag, resume: String?,
                        access: AnalysisAccess?, merge: Bool, sorted: Bool = true, paths: inout Set<String>) -> ([Int], String?, RatingChoices?)? {
        let needsStars = search.usesRating
        let skipExcluded = needsStars || filter.usesRating
        let colorMatch = colors?.matcher(search, corrections: ratings.corrections)
        let accepts = search.matcher(ratings: ratings, sharedRoot: sharedRoot ?? access?.shared?.root, people: people)
        // A saved order includes bookmarks with no rules. Outside shared
        // queries, physical folder and transfer views keep every copy.
        let portable = filter.supportsSavedView
        #if LUMA2
        let filtered = !search.isEmpty || faceCopies != nil || fallbackText != nil
        let sorting = order ?? (filtered ? .timeDescending : nil)
        let sortByTime = sorted && (sorting == .timeDescending || sorting == .timeAscending)
        var captureTimes = [Int: String]()
        let needsCapture = search.usesMetadata
        #else
        let filtered = !search.isEmpty
        #endif
        let shared = merge && !unified && portable && (order != nil || filtered)
            && source.first?.sharedRevision != nil
        let combine = merge && (unified || shared || (portable && search.hasCollections))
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
                  access == nil || shot.inheritedAIExclusion != true,
                  !filter.requiresCatalog || !unified || ratings.present.contains(shot.id),
                  filter == .all || filter.accepts(shot, ratings) else { continue }
            if search.hasCollections {
                let photo = ratings.corrections.identity(shot)
                if let field = search.collection, ratings.current[RatingChange.key(photo, field)]?.stars != 1 { continue }
                if search.albums?.accepts(photo, ratings: ratings) == false { continue }
            }
            var capture = shot.capture
            #if LUMA2
            if needsCapture { capture = shot.searchCapture }
            #endif
            let stars = needsStars ? ratings.knownStars(shot) : nil
            guard colorMatch?(shot, stars) ?? accepts(shot, stars, capture) else { continue }
            #if LUMA2
            // The description must match the same copy, independently of
            // any alternatives already present in the structured query.
            if let fallbackText, fallbackText.matches(shot, stars: stars, sharedRoot: sharedRoot ?? access?.shared?.root,
                                                       scene: nil, capture: capture) != true { continue }
            if sortByTime {
                let metadata = needsCapture ? capture : shot.searchCapture
                captureTimes[index] = metadata?.localTime
            }
            #endif
            if combine {
                let photo = ratings.corrections.identity(shot)
                #if LUMA2
                if filtered { paths.insert(shot.id) }
                #endif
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
            matches.append(index)
        }
        if flag.value { return nil }
        #if LUMA2
        if sorted, let sorting {
            matches.sort {
                let a = source[$0], b = source[$1]
                switch sorting {
                case .timeDescending, .timeAscending:
                    let first = captureTimes[$0], second = captureTimes[$1]
                    if let first, let second {
                        if first != second { return sorting == .timeDescending ? first > second : first < second }
                    } else if first != second { return first != nil }
                case .filenameAscending, .filenameDescending:
                    let result = a.main.localizedStandardCompare(b.main)
                    if result != .orderedSame { return result == (sorting == .filenameAscending ? .orderedAscending : .orderedDescending) }
                case .ascending: return a.id < b.id
                case .descending: return a.id > b.id
                }
                return a.id < b.id
            }
        }
        #else
        if sorted, let order = order ?? (shared ? .descending : nil) {
            matches.sort { order == .ascending ? source[$0].id < source[$1].id : source[$0].id > source[$1].id }
        }
        #endif
        return (matches, target, choices)
    }

    func run(_ source: [Shot], keep: String?, flag: StopFlag, resume: String? = nil,
             access: AnalysisAccess? = nil, merge: Bool = true) -> Results? {
        var paths = Set<String>()
        guard let (selected, target, choices) = select(source, keep: keep, flag: flag, resume: resume,
                                             access: access, merge: merge, paths: &paths) else { return nil }
        #if LUMA2
        var browsing = browseOrder
        let matches = browsing?.arrange(selected, in: source, scope: self, flag: flag) ?? selected
        if flag.value { return nil }
        #else
        let matches = selected
        #endif
        var result = results(source, matches: matches, keep: keep, target: target, flag: flag, choices: choices)
        #if LUMA2
        result?.browseOrder = browsing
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
    #if LUMA2
    fileprivate func submittedResults(_ source: [Shot], query: SemanticQuery, submission: SubmittedGemma,
                                      access: AnalysisAccess, index: SemanticIndex, keep: String?, resume: String?,
                                      flag: StopFlag, encode: () throws -> SemanticVector?) throws -> Results {
        let encoded: (vector: SemanticVector?, byNAS: Bool)
        do {
            encoded = try submission.resolve(query, remote: gemma, local: encode)
        } catch {
            try flag.checkpoint()
            guard let text = query.text, !text.isEmpty else { throw error }
            switch error {
            case SharedResultFailure.changed, SharedResultFailure.inventory,
                 DeviceFailure.unauthorized, DeviceFailure.forbidden, DeviceFailure.identity, DeviceFailure.credential,
                 is PeopleDirectoryError, is CancellationError:
                throw error
            default: break
            }
            guard try index.policyToken() == access.token else { throw SharedResultFailure.changed }
            var scope = self
            scope.fallbackText = .text(text)
            guard var result = scope.run(source, keep: keep, flag: flag, resume: resume, access: access) else {
                throw fault("检索已取消")
            }
            result.counts.encoding = "已改用普通文字"
            result.counts.setQuery = .text(text)
            return result
        }
        var result = try semanticResults(source, access: access, index: index, vector: encoded.vector, keep: keep, flag: flag)
        if encoded.byNAS { result.counts.encoding = "由 NAS 编码" }
        return result
    }
    #endif

    func semanticResults(_ source: [Shot], access: AnalysisAccess, index: SemanticIndex,
                         vector: SemanticVector?, keep: String?, flag: StopFlag) throws -> Results {
        guard try index.policyToken() == access.token else { throw fault("语义索引的授权已过期，请同步共享图库") }
        // Only pending physical copies retain the saved path order. Every
        // other result has its own final score/identity ordering.
        let merge = unified || source.first?.sharedRevision != nil || search.hasCollections
        var paths = Set<String>()
        guard let (strict, _, choices) = select(source, keep: nil, flag: flag, resume: nil,
                                       access: access, merge: false, sorted: vector == nil && !merge, paths: &paths)
        else { throw fault("检索已取消") }
        var selection = SemanticIndex.Selection(offsets: strict, access: access,
                                                corrections: merge ? ratings.corrections : nil)
        #if LUMA2
        var localSearch = access.shared != nil && vector != nil && gemma == nil
        if let gemma, let vector {
            do { selection.remote = try gemma.scores(vector, in: source, strict: strict) }
            catch DeviceFailure.unauthorized { throw DeviceFailure.unauthorized }
            catch SharedResultFailure.changed { throw SharedResultFailure.changed }
            catch { try flag.checkpoint(); localSearch = true }
        }
        #endif
        return try index.rank(source, query: vector, flag: flag, selection: selection) { hits in
            var offsets = hits.offsets
            #if LUMA2
            // Keep the winning score, but open an available original of the
            // exact same version. Never escape the submitted strict scope.
            var qualifying = Set<String>()
            var winners = [String: Int]()
            for (slot, offset) in offsets.enumerated() where merge {
                winners[ratings.corrections.identity(source[offset])] = slot
            }
            for offset in strict where merge {
                let shot = source[offset]
                guard let slot = winners[ratings.corrections.identity(shot)],
                      let frame = shot.frameVersion, frame == source[offsets[slot]].frameVersion else { continue }
                qualifying.insert(shot.id)
                if available(shot), !available(source[offsets[slot]]) { offsets[slot] = offset }
            }
            #endif
            guard var result = results(source, matches: offsets, keep: keep, target: nil,
                                       flag: flag, choices: choices, evidenceFor: strict) else { throw fault("检索已取消") }
            #if LUMA2
            result.qualifyingPaths = qualifying
            result.counts.localSearch = localSearch
            #endif
            result.counts.eligible = hits.eligible
            result.counts.coverage = hits.coverage
            result.counts.setQuery = .indexed(index.profile, vector)
            return result
        }
    }

    init(_ browser: Browser, preserveSelection: Bool = false, withoutStars: Bool = false) {
        ratings = RatingSnapshot(browser.db)
        excluded = browser.effectiveExclusions
        unified = browser.combinesCopies
        connected = browser.onMac || browser.online
        self.preserveSelection = preserveSelection && connected
        filter = withoutStars && browser.filter.usesRating ? .all : browser.filter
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
        if browser.setPicker == nil { faceCopies = browser.peopleFilter.map { $0.matches?.cacheIDs ?? [] } }
        observedSource = browser.observedSourceIdentities
        if browser.loadedSource?.firstScreen == true { sourceKnown = false }
        #endif
        let rules = browser.setPicker == nil ? browser.photoSearch : PhotoSearch()
        search = withoutStars ? rules.withoutStars : rules
        order = browser.setPicker == nil ? browser.searchOrder : nil
        sharedRoot = browser.root
    }

    // Removing stars must preserve the submitted semantic constraint without
    // submitting a new request to a model or paired device.
    func photoSetMatches(_ candidates: [Shot], query: PhotoSetQuery?, url: URL,
                         access: AnalysisAccess, flag: StopFlag) throws -> [Shot] {
        var local = self
        if case let .candidates(people) = query { local.people = people }
        else { local = try withPeople(from: url, flag: flag) }
        if case let .indexed(profile, vector) = query {
            let index = try SemanticIndex(directory: url.deletingLastPathComponent(), profile: profile)
            return try local.semanticResults(candidates, access: access, index: index, vector: vector,
                                             keep: nil, flag: flag).photos
        }
        #if LUMA2
        if case let .text(text) = query { local.fallbackText = .text(text) }
        #endif
        return local.run(candidates, keep: nil, flag: flag, access: query == nil ? nil : access, merge: false)?.photos ?? []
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
        #if LUMA2
        if !scope.connected, semanticQuery != nil || peopleFilter != nil, !searching, let folderMatches {
            for i in list.indices where !scope.available(list[i]) {
                guard let replacement = folderMatches.localCopy(of: list[i], in: folderPath, scope: scope) else { continue }
                if checkedPhotos.remove(list[i].cacheID) != nil { checkedPhotos.insert(replacement.cacheID) }
                list[i] = replacement
            }
        }
        #endif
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
        #if LUMA2
        if search.isEmpty && semantic == nil && peopleFilter == nil { searchOrder = nil }
        #else
        if search.isEmpty && semantic == nil { searchOrder = nil }
        #endif
        photoSearch = search
        rebuild(grouped: grouped)
    }

    func rebuild(_ requested: String? = nil, at fallback: Int = 0, resume: String? = nil, grouped: Bool = false,
                 preserveView: Bool = false, afterSelection: (() -> Void)? = nil) {
        let requester = grouped ? searchSession : nil
        pendingSearch?.stop()
        if let setPicker, setPicker.root != root { discardSetPicker() }
        if let setPicker {
            pendingSearch = nil
            filterSet(setPicker, keeping: requested, at: fallback, preserveView: preserveView)
            afterSelection?()
            return
        }
        let flag = StopFlag()
        pendingSearch = flag
        #if LUMA2
        if let peopleFilter, peopleFilter.refresh != nil, sharedSync == nil, !clearingAnalysis {
            if !preserveView { list = []; resultCounts = SearchCounts(); folderMatches = nil }
            refreshPeople(peopleFilter, flag: flag) { [weak self] in
                self?.rebuild(requested, at: fallback, resume: resume, grouped: grouped,
                              preserveView: preserveView, afterSelection: afterSelection)
            }
            return
        }
        if !browsesIndex || !query.isEmpty || searchOrder != nil || day != nil || resume != nil {
            openingPosition = nil
        }
        let keep: String?
        if let openingPosition {
            guard let path = openingPhoto(openingPosition) else {
                pendingSearch = nil
                return
            }
            keep = path
        } else { keep = requested }
        var selection = SearchScope(self, preserveSelection: preserveView || afterSelection != nil)
        if query.isEmpty && searchOrder == nil && !singlePhoto {
            let context = BrowseOrder.Context(self)
            if browseOrder?.context != context { browseOrder = BrowseOrder(context: context) }
            // The first-screen name index already owns provisional positions.
            if currentSource?.firstScreen != true { selection.browseOrder = browseOrder }
        } else { browseOrder = nil }
        let scope = selection
        let acrossFolders = !query.isEmpty && !singlePhoto && day == nil && (unified || root.isEmpty)
        folderMatches = nil
        let source = acrossFolders ? scopePhotos : selectionPhotos
        #else
        let keep = requested
        let scope = SearchScope(self, preserveSelection: preserveView || afterSelection != nil)
        let source = selectionPhotos
        #endif
        let anchor = preserveView ? current : nil
        func publish(_ result: SearchScope.Results) {
            guard pendingSearch === flag else { return }
            pendingSearch = nil
            #if LUMA2
            let suspended = peopleFilter?.matches == nil ? nil : peopleFilter?.suspended
            if suspended != nil { peopleFilter?.suspended = nil }
            let active = preserveView ? current ?? anchor ?? suspended?.photo : nil
            if let suspended, preserveView {
                checkedPhotos = Set(suspended.checked.map(\.cacheID))
            }
            var result = result
            openingPosition = nil
            if let updated = result.browseOrder { browseOrder = updated }
            includeSourceOrder(&result, keep: keep)
            if acrossFolders {
                let matches = FolderMatches(self, result)
                folderMatches = matches
                result = matches.selection(folderPath, scope: scope)
            }
            if !checkedPhotos.isEmpty {
                // Follow only previously checked identities on the same
                // frame, even when the available path changes on reconnect.
                if preserveView, semanticQuery != nil || peopleFilter != nil {
                    var frames = [String: String]()
                    for shot in suspended?.checked ?? list where checkedPhotos.contains(shot.cacheID) {
                        frames[db.identity(shot)] = shot.frameVersion
                    }
                    for shot in result.photos {
                        if let frame = shot.frameVersion, frames[db.identity(shot)] == frame {
                            checkedPhotos.insert(shot.cacheID)
                        }
                    }
                }
                checkedPhotos.formIntersection(result.photos.lazy.map(\.cacheID))
            }
            let prior = preserveView && peopleFilter != nil && suspended == nil ? list : []
            let oldIndex = index, oldGrid = gridY, oldStrip = stripX
            #else
            let active = preserveView ? current ?? anchor : nil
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
            #if LUMA2
            let positions = prior.isEmpty || list.isEmpty || prior.elementsEqual(list, by: { $0.id == $1.id })
                ? nil : PeoplePositions(prior.map(\.cacheID), list.map(\.cacheID))
            func restoreScroll() {
                guard let positions else { return }
                gridY = min(gridMax, positions.offset(oldGrid, step: gridStep, columns: columns))
                stripX = min(stripMax, positions.offset(oldStrip, step: 112))
            }
            #endif
            if let active, let selected = position(of: active) {
                // Navigation during the refresh wins over the original anchor.
                index = selected
                #if LUMA2
                if let suspended {
                    zoom = suspended.zoom
                    offset = suspended.offset
                    gridY = suspended.gridY
                    stripX = suspended.stripX
                } else { restoreScroll() }
                #endif
                updateInspector()
                needsDisplay = true
                return
            }
            index = 0
            gridY = 0
            stripX = 0
            direction = 1
            #if LUMA2
            select(positions?.nearest(to: oldIndex) ?? result.selected ?? fallback, reset: true)
            restoreScroll()
            #else
            select(result.selected ?? fallback, reset: true)
            #endif
            afterSelection?()
            if let requester, requester === searchSession, workspace == nil {
                showPhotoSets(.search)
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
        var immediate = semanticQuery == nil && !scope.search.usesPeople && source.count < 512
        #if LUMA2
        if immediate && (!query.isEmpty || searchOrder != nil) && source.contains(where: \.needsIdentity) { immediate = false }
        #endif
        if immediate {
            if let result = scope.run(source, keep: keep, flag: flag, resume: resume) { publish(result) }
            return
        }
        // A new scope or a changed version must never expose the old photo
        // to commands. Same-scope refreshes can keep verified members live.
        if preserveView, semanticQuery == nil || sharedSync == nil, let active = current?.cacheID {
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
            #if LUMA2
            let checkpoint = sharedCheckpoint, peer = ratingPeer, path = root, submission = submission
            // A slow paired service must not own the serial local encoder.
            let paired = checkpoint != nil && query != .personCandidates && query != .pending
            let queue = paired ? DispatchQueue.global(qos: .userInitiated) : service.queries
            #else
            let queue = service.queries
            #endif
            queue.async {
                do {
                    try flag.checkpoint()
                    let access = try policy.get()
                    if let runtime = service.settings?.runtime { try access.checkRuntime(runtime) }
                    var result: SearchScope.Results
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
                        if scope.filter.usesRating || scope.search.usesRating, let people = local.people {
                            result.counts.setQuery = .candidates(people)
                        }
                    } else {
                        var local = try scope.withPeople(from: url, flag: flag)
                        let index = try service.settings == nil ? SemanticIndex(directory: service.directory) : service.activeIndex()
                        #if LUMA2
                        local.gemma = GemmaSearch(state: checkpoint, peer: peer, root: path, access: access, flag: flag)
                        result = try local.submittedResults(source, query: query, submission: submission,
                            access: access, index: index, keep: keep, resume: resume, flag: flag) {
                            func encode() throws -> SemanticVector? {
                                try flag.checkpoint()
                                return try query.vector(in: photos, service: service, access: access, index: index)
                            }
                            return try paired ? service.queries.sync(execute: encode) : encode()
                        }
                        #else
                        let vector = try query.vector(in: photos, service: service, access: access, index: index)
                        result = try local.semanticResults(source, access: access,
                            index: index, vector: vector, keep: keep, flag: flag)
                        #endif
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
                        var failed = SearchScope.Results()
                        #if LUMA2
                        if query != .pending, query != .personCandidates {
                            failed.counts.semanticIssue = "语义搜索暂不可用 · 可改用普通文字或筛选条件"
                        }
                        #endif
                        publish(failed)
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
