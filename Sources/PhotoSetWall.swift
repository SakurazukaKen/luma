import Foundation
import ImageIO

// Shared file paths may be unmounted. Check the local caches for their
// exact frame without contacting the NAS or decoding an original.
struct PhotoSetPreviews {
    let pipeline: Pipeline
    let stamp: String
    let online: Bool
    let failed: Set<String>
    private let networkRoot: String?
    var network: Bool { networkRoot != nil }

    init(_ browser: Browser, failed: Set<String>) {
        pipeline = browser.pipe
        stamp = pipeline.epoch
        online = browser.online
        self.failed = failed
        #if LUMA2
        networkRoot = browser.hasNAS ? browser.root : nil
        #else
        networkRoot = browser.sharedCheckpoint == nil ? nil : browser.root
        #endif
    }

    func available(_ shot: Shot, checkingCover: Bool = false) -> Bool {
        let remote = networkRoot.map { shot.folder == $0 || shot.folder.hasPrefix($0 + "/") } ?? false
        let shared = shot.sharedRevision != nil || shot.sharedDigests != nil
        let canRead = online || (!shared && !remote)
        if canRead && !failed.contains(shot.cacheID) {
            // Do not stat an entire SMB inventory. Only actual card loads
            // and the separate visible-cover check probe individual files.
            if remote && !checkingCover { return true }
            if fm.isReadableFile(atPath: shot.path(shot.jpg ?? shot.main)) ||
               (shot.paired && fm.isReadableFile(atPath: shot.path(shot.main))) { return true }
        }
        if pipeline.get(shot, .tile) != nil || pipeline.get(shot, .view) != nil { return true }
        let cached = [Quality.tile, .view].contains {
            let url = Request(shot: shot, quality: $0).cacheURL(stamp)
            guard let image = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
            return CGImageSourceGetCount(image) > 0 && CGImageSourceGetStatus(image) == .statusComplete
        }
        if cached { return true }
        guard checkingCover, canRead, failed.contains(shot.cacheID),
              fm.isReadableFile(atPath: shot.path(shot.jpg ?? shot.main)) ||
              (shot.paired && fm.isReadableFile(atPath: shot.path(shot.main))) else { return false }
        return render(Request(shot: shot, quality: .tile)) != nil
    }
}

// Only a verified removal is evidence of loss. A missing volume, a partial
// listing or a filtered view must not retire a cover. An archive's retained
// copy counts even when its mount is absent, until it too is removed.
struct PhotoSetRemovals {
    var hidden = Set<String>()
    var purged = Set<String>()

    init() {}

    init(trash: RecycledCopies, access: AnalysisAccess, visible: Dictionary<String, [Shot]>.Keys,
         corrections: PhotoCorrections) {
        guard !trash.records.isEmpty || !access.deleted.isEmpty else { return }
        var removed = Set<PhotoCopy>(), retained = Set<PhotoCopy>(), recoverable = Set<PhotoCopy>()
        func key(_ path: String, _ frame: FrameDigests) -> PhotoCopy {
            PhotoCopy(path: path, digest: frame.primary)
        }
        for entry in trash.records where entry.pathBatch == nil {
            let copies = recycledFrames(entry.members).map(key)
            removed.formUnion(copies)
            if entry.purgedAt == nil { recoverable.formUnion(copies) }
            retained.formUnion(recycledFrames(entry.retained).map(key))
        }
        for (path, frames) in access.deleted {
            for frame in frames.keys {
                let copy = key(path, FrameDigests(stored: frame))
                if removed.insert(copy).inserted, !access.purgedPhotos.contains(copy.digest) {
                    recoverable.insert(copy)
                }
            }
        }
        func identity(_ copy: PhotoCopy) -> String { corrections.detached[copy] ?? copy.digest }
        hidden = Set(removed.map(identity))
        hidden.subtract(retained.subtracting(removed).map(identity))
        hidden.subtract(visible)
        purged = hidden.subtracting(recoverable.map(identity))
    }
}

enum PhotoSetQuery {
    case indexed(SemanticProfile, SemanticVector?)
    case candidates(PersonIndex)
    case text(String)
}

struct PhotoSetDay: Identifiable {
    let date: String?
    var id: String { date ?? "" }
    let cards: Range<Int>
    let pending: Int
    let total: Int
}

struct PhotoSetCard: Identifiable {
    let id, name, timeRange: String
    let total: Int
    let cover: Shot
    let previews: [Shot]

