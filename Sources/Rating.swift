import Foundation

extension Shot {
    var needsIdentity: Bool { evidence == nil && canRate }

    var canRate: Bool {
        #if LUMA2
        if browseID != nil { return true }
        #endif
        return evidence != nil
    }
}

struct RatingState: Codable, Equatable {
    // An empty set preserves absence of a rating. A named zero is an explicit clear.
    let choices: [String: Int]
    var isValid: Bool {
        choices.allSatisfy { !$0.key.isEmpty && (0...5).contains($0.value) }
    }

    var conflict: [String: Int]? {
        guard choices.count > 1, Set(choices.values).count > 1 else { return nil }
        return choices
    }
    func merging(_ other: RatingChange) -> RatingState {
        var result = choices.isEmpty ? ["未评分": 0] : choices
        let incoming = other.after.choices.isEmpty ? ["未评分": 0] : other.after.choices
        for (source, stars) in incoming {
            let label = result[source] == nil || result[source] == stars ? source : source + " · " + other.id.uuidString
            result[label] = stars
        }
        return RatingState(choices: result)
    }

    var stars: Int { conflict == nil ? choices.values.first ?? 0 : 0 }
}

struct RatingChange: Codable, Equatable {
    let id: UUID
    let photo: String
    let base: Set<UUID>
    let source: String
    let before: RatingState
    let after: RatingState
    let undoOf: UUID?
    // Original rating rows have no field. The SQLite journal indexes each
    // independent membership under its own key, keeping legacy keys intact.
    var field: String? = nil
    // UTC milliseconds at the gesture. Missing on old imports and Lightroom
    // observations that do not tell us when the user actually changed a star.
    var at: Int64? = nil
    var offset: Int64? = nil
    var device: UUID? = nil
    static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    // Only browse_change retains a folder and member names for later
    // verification. Both assigned(to:) and shared construct path-free events.
    var localFiles: [String]? = nil
    // A receipt-linked selection may already show a shared version. Its
    // parents belong to the SHA journal, not the temporary browse journal.
    struct Observed: Codable, Equatable {
        let photo: String
        let versions: Set<UUID>
    }
    var observed: Observed? = nil
    var key: String { Self.key(photo, field) }
    var localOnly: Bool { photo.hasPrefix("local:") }

    func assigned(to photo: String) -> Self {
        let parents = observed.flatMap { base.isEmpty && $0.photo == photo ? $0.versions : nil } ?? base
        return Self(id: id, photo: photo, base: parents, source: source, before: before, after: after, undoOf: undoOf, field: field,
                    at: at, offset: offset, device: device)
    }
    static func key(_ photo: String, _ field: String?) -> String {
        field.map { photo + "\u{1f}" + $0 } ?? photo
    }

    static func photoID(_ key: String) -> String {
        String(key.prefix { $0 != "\u{1f}" })
    }
}

// A background search reads a stable snapshot without retaining the writable SQLite connection.
struct RatingSnapshot {
    let colorSearch: ColorSearch
    let corrections: PhotoCorrections
    let current: [String: RatingState]
    let fields: [String: Set<String>]
    let ratings: [String: Int]
    let legacy: [String: [String: Int]]
    let backupState: [String: Filter]
    let catalogStars: [String: Int]
    let present: Set<String>
    let locations: [String: String]
    let cached: [String: PhotoEvidence]
    #if LUMA2
    private let includingPrevious: Bool
    #endif

    init(_ db: Ratings, includingPrevious: Bool = true) {
        colorSearch = db.colorSearch
        #if LUMA2
        self.includingPrevious = includingPrevious
        var snapshot = db.identities.corrections
        if !includingPrevious { snapshot.previousCopies = PreviousCopies() }
        corrections = snapshot
        #else
        corrections = db.identities.corrections
        #endif
        current = db.identities.current
        fields = db.identities.fields
        ratings = db.identities.ratings
        legacy = db.legacy.positiveStars
        backupState = db.backupState
        catalogStars = db.catalogStars
        present = db.present
        locations = db.locations
        cached = db.identities.cached
    }

    func knownStars(_ shot: Shot) -> Int? {
        guard shot.canRate else { return nil }
        let state = rating(shot)
        return state.conflict == nil ? state.stars : nil
    }

