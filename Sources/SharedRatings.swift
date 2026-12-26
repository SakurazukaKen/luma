import CryptoKit
import Foundation

enum RatingExchangeInterrupted: Error { case protection }

private func sharedSource(_ name: String) -> String {
    // A catalog path and a verified old path are local identifiers.
    guard name.contains("/") else { return name }
    let hash = SHA256.hash(data: Data(name.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    return (name.hasPrefix("LrC") ? "LrC · " : "旧评分 · ") + hash
}

extension RatingChange {
    var shared: RatingChange {
        func redact(_ state: RatingState) -> RatingState {
            var values = [String: Int]()
            for (key, stars) in state.choices { values[sharedSource(key)] = stars }
            return RatingState(choices: values)
        }
        return RatingChange(id: id, photo: photo, base: base, source: sharedSource(source),
                            before: redact(before), after: redact(after), undoOf: undoOf, field: field,
                            at: at, offset: offset, device: device)
    }
}

struct RatingPage: Decodable {
    struct Event: Decodable {
        struct Metadata: Decodable {
            let field: String
            let initial: Bool
        }
        let edit: RatingChange
        let actor: String
        let accepted: Bool
        let retired: [UUID]
        let metadata: Metadata

        enum CodingKeys: CodingKey { case edit, actor, accepted, retired }
        init(from decoder: Decoder) throws {
            let data = try decoder.container(keyedBy: CodingKeys.self)
            edit = try data.decode(RatingChange.self, forKey: .edit)
            metadata = try data.decode(Metadata.self, forKey: .edit)
            retired = try data.decodeIfPresent([UUID].self, forKey: .retired) ?? []
            actor = try data.decode(String.self, forKey: .actor)
            accepted = try data.decode(Bool.self, forKey: .accepted)
        }
    }
    struct Receipt: Decodable {
        let id: UUID
        let status: String
    }
    let events: [Event]
    let receipts: [Receipt]
    let cursor: UUID?
    let reset: Bool
    let complete: Bool
}

extension Browser {
    func exchangeSharedRatings(_ device: MacDevice, root path: String, protection: ProtectionPage) throws {
        #if LUMA2
        guard !db.owner({ holds.holds(.ratings) || holds.holds(.manual) || !holds.ratingHolds.isEmpty }) else { return }
        #endif
        let flag = StopFlag()
        guard let (scope, cursor, corrections, credential) = DispatchQueue.main.sync(execute: {
            () -> (UnifiedLibrary, String, Int, () throws -> MacDevice?)? in
            guard root == path, let state = sharedCheckpoint, state.root == path, state.complete,
                  state.ratingMode == .automatic, state.ratingService == device.serviceID,
                  state.ratingsReconciled == true, sharedSync == nil, scanning == nil, copying == nil,
                  !clearingAnalysis, ratingExchange == nil
            else { return nil }
            ratingExchange = flag
            return (combined, state.cursor, db.identities.corrections.events.count, sharedDevice)
        }) else { return }
        func validate() throws {
            guard !flag.value, root == path, sharedCheckpoint?.cursor == cursor,
                  sharedRatingMode == .automatic, sharedCheckpoint?.ratingService == device.serviceID,
                  db.identities.corrections.events.count == corrections, sharedSync == nil,
                  scanning == nil, copying == nil, !clearingAnalysis else { throw CancellationError() }
        }
        var refresh = false
        defer {
            DispatchQueue.main.sync {
                if ratingExchange === flag { ratingExchange = nil }
                guard refresh, root == path, scanning == nil else { return }
                rebuild(current?.id, at: index)
            }
        }
        try db.exchange(device, flag: flag, accepts: scope.shares, protection: protection, beforeSending: {
            guard try credential() == device else { throw DeviceFailure.credential }
            try DispatchQueue.main.sync(execute: validate)
        }, afterPull: {
            #if LUMA2
            let edits = try verifiedRatingEdits(flag: flag, includePrevious: true)
            let photos = Set(edits.compactMap { $0.evidence?.digest }.filter(scope.shares))
            let known = Set(previousRatings().keys.filter(scope.shares))
            try db.owner {
                try validate()
                try promoteRatingEdits(edits, matching: photos)
            }
            try preparePreviousRatings(known, flag: flag)
            #endif
        }, apply: { [self] page, cursor in
            try validate()
            refresh = try receiveSharedRatings(page, after: cursor) || refresh
        })
        if let snapshot = try SharedLibrary(db.url).snapshot(root: path) {
            let photos = db.owner { Set(snapshot.photos.compactMap(db.identities.corrections.sharedDigest)) }
            try syncPhotoSets(device, snapshot: snapshot, photos: photos, flag: flag) {
                guard try credential() == device else { throw DeviceFailure.credential }
                try db.owner(validate)
            }
        }
        try DispatchQueue.main.sync {
            try validate()
            sharedRatingMessage = Date().formatted(date: .omitted, time: .shortened) + " 已核对"
        }
    }

    // Refresh just the affected counters. Echoes acknowledge a version without
    // moving the selection or rebuilding a large search.
    func receiveSharedRatings(_ page: RatingPage, after cursor: UUID?, stream: RatingStream = .all) throws -> Bool {
        if page.events.isEmpty, page.cursor == cursor, !page.reset || cursor == nil { return false }
        let ids = Set(page.events.filter { $0.metadata.field == "rating" }.map { $0.edit.photo })
        var previous = [String: RatingState]()
        for id in ids {
            if let copy = combined.copies(id).first { previous[id] = db.rating(copy) }
        }
        let scene = photoSearch.usesScene
        let marks = Set(page.events.compactMap { event -> String? in
            let field = event.metadata.field
            if photoSearch.usesCollection(field) || scene && (field.hasPrefix("tag:机位：") ||
                field.hasPrefix("tag:" + SceneMarks.backgroundPrefix)) { return event.edit.key }
            return nil
        })
        // A conflict and a confirmed removal differ for strict exclusions.
        func membership(_ key: String) -> Bool? {
            let state = db.identities.current[key]
            return state?.conflict == nil ? state?.stars == 1 : nil
        }
        let before = marks.map(membership)
        try db.identities.receiveRatings(page, after: cursor, stream: stream)
        #if LUMA2
        // A cached day can contain a photo outside the loaded selection.
        let ratings = RatingSnapshot(db)
        for id in ids { updateDateRating(id, rated: (1...5).contains(ratings.rating(identity: id).stars)) }
        #endif
        var refresh = before != marks.map(membership) || ((scene || photoSearch.hasCollections) && page.reset && cursor != nil)
        for (id, old) in previous {
            let copies = combined.copies(id)
            guard let first = copies.first else { continue }
            let next = db.rating(first)
            guard old != next else { continue }
            if next.conflict != nil && combined.shares(id) { combined.sharedConflicts.insert(id) }
            else { combined.sharedConflicts.remove(id) }
            let rated = (next.stars > 0 ? 1 : 0) - (old.stars > 0 ? 1 : 0)
            let eligible = (next.conflict == nil ? 1 : 0) - (old.conflict == nil ? 1 : 0)
            if resultCounts.choices != nil {
                if eligible != 0 { refresh = true }
                else if resultCounts.choices?.members.contains(id) == true { resultCounts.choices?.rated += rated }
            }
            let included = copies.filter { exclusion($0.folder) == nil && $0.unidentified != true }
            if !included.isEmpty {
                combined.rated += rated
                combined.eligible += eligible
            }
            for copy in included {
                if db.present.contains(copy.id) {
                    macRated += rated
                    macEligibleCount += eligible
                    if db.catalogStars[copy.id] == 0 { lrZeroCount += eligible - rated }
                } else {
                    countRated += rated
                    eligibleCount += eligible
                }
            }
            if filter.usesRating || filter == .ratingConflict || photoSearch.usesRating { refresh = true }
        }
        if !page.events.isEmpty { needsDisplay = true }
        return refresh
    }

    // Network waits never hold the SQLite writer. Capture each batch on the
    // owner queue so a simultaneous Mac edit retains its actual observed base.
    @discardableResult
    func syncRatings(_ device: LibraryDevice, snapshot: SharedSnapshot, flag: StopFlag, mode: SharedRatingMode,
                     protection: ProtectionPage? = nil, incremental: Bool = false) throws -> [String] {
        #if LUMA2
        let paused = db.owner { holds.holds(.ratings) }
        let excluded = db.owner { holds.ratingHolds }
        let manual = db.owner { !holds.holds(.manual) }
        db.owner { if !paused { syncingRatings = flag } }
        defer { db.owner { if syncingRatings === flag { syncingRatings = nil } } }
        #else
        let paused = false, manual = true
        let excluded = Set<String>()
        #endif
        let corrections = DispatchQueue.main.sync { db.identities.corrections }
        let photos = Set(snapshot.photos.compactMap(corrections.sharedDigest))
        var local = Set<String>()
        #if LUMA2
        if mode != .off {
            let paired = mode == .automatic && protection != nil
            try prepareSharedEdits(photos, flag: flag, includePrevious: true, includeManaged: paired)
            if paired { local = Set(try localRatingPhotos(excluding: photos, flag: flag).keys) }
        }
        #endif
        if incremental && mode != .off {
            try db.owner {
                // A pre-upgrade automatic checkpoint can resume directly on
                // the incremental path before a fresh inventory is needed.
                if db.identities.ratingLibrary == nil {
                    try db.identities.prepareSharing([], legacy: [:])
                }
            }
        }
        if !incremental {
            try db.owner {
                try db.index([], receipts: photoReceipts(transfers.jobs))
                if mode != .off {
                    try db.identities.prepareSharing(photos, legacy: db.legacy.positiveStars)
                    if protection != nil { try db.identities.selectRatingService(device.serviceID) }
                    else { job = "正在核对共享评分与整理记录" }
                }
            }
        }
        if mode != .off && (manual || !paused) {
            #if LUMA2
            let stream: RatingStream = paused ? .marks : manual ? .all : .stars
            #else
            let stream = RatingStream.all
            #endif
            var refresh = false
            defer {
                if refresh { db.owner { rebuild(current?.id, at: index, preserveView: true) } }
            }
            try db.exchange(device, flag: flag, accepts: { photos.contains($0) && !excluded.contains($0) },
                            localOriginals: local.subtracting(excluded), protection: protection,
                            beforeSending: {
                #if LUMA2
                guard self.db.owner({ self.holds.holds(.ratings) == paused && self.holds.holds(.manual) == !manual &&
                    self.holds.ratingHolds == excluded }) else { throw CancellationError() }
                #endif
            }, stream: stream, afterPull: {
                #if LUMA2
                try preparePreviousRatings(photos, flag: flag)
                #endif
            }, apply: { [self] page, cursor in
                if incremental { refresh = try receiveSharedRatings(page, after: cursor, stream: stream) || refresh }
                else { try db.identities.receiveRatings(page, after: cursor, stream: stream) }
            })
        }
        #if LUMA2
        guard manual else { return [] }
        #endif
        let frames = Set(snapshot.photos.compactMap {
            corrections.sharedDigest($0) == nil ? nil : $0.annotationVersion
        })
        var deferred = [String]()
        func exchange(_ name: String, _ run: () throws -> Void) throws {
            do { try run() }
            catch DeviceFailure.unauthorized { throw DeviceFailure.unauthorized }
            catch is CancellationError { throw CancellationError() }
            catch {
                guard protection != nil, !flag.value else { throw error }
                deferred.append(name + " · " + error.localizedDescription)
            }
        }
        if mode != .off {
            try exchange("套图") { try syncPhotoSets(device, snapshot: snapshot, photos: photos, flag: flag) }
        }
        try exchange("人物标注") { try db.exchangePeople(device, frames: frames, flag: flag) }
        try exchange("智能相册") { try db.exchangeViews(device, photos: photos, flag: flag) }
        try exchange("姿态") { try db.exchangePoses(device, flag: flag) }
        return deferred
    }
}

extension Ratings {
    func exchange(_ device: LibraryDevice, photos: Set<String>, flag: StopFlag = StopFlag()) throws {
        try exchange(device, flag: flag, accepts: photos.contains)
    }

    func exchange(_ device: LibraryDevice, flag: StopFlag, accepts: (String) -> Bool,
                  localOriginals: Set<String> = [], protection: ProtectionPage? = nil, beforeSending: () throws -> Void = {},
                  stream: RatingStream = .all, afterPull: () throws -> Void = {},
                  apply: ((RatingPage, UUID?) throws -> Void)? = nil) throws {
        try owner {
            if protection == nil { try identities.selectRatingService(device.serviceID) }
            else if try identities.ratingService() != device.serviceID { throw DeviceFailure.identity }
        }
        // The eligibility snapshot is read on the caller's queue, off the editor.
        let journal = try SyncJournal(url)
        var pull = true, prepared = false
        while !flag.value {
            if !pull && !prepared {
                try afterPull()
                prepared = true
            }
            let cursor = try owner { try identities.ratingCursor(stream: stream) }
            let batch = try pull ? [] : journal.pendingRatings(where: accepts, flag: flag, stream: stream, localOriginals: localOriginals)
            if flag.value || (!pull && batch.isEmpty) { return }
            let edits = try batch.map { edit, initial -> [String: Any] in
                var data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(edit.shared)) as! [String: Any]
                data["field"] = edit.field ?? "rating"
                data["initial"] = initial
                return data
            }
            var request: [String: Any] = ["edits": edits]
            let originals = Set(batch.map { $0.0.photo }).intersection(localOriginals)
            if !originals.isEmpty { request["localOriginals"] = originals.sorted() }
            request["cursor"] = cursor?.uuidString
            request["protection"] = protection?.stamp
            if stream != .all { request["scope"] = stream.rawValue }
            try beforeSending()
            if flag.value { return }
            let sentAt = RatingChange.now
            if let library = owner({ identities.ratingLibrary }) {
                request["library"] = library.uuidString.lowercased()
                request["sentAt"] = sentAt
            }
            let response = try device.call("ratings.sync", request)
            if flag.value { return }
            if stream != .all { try beforeSending() }
            if response["state"] as? String == "wrong-library" { throw DeviceFailure.identity }
            if let id = response["library"] as? String, let library = UUID(uuidString: id),
               let server = (response["serverTime"] as? NSNumber)?.int64Value {
                let received = RatingChange.now
                try owner {
                    try identities.calibrate(library, offset: server - (sentAt + received) / 2)
                }
            }
            if protection != nil {
                if response["changed"] as? Bool == true { throw RatingExchangeInterrupted.protection }
                // An older server can answer a pull, but cannot safely accept
                // automatic writes. Keep pending work for an explicit sync.
                guard response["protected"] as? Bool == true else { throw DeviceFailure.incompatible }
            }
            let page = try JSONDecoder().decode(RatingPage.self, from: JSONSerialization.data(withJSONObject: response))
            if stream != .all {
                guard response["scope"] as? String == stream.rawValue,
                      page.events.allSatisfy({ stream.accepts(star: $0.metadata.field == "rating") })
                else { throw DeviceFailure.incompatible }
            }
            guard page.receipts.map(\.id) == batch.map({ $0.0.id }),
                  page.receipts.allSatisfy({ ["accepted", "stale"].contains($0.status) }) else {
                throw fault("评分或整理记录未全部送达，请核对身份后重试。待提交记录已保留。")
            }
            try owner {
                if let apply { try apply(page, cursor) }
                else { try identities.receiveRatings(page, after: cursor, stream: stream) }
            }
            journal.received(page)
            pull = !page.complete
        }
    }
}

struct RatingDecision: Identifiable {
    enum Choice { case local, remote, highest }
    let shot: Shot
    let id: String
    let base: Set<UUID>
    let local: Int?
    let remote: Int?
    let highest: Int?

    func value(_ choice: Choice) -> Int? {
        switch choice {
        case .local: return local
        case .remote: return remote
        case .highest: return highest
        }
    }
}

extension Browser {
    func ratingDecisions() throws -> [RatingDecision] {
        var seen = Set<String>()
        var rows = [RatingDecision]()
        for shot in library {
            guard let id = db.identities.corrections.sharedDigest(shot), let choices = db.conflict(shot),
                  seen.insert(id).inserted else { continue }
            let heads = try db.identities.ratingOrigins(id)
            func value(_ local: Bool) -> Int? {
                let stars = Set(heads.filter { $0.local == local }.flatMap { $0.edit.after.choices.values })
                return stars.count == 1 ? stars.first : nil
            }
            let initial = !heads.isEmpty && heads.allSatisfy(\.initial) && !choices.values.contains(0)
            rows.append(RatingDecision(shot: shot, id: id, base: Set(heads.map { $0.edit.id }),
                                       local: value(true), remote: value(false),
                                       highest: initial ? choices.values.max() : nil))
        }
        return rows
    }

    func resolveRatings(_ rows: [RatingDecision], choosing choice: RatingDecision.Choice) throws {
        let edits = try rows.map { row in
            guard let stars = row.value(choice), db.identities.corrections.sharedDigest(row.shot) == row.id,
                  db.identities.version[row.id] == row.base else {
                throw fault("请重新核对冲突和来源")
            }
            return try db.change(row.shot, to: stars)
        }
        try db.identities.resolveRatings(edits)
        for (row, edit) in zip(rows, edits) { history.append(UndoEntry(row.shot, edit)) }
        recount()
        rebuild(current?.id, at: index)
    }
}


protocol VersionPage: Decodable {
    var complete: Bool { get }
    var reset: Bool { get }
}

extension Ratings {
    func owner<T>(_ action: () throws -> T) rethrows -> T {
        if Thread.isMainThread { return try action() }
        return try DispatchQueue.main.sync(execute: action)
    }

    // Pull all pages before replaying offline versions. The caller decides
    // what may be sent and which records a rollback makes eligible to retry.
    func exchangeVersions<Item: Encodable, Page: VersionPage>(
        _ device: LibraryDevice, operation: String, flag: StopFlag, cursor: String?,
        options: [String: Any] = [:], pending: () throws -> [Item], apply: (Page) throws -> String?
    ) throws {
        var cursor = cursor, pulling = true
        while !flag.value {
            let edits = try pulling ? [] : owner(pending)
            if !pulling && edits.isEmpty { return }
            var request = options
            request["edits"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(edits))
            request["cursor"] = cursor
            let reply = try device.call(operation, request)
            let page = try JSONDecoder().decode(Page.self, from: JSONSerialization.data(withJSONObject: reply))
            if page.reset { cursor = nil }
            if let last = try owner({ try apply(page) }) { cursor = last }
            pulling = !page.complete
        }
    }
}