    init(_ group: SemanticPhotoSet) {
        self.init(id: group.id, name: group.name, timeRange: group.timeRange, total: group.photos.count,
                  cover: group.cover, previews: group.previews)
    }

    init(id: String, name: String, timeRange: String, total: Int, cover: Shot, previews: [Shot]) {
        self.id = id
        self.name = name
        self.timeRange = timeRange
        self.total = total
        self.cover = cover
        self.previews = previews
    }
}

struct PhotoSetTotals: Codable {
    var days = 0, sets = 0, photos = 0, pending = 0
}

struct PhotoSetWall {
    private(set) var days = [PhotoSetDay]()
    private(set) var cards = [PhotoSetCard]()
    // Only a scoped search or a standalone folder already has the members.
    private(set) var groups = [SemanticPhotoSet]()
    private(set) var focus = 0
    private(set) var totals = PhotoSetTotals()
    var count: Int { totals.photos }
    var cursor: String?

    init(totals: PhotoSetTotals) { self.totals = totals }

    mutating func append(_ day: String, pending: Int, total: Int, cards items: [PhotoSetCard]) {
        let start = cards.count
        cards += items
        days.append(PhotoSetDay(date: day.isEmpty ? nil : day, cards: start..<cards.count,
                                pending: pending, total: total))
    }

    // A local edit changes one day without disturbing the pagination cursor.
    mutating func update(_ changes: PhotoSetWall) {
        for replacement in changes.days {
            guard let i = days.firstIndex(where: { $0.id == replacement.id }) else { continue }
            let prior = days[i]
            let delta = replacement.cards.count - prior.cards.count
            totals.sets += delta
            totals.pending += replacement.pending - prior.pending
            totals.photos += replacement.total - prior.total
            cards.replaceSubrange(prior.cards, with: changes.cards[replacement.cards])
            let start = prior.cards.lowerBound
            days[i] = PhotoSetDay(date: prior.date, cards: start..<(start + replacement.cards.count),
                                  pending: replacement.pending, total: replacement.total)
            if delta != 0 {
                for j in (i + 1)..<days.count {
                    let d = days[j]
                    days[j] = PhotoSetDay(date: d.date, cards: (d.cards.lowerBound + delta)..<(d.cards.upperBound + delta),
                                          pending: d.pending, total: d.total)
                }
            }
        }
    }

    init(_ catalog: PhotoSetCatalog, focusing original: String?) {
        let byDay = Dictionary(grouping: catalog.groups) { $0.day ?? "" }
        for key in byDay.keys.sorted(by: >) {
            var pending = 0, total = 0
            for group in byDay[key] ?? [] {
                total += group.photos.count
                if group.isPending {
                    pending += group.photos.count
                } else {
                    if let original, group.photos.contains(where: { $0.cacheID == original }) { focus = groups.count }
                    groups.append(group)
                }
            }
            append(key, pending: pending, total: total, cards: groups[cards.count...].map(PhotoSetCard.init))
            totals.days += key.isEmpty ? 0 : 1
            totals.sets = groups.count
            totals.photos += total
            totals.pending += pending
        }
    }
}

extension SemanticPhotoSet {
    func automaticCover(using ratings: RatingSnapshot) -> Shot? {
        func rank(_ shot: Shot) -> (Int, Float, Float) {
            let observation = evidence[shot.cacheID]
            return (ratings.knownStars(shot) ?? 0, observation?.quality ?? 0, observation?.representativeness ?? 0)
        }
        return photos.lazy.filter { !unavailable.contains($0.cacheID) }.max { rank($0) < rank($1) }
    }
}

extension Ratings {
    func savedSetCovers(_ libraryID: String) throws -> [String: String] {
        try payloads(String.self, """
            CREATE TABLE IF NOT EXISTS photo_set_cover (
                library TEXT NOT NULL, set_id TEXT NOT NULL, photo TEXT NOT NULL,
                PRIMARY KEY(library, set_id)
            )
            """)
        let rows = try payloads([String].self, """
            SELECT json_array(set_id, photo) FROM photo_set_cover WHERE library=?
            """, [libraryID])
        return Dictionary(uniqueKeysWithValues: rows.map { ($0[0], $0[1]) })
    }

