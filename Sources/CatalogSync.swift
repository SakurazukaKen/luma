import AppKit

private struct RatingRequest {
    let shot: Shot
    let binding: CatalogBinding
    let first: Bool
    let stars: Int
    let version: Set<UUID>

    var key: RatingCheck {
        RatingCheck(binding, version: version)
    }

    var outgoing: Bool {
        first ? stars > 0 && binding.lightroom == 0 : binding.lightroom != stars || binding.version != version
    }

    var line: String {
        let desired = outgoing ? String(stars) : "-"
        return "\(binding.image)\t\(binding.lightroom)\t\(desired)\t\(binding.path)\n"
    }
}

// Short-lived feedback is tied to the exact master and local version.
private struct RatingCheck: Hashable {
    let image: Int64
    let path: String
    let photo: String
    let version: Set<UUID>

    init(_ binding: CatalogBinding, version: Set<UUID>? = nil) {
        image = binding.image
        path = binding.path
        photo = binding.photo
        self.version = version ?? binding.version
    }
}

struct PendingRating {
    enum Reason {
        case missing, conflict, identity, merge, original, clear, send, readback, preserve, unavailable

        var category: Category {
            switch self {
            case .clear, .send, .readback, .preserve: return .sync
            case .missing: return .missing
            case .unavailable: return .unavailable
            case .conflict, .identity, .merge, .original: return .review
            }
        }
    }
    let path: String
    let local: RatingState?
    let lightroom: Int?
    let common: Int?
    let reason: Reason
    enum Bridge: Equatable { case waiting, timeout, differentCatalog(String), incomplete }
    var bridge: Bridge?

    enum Category: String, CaseIterable {
        case sync = "待同步", missing = "待导入", review = "待核对", unavailable = "目录不可读"
    }
    var category: Category { reason.category }
}

struct CatalogQueue {
    var observed: Date?
    private(set) var entries = [PendingRating]()
    private(set) var counts = [PendingRating.Category: Int]()

    mutating func append(_ row: PendingRating) {
        entries.append(row)
        counts[row.category, default: 0] += 1
    }
}

private struct RatingTimeout: LocalizedError {
    let hint: String?
    var errorDescription: String? {
        if hint != nil { return "\(bridgeName) 上次报告了其他目录，请检查是否已打开指定目录" }
        return "等待回读超时，请打开指定目录并启用 \(bridgeName)"
    }
}

private struct RatingPlan {
    var pendingImport = 0, review = 0
    var requests = [RatingRequest]()