    func rating(_ shot: Shot) -> RatingState {
        guard shot.canRate else { return RatingState(choices: [:]) }
        let key = corrections.identity(shot)
        #if LUMA2
        if includingPrevious, key == shot.browseID, current[key] == nil,
           let hint = shot.browseVersion?.ratingHint, let proof = cached[shot.id],
           hint == BrowseVersion.RatingHint(proof, for: shot) {
            return rating(identity: corrections.detached[PhotoCopy(path: shot.id, digest: hint.digest)] ?? hint.digest)
        }
        #endif
        return rating(identity: key)
    }

    func rating(identity key: String) -> RatingState {
        #if LUMA2
        if !corrections.previousCopies.isEmpty, let state = current[corrections.previousCopies.journal(key)],
           !state.choices.isEmpty { return state }
        #endif
        if let state = current[key] { return state }
        if let stars = ratings[key] { return RatingState(choices: ["Mac": stars]) }
        if let values = legacy[key] { return RatingState(choices: values) }
        #if LUMA2
        return RatingState(choices: corrections.previousCopies.stars[key] ?? [:])
        #else
        return RatingState(choices: [:])
        #endif
    }

    func onDisk(_ shot: Shot) -> Bool {
        if present.contains(shot.id) { return true }
        guard let local = locations[shot.id], present.contains(local) else { return false }
        if let digest = shot.evidence?.digest { return cached[local]?.digest == digest }
        return shot.unidentified != true
    }
}

extension Ratings {
    func rating(_ shot: Shot) -> RatingState { RatingSnapshot(self).rating(shot) }
    func knownStars(_ shot: Shot) -> Int? { RatingSnapshot(self).knownStars(shot) }

    func change(_ shot: Shot, to stars: Int, source: String = "Mac") throws -> RatingChange {
        guard shot.canRate else { throw fault("无法确认照片身份，请连接原片并刷新") }
        #if LUMA2
        let digest = identities.corrections.ratingKey(shot, pending: identities.pendingLocal)
        #else
        let digest = identity(shot)
        #endif
        guard (0...5).contains(stars), !source.isEmpty else { throw fault("评分或来源无效") }
        // Only the original selection may authorize promotion of its journal.
        let localFiles = identities.pendingLocal[digest]
        var edit = RatingChange(id: UUID(), photo: digest, base: identities.version[digest] ?? [],
                            source: source, before: rating(shot),
                            after: RatingState(choices: [source: stars]), undoOf: nil,
                            at: source.hasPrefix("Mac") ? RatingChange.now : nil,
                            offset: source.hasPrefix("Mac") ? identities.clockOffset : nil,
                            localFiles: digest.hasPrefix("local:") ? localFiles ?? [shot.folder] + shot.files : nil)
        #if LUMA2
        let photo = identity(shot)
        if edit.localOnly, edit.base.isEmpty, photo != digest, let parents = identities.version[photo] {
            edit.observed = .init(photo: photo, versions: parents)
        }
        #endif
        return edit
    }

    func apply(_ change: RatingChange) throws {
        guard !change.photo.isEmpty, !change.source.isEmpty,
              change.before.isValid, change.after.isValid,
              change.undoOf != nil || (change.after.choices.count == 1 && change.after.choices[change.source] != nil)
        else { throw fault("评分内容或来源无效") }
        try identities.append(change)
    }

    func history(_ shot: Shot, field: String? = nil) throws -> [RatingChange] {
        guard shot.canRate else { return [] }
        #if LUMA2
        if field == nil { return try identities.history(identities.corrections.ratingKey(shot, pending: identities.pendingLocal)) }
        #endif
        return try identities.history(RatingChange.key(identity(shot), field))
    }

    @discardableResult
    func set(_ shot: Shot, _ stars: Int) throws -> RatingChange {
        let edit = try change(shot, to: stars)
        try apply(edit)
        return edit
    }

    func undo(_ edit: RatingChange, expecting version: UUID) throws -> RatingChange {
        let photo = identities.corrections.confirmed[edit.photo] ?? edit.photo
        let undo = RatingChange(id: UUID(), photo: photo, base: [version], source: "Mac",
                                before: edit.after, after: edit.before, undoOf: edit.id, field: edit.field,
                                at: RatingChange.now, offset: identities.clockOffset,
                                localFiles: photo == edit.photo ? edit.localFiles : nil)
        try apply(undo)
        return undo
    }
}