    // Keep the initial choice by photo identity, independent of path, the
    // matching subset and later ratings. A temporarily missing member never
    // authorizes overwriting this record with a local fallback.
    func selectingCovers(in catalog: PhotoSetCatalog, libraryID: String,
                         using ratings: RatingSnapshot, flag: StopFlag) throws -> PhotoSetCatalog {
        let saved = try savedSetCovers(libraryID)
        var initial = [String: String]()
        var repair = PhotoSetOperation(moved: [], offset: identities.clockOffset)
        repair.automatic = true
        var sets = catalog.allGroups
        // A resolved link can move a cover without a manual move record.
        // A missing source or an unreadable copy is not such a departure.
        var followed = [String: String]()
        for group in sets {
            for shot in group.photos where group.evidence[shot.cacheID]?.basis == .linked {
                followed[ratings.corrections.identity(shot)] = group.id
            }
        }
        var ordinals = [String: Int]()
        for i in sets.indices where !sets[i].isPending {
            try flag.checkpoint()
            let set = sets[i], protection = catalog.records.sets[set.id]?.value
            let prior = protection == nil ? (set.suggestedCover ?? saved[set.id]) : protection?.cover
            let existing = prior.flatMap { photo in
                set.photos.first { !set.unavailable.contains($0.cacheID) && ratings.corrections.identity($0) == photo }
            }
            ordinals[set.day ?? "", default: 0] += 1
            sets[i].number = ordinals[set.day ?? ""]!
            sets[i].coverIdentity = prior
            // An authorized offline index remains browsable even when none
            // of its members have a preview yet. Do not elect a placeholder.
            guard let chosen = existing ?? set.automaticCover(using: ratings) else { continue }
            let photo = ratings.corrections.identity(chosen)
            let departed = prior.flatMap { followed[$0] }.map { $0 != set.id } ?? false
            let replace = departed || (prior.map { catalog.removals.hidden.contains($0) } ?? true)
            sets[i].coverIdentity = replace ? photo : prior
            sets[i].displayCover(chosen)
            if replace {
                if protection != nil {
                    repair.chooseCover(photo, for: set, in: catalog.records)
                    if departed, let prior, let link = catalog.records.links?[prior] {
                        repair.requireLink(link, for: prior, following: true)
                    }
                } else { initial[set.id] = photo }
            }
        }
        for photo in catalog.removals.purged {
            if let member = catalog.records.members[photo], member.value != nil {
                repair.before.members[photo] = member
                repair.after.members[photo] = PhotoSetRevision(version: repair.id, value: nil)
            }
        }
        // A hidden set has no candidate. Clear only the permanently removed
        // identity and keep any remaining protection for a later restore.
        for (id, record) in catalog.records.sets where repair.after.sets[id] == nil {
            guard let value = record.value, let cover = value.cover, catalog.removals.purged.contains(cover) else { continue }
            repair.before.sets[id] = record
            let replacement = PhotoSetProtection(cover: nil, locked: value.locked)
            repair.after.sets[id] = PhotoSetRevision(version: repair.id, value: replacement)
        }
        if !repair.after.sets.isEmpty || !repair.after.members.isEmpty {
            try flag.checkpoint()
            try commitPhotoSet(repair, library: libraryID)
        }
        let discarded = saved.filter { catalog.removals.purged.contains($0.value) && initial[$0.key] == nil }
        if !initial.isEmpty || !discarded.isEmpty {
            try peopleTransaction {
                for (id, old) in discarded {
                    try peopleSQL("DELETE FROM photo_set_cover WHERE library=? AND set_id=? AND photo=?", [libraryID, id, old])
                }
                for (id, photo) in initial {
                    try flag.checkpoint()
                    if let old = saved[id] {
                        try peopleSQL("UPDATE photo_set_cover SET photo=? WHERE library=? AND set_id=? AND photo=?",
                                      [photo, libraryID, id, old])
                    } else {
                        try peopleSQL("INSERT OR IGNORE INTO photo_set_cover VALUES(?,?,?)", [libraryID, id, photo])
                    }
                }
            }
        }
        var result = catalog
        result.records.apply(repair)
        result.allGroups = sets
        return result
    }
}

extension PhotoSetDay {
    var title: String {
        guard let date else { return "日期未知" }
        let parts = date.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return date }
        return "\(parts[0]) 年 \(parts[1]) 月 \(parts[2]) 日"
    }
}

extension SemanticPhotoSet {
    var timeRange: String {
        func time(_ shot: Shot?) -> String? {
            guard let stamp = shot?.capture?.captured, stamp.count >= 16 else { return nil }
            return String(stamp.dropFirst(11).prefix(5))
        }
        guard let first = time(photos.first), let last = time(photos.last) else { return "" }
        return first + " – " + last
    }
}