    init(_ shots: [Shot], groups: [String: CatalogGroup]?, bindings: [Int64: CatalogBinding],
         snapshot: RatingSnapshot, versions: [String: Set<UUID>], originals: [String: String],
         feedback: [RatingCheck: PendingRating.Bridge] = [:], prior: [RatingCheck: Int] = [:],
         inspect: ((PendingRating) -> Void)? = nil) {
        func confirmed(_ saved: CatalogBinding, _ local: RatingState) -> Int? {
            if let value = prior[RatingCheck(saved)] { return value }
            guard local.conflict == nil, saved.luma == saved.lightroom else { return nil }
            return saved.luma
        }
        // Missing catalog data means unknown, never an empty catalog. Show
        // outstanding local intent against the last exact path and identity.
        guard let groups else {
            let byPath = Dictionary(grouping: bindings.values, by: \.path)
            for shot in shots {
                guard let digest = shot.evidence?.digest else { continue }
                let local = snapshot.rating(shot)
                let path = shot.path(shot.photoName ?? shot.main)
                let known = byPath[path]?.filter { $0.photo == digest } ?? []
                let saved = known.count == 1 ? known.first : nil
                guard !local.choices.isEmpty || saved != nil else { continue }
                if let saved, local.conflict == nil, saved.lightroom == local.stars,
                   saved.version == versions[digest] ?? [] { continue }
                let common = snapshot.corrections.sharedDigest(shot) == digest
                    ? saved.flatMap { confirmed($0, local) } : nil
                inspect?(PendingRating(path: path, local: local, lightroom: nil, common: common, reason: .unavailable))
            }
            return
        }
        let bound = Set(bindings.values.map(\.photo))
        var seen = Set<String>(), ambiguous = Set<String>()
        for shot in shots where groups[shot.id]?.main(shot) != nil {
            if let digest = shot.evidence?.digest, !seen.insert(digest).inserted { ambiguous.insert(digest) }
        }
        for shot in shots {
            guard let evidence = shot.evidence else { continue }
            let digest = evidence.digest
            let local = snapshot.rating(shot)
            let main = groups[shot.id]?.main(shot)
            let saved = main.flatMap { bindings[$0.id] }
            let path = shot.path(shot.photoName ?? shot.main)
            func record(_ reason: PendingRating.Reason, _ bridge: PendingRating.Bridge? = nil) {
                if reason.category == .review { review += 1 }
                if reason.category == .missing { pendingImport += 1 }
                guard let inspect else { return }
                let common = saved.flatMap { binding -> Int? in
                    guard reason != .identity, reason != .original, binding.path == path,
                          binding.photo == digest else { return nil }
                    return confirmed(binding, local)
                }
                inspect(PendingRating(path: path, local: local, lightroom: main?.rating,
                                      common: common, reason: reason, bridge: bridge))
            }
            guard let main else {
                if groups[shot.id] != nil {
                    // A same-stem group without one exact master needs review.
                    record(.identity)
                } else if !local.choices.isEmpty {
                    record(.missing)
                }
                continue
            }
            guard snapshot.corrections.sharedDigest(shot) != nil, !ambiguous.contains(digest), originals[shot.id] == digest else {
                record(.identity)
                continue
            }
            guard local.conflict == nil else { record(.conflict); continue }
            let version = versions[digest] ?? []
            let binding: CatalogBinding
            if let saved {
                guard saved.path == path, saved.photo == digest else { record(.identity); continue }
                if saved.lightroom == main.rating && main.rating == local.stars && saved.version == version { continue }
                binding = saved
            } else {
                // Newly imported master. Different positives and disputed clears need the review panel.
                guard !bound.contains(digest) else { record(.identity); continue }
                guard main.rating == 0 || local.choices.isEmpty || local.stars == main.rating else {
                    record(.merge)
                    continue
                }
                binding = CatalogBinding(image: main.id, path: path, photo: digest, lightroom: main.rating,
                                         luma: local.stars, version: version)
            }
            guard (try? PhotoEvidence.read(file(path), cached: evidence)) == evidence else {
                record(.original)
                continue
            }
            let request = RatingRequest(shot: shot, binding: binding, first: saved == nil,
                                        stars: local.stars, version: version)
            if inspect != nil {
                let reason: PendingRating.Reason
                if request.outgoing { reason = local.stars == 0 ? .clear : .send }
                else if request.first && local.choices.isEmpty { reason = .preserve }
                else { reason = .readback }
                record(reason, feedback[request.key])
            } else {
                requests.append(request)
            }
        }
    }
}

// The journal and catalog bindings are the durable queue. A bridge request
// lives only for one reconciliation attempt and can never trigger an import.
final class CatalogSync {
    enum Mode: String, CaseIterable { case off = "关闭", manual = "手动", automatic = "自动" }
    private let store: PreferenceStore
    private let folder: URL
    private let timeout: TimeInterval
    // Only the main queue publishes a request or cancels an attempt. A worker
    // from a previous mode must not publish another batch or finish a newer run.
    private var attempt: UUID?
    private var published: URL?
    private var reading: CatalogIndex?
    private var feedbackCatalog: URL?
    private var feedback = [RatingCheck: PendingRating.Bridge]()
    // A conflict advances the remote branch, not the common value. Retain
    // the previous agreement while known, never infer it from a disputed head.
    private var commonBeforeConflict = [RatingCheck: Int]()
    var running: Bool { attempt != nil }
    private(set) var status = "尚未同步"
    private var lastCheck: (catalog: URL, date: Date)?
    var checked: Date? { lastCheck?.catalog == selected ? lastCheck?.date : nil }

    init(store: PreferenceStore, folder: URL, timeout: TimeInterval = 8) {
        self.store = store
        self.folder = folder
        self.timeout = timeout
    }

    #if LUMA_PREVIEW
    var selected: URL? { nil }
    #else
    var selected: URL? { store.string(forKey: "ratingCatalog").map(file) }
    #endif

    struct Revision: Equatable {
        let catalog: URL?
        let generation: UUID
        let loading: Bool
        let ratings: UInt64
        let attempt: UUID?
        let sent: Bool
        let checked: Date?
    }

    func revision(_ browser: Browser) -> Revision {
        Revision(catalog: selected, generation: browser.macGeneration, loading: browser.macLoading,
                 ratings: browser.db.identities.ratingRevision, attempt: attempt,
                 sent: published != nil, checked: checked)
    }

    func inspect(_ browser: Browser, readCatalog: Bool, completion: @escaping (Result<CatalogQueue, Error>) -> Void) {
        guard let catalog = selected else {
            completion(.failure(fault("尚未指定评分目录")))
            return
        }
        guard !browser.macLoading, browser.mac.requestedCatalog == catalog else {
            completion(.failure(fault("等待加载指定的 LrC 目录")))
            return
        }
        let generation = browser.macGeneration
        let library = browser.db.url
        let shots = browser.mac.managedPhotos
        let index = reading ?? browser.mac.catalogIndex
        let cached = index.url == catalog ? index.data : nil
        let observed = index.observed
        let feedback = feedbackCatalog == catalog ? self.feedback : [:]
        let prior = feedbackCatalog == catalog ? commonBeforeConflict : [:]
        let snapshot = RatingSnapshot(browser.db, includingPrevious: false)
        let versions = browser.db.identities.version
        let originals = browser.db.identities.initialPhoto
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                // A manual rescan belongs to this view only. Never replace a
                // successful plug-in readback or acknowledge an edit here.
                let groups = readCatalog ? try? LocalIndex.catalogInfo(catalog) : cached
                var rows = CatalogQueue()
                if groups != nil { rows.observed = readCatalog ? Date() : observed }
                guard !shots.isEmpty else { return rows }
                let bindings = try CatalogBinding.read(catalog, library: library)
                _ = RatingPlan(shots, groups: groups, bindings: bindings, snapshot: snapshot,
                               versions: versions, originals: originals, feedback: feedback, prior: prior) { rows.append($0) }
                return rows
            }
            DispatchQueue.main.async { [self] in
                guard browser.macGeneration == generation, selected == catalog else {
                    completion(.failure(fault("目录已变化，请刷新列表")))
                    return
                }
                completion(result)
            }
        }
    }

    var mode: Mode {
        guard let path = store.string(forKey: "ratingCatalog"),
              path == store.string(forKey: "ratingSyncCatalog"),
              let value = store.string(forKey: "ratingSyncMode") else { return .off }
        return Mode(rawValue: value) ?? .off
    }

    func cancel() {
        guard running else { return }
        attempt = nil
        reading = nil
        feedback = [:]
        if let published {
            try? fm.removeItem(at: published)
            self.published = nil
        }
        status = "同步已停止，未确认的评分将在下次同步时重新核对"
    }

    func configure(_ mode: Mode, _ browser: Browser) throws {
        let previous = self.mode
        if mode != .off {
            guard !browser.macLoading, let catalog = browser.mac.requestedCatalog,
                  previous != .off || browser.mac.catalog == catalog,
                  catalog.path == store.string(forKey: "ratingCatalog") else {
                throw fault("请先在「LrC 主照片评分核对」指定目录并确认首次合并")
            }
            // An empty catalog can still have pending edits for future imports.
            if previous == .off, try browser.db.identities.catalogBindings(catalog).isEmpty {
                let destination = browser.db.directory.appendingPathComponent("Before-LrC-" + UUID().uuidString)
                try Ratings.writeBackup(browser.db.db, to: destination)
            }
            store.set(catalog.path, forKey: "ratingSyncCatalog")
        }
        if mode != previous { cancel() }
        store.set(mode.rawValue, forKey: "ratingSyncMode")
    }

    func run(_ browser: Browser, manual: Bool = false) {
        guard !running, mode == .automatic || (manual && mode == .manual) else { return }
        guard !browser.macLoading, let catalog = browser.mac.requestedCatalog,
              catalog.path == store.string(forKey: "ratingCatalog") else {
            status = "等待加载指定的 LrC 目录"
            return
        }
        let generation = browser.macGeneration
        let db = browser.db
        let library = db.url
        let shots = browser.mac.managedPhotos
        let prior = browser.mac.ratings
        let snapshot = RatingSnapshot(db, includingPrevious: false)
        let versions = db.identities.version
        let originals = db.identities.initialPhoto
        let id = UUID()
        attempt = id
        feedback = [:]
        if feedbackCatalog != catalog { commonBeforeConflict = [:] }
        feedbackCatalog = catalog
        status = "正在核对评分…"
        DispatchQueue.global(qos: .utility).async { [self] in
            let read = Result { try LocalIndex.catalogInfo(catalog) }
            do {
                let groups = try read.get()
                let bindings = try CatalogBinding.read(catalog, library: library)
                let plan = RatingPlan(shots, groups: groups, bindings: bindings, snapshot: snapshot,
                                      versions: versions, originals: originals)
                if !plan.requests.isEmpty {
                    DispatchQueue.main.async { [self] in
                        if attempt == id { reading = CatalogIndex(url: catalog, data: groups) }
                    }
                }
                let (replies, failures, issue) = send(catalog, plan.requests, browser, id)
                var index = CatalogIndex(url: catalog, data: groups)
                for request in plan.requests {
                    let key = request.shot.id
                    guard let stars = replies[request.binding.image],
                          let position = groups[key]?.originals.firstIndex(where: { $0.id == request.binding.image })
                    else { continue }
                    index.data[key]?.originals[position].rating = stars
                }
                for shot in shots {
                    if let main = index.data[shot.id]?.main(shot) { index.include(shot.id, main) }
                }
                let refreshed = index
                let changed = prior != refreshed.ratings
                DispatchQueue.main.async { [self] in
                    guard attempt == id else { return }
                    defer { attempt = nil; published = nil; reading = nil }
                    guard browser.macGeneration == generation, mode != .off,
                          catalog.path == store.string(forKey: "ratingCatalog") else {
                        status = "目录已变化，请重新同步"
                        return
                    }
                    lastCheck = (catalog, Date())
                    feedback = failures
                    let rebuild = changed || browser.mac.catalog == nil
                    browser.mac.catalogIndex = refreshed
                    db.catalogStars = refreshed.ratings
                    do {
                        try finish(browser, catalog, plan: plan, replies: replies, rebuild: rebuild)
                        if manual { browser.toast(issue ?? status) }
                        if let issue { status += "\n" + issue }
                    } catch {
                        status = error.localizedDescription
                        if manual { browser.toast(status) }
                    }
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    guard attempt == id else { return }
                    attempt = nil
                    published = nil
                    guard browser.macGeneration == generation, selected == catalog else {
                        status = "目录已变化，请重新同步"
                        return
                    }
                    lastCheck = (catalog, Date())
                    if case .failure = read, browser.mac.catalog == catalog {
                        browser.mac.catalogIndex = CatalogIndex()
                        db.catalogStars = [:]
                        browser.recount()
                        browser.rebuild(browser.current?.id, at: browser.index)
                    }
                    status = error.localizedDescription
                    if manual { browser.toast(status) }
                }
            }
        }
    }

    private func finish(_ browser: Browser, _ catalog: URL, plan: RatingPlan, replies: [Int64: Int], rebuild: Bool) throws {
        let db = browser.db
        var done = 0, pending = plan.requests.count, conflicts = plan.review
        defer {
            if rebuild || done > 0 {
                browser.recount()
                browser.rebuild(browser.current?.id, at: browser.index)
            }
        }
        for request in plan.requests {
            let saved = request.binding
            let heads = db.identities.version[saved.photo] ?? []
            if heads != request.version, db.conflict(request.shot) != nil {
                conflicts += 1
                pending -= 1
            }
            // A later Mac edit may already be pending. An echo acknowledges only the version sent.
            guard let rating = replies[saved.image], heads == request.version || rating == request.stars else { continue }
            let edit: RatingChange?
            let conflict = request.outgoing && rating != request.stars
            if rating == request.stars {
                edit = nil
            } else {
                if request.first {
                    guard request.stars == 0, rating == saved.lightroom else {
                        conflicts += 1
                        pending -= 1
                        continue
                    }
                } else if rating == saved.lightroom { continue }
                let remote = try db.change(request.shot, to: rating, source: "LrC · " + catalog.path)
                if conflict {
                    // A concurrent Lightroom edit must leave the local branch active.
                    let previous = RatingState(choices: [remote.source: saved.lightroom])
                    edit = RatingChange(id: remote.id, photo: remote.photo,
                                        base: saved.version.subtracting(heads), source: remote.source,
                                        before: previous, after: remote.after, undoOf: nil)
                    conflicts += 1
                } else { edit = remote }
            }
            let next = CatalogBinding(image: saved.image, path: saved.path, photo: saved.photo,
                                      lightroom: rating, luma: rating, version: edit.map { [$0.id] } ?? request.version)
            try db.identities.advance(catalog, from: request.first ? nil : saved, to: next,
                                      heads: heads, edit: edit, conflict: conflict)
            let previous = commonBeforeConflict.removeValue(forKey: RatingCheck(saved))
            if conflict, !request.first, saved.luma == saved.lightroom {
                commonBeforeConflict[RatingCheck(next)] = previous ?? saved.luma
            }
            if let edit, !conflict { browser.history.append(UndoEntry(request.shot, edit)) }
            if heads == request.version { pending -= 1 }
            done += 1
        }
        status = "已核对 \(done) · 待同步 \(pending) · 待导入 \(plan.pendingImport) · 待核对 \(conflicts)"
    }

    private func send(_ catalog: URL, _ requests: [RatingRequest], _ browser: Browser, _ id: UUID)
        -> ([Int64: Int], [RatingCheck: PendingRating.Bridge], String?) {
        var result = [Int64: Int]()
        var failures = [RatingCheck: PendingRating.Bridge]()
        var issue: String?
        // Expiry bounds a single plug-in exchange, even during a large initial merge.
        for start in stride(from: 0, to: requests.count, by: 32) {
            let batch = requests[start...].prefix(32)
            let current = DispatchQueue.main.sync {
                batch.filter { (browser.db.identities.version[$0.binding.photo] ?? []) == $0.version }
            }
            do {
                let replies = try exchange(catalog, current, id)
                for request in current where replies[request.binding.image] == nil {
                    failures[request.key] = .incomplete
                    issue = "\(bridgeName) 未完整回读，请核对主照片"
                }
                result.merge(replies) { _, latest in latest }
            } catch {
                if let timeout = error as? RatingTimeout {
                    for request in current {
                        failures[request.key] = timeout.hint.map(PendingRating.Bridge.differentCatalog) ?? .timeout
                    }
                }
                return (result, failures, error.localizedDescription)
            }
        }
        return (result, failures, issue)
    }

    private func exchange(_ catalog: URL, _ requests: [RatingRequest], _ id: UUID) throws -> [Int64: Int] {
        guard !requests.isEmpty else { return [:] }
        let invalid = CharacterSet(charactersIn: "\t\r\n")
        guard ([catalog.path] + requests.map { $0.binding.path }).allSatisfy({ $0.rangeOfCharacter(from: invalid) == nil })
        else { throw fault("文件路径包含无法传递的字符") }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let request = folder.appendingPathComponent(UUID().uuidString + ".ratings")
        let reply = request.appendingPathExtension("reply")
        defer {
            try? fm.removeItem(at: request)
            try? fm.removeItem(at: reply)
        }
        let limit = Date().addingTimeInterval(timeout)
        let body = catalog.path + "\n\(Int(limit.timeIntervalSinceReferenceDate))\n" + requests.map(\.line).joined()
        let staged = request.appendingPathExtension("part")
        defer { try? fm.removeItem(at: staged) }
        try Data(body.utf8).write(to: staged)
        try DispatchQueue.main.sync {
            guard attempt == id, mode != .off, catalog.path == store.string(forKey: "ratingCatalog")
            else { throw CancellationError() }
            try fm.moveItem(at: staged, to: request)
            published = request
            feedback = Dictionary(requests.map { ($0.key, .waiting) }, uniquingKeysWith: { first, _ in first })
        }
        while Date() < limit {
            guard fm.fileExists(atPath: request.path) else { throw CancellationError() }
            if let text = try? String(contentsOf: reply, encoding: .utf8) {
                var ratings = [Int64: Int]()
                var expected = Set(requests.map(\.binding.image))
                for row in text.split(separator: "\n") {
                    let values = row.split(separator: "\t", omittingEmptySubsequences: false)
                    guard let image = Int64(values[0]) else { continue }
                    // Accept exactly one result for each master in this batch.
                    guard expected.remove(image) != nil, values.count == 2, values[1].count == 1,
                          let rating = Int(values[1]), (0...5).contains(rating) else {
                        ratings[image] = nil
                        continue
                    }
                    ratings[image] = rating
                }
                return ratings
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        // "active" is the last path reported by the plug-in, not a live heartbeat.
        let hint = try? String(contentsOf: folder.appendingPathComponent("active"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let hint, hint != catalog.path, hint.hasPrefix("/"), ext(hint) == "lrcat",
           hint.rangeOfCharacter(from: .controlCharacters) == nil {
            throw RatingTimeout(hint: hint)
        }
        throw RatingTimeout(hint: nil)
    }
}
