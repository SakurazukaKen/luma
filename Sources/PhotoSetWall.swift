import Foundation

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

// The catalog retains the whole day for organizing. Only matching sets have
// a card. Pending photos are counted on the date line, even on an empty day.
struct PhotoSetWall {
    private(set) var days = [PhotoSetDay]()
    private(set) var groups = [SemanticPhotoSet]()
    private(set) var focus = 0
    var count: Int { days.reduce(0) { $0 + $1.total } }

    init(_ catalog: PhotoSetCatalog, focusing original: String?) {
        let byDay = Dictionary(grouping: catalog.groups) { $0.day ?? "" }
        for key in byDay.keys.sorted(by: >) {
            let start = groups.count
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
            days.append(PhotoSetDay(date: key.isEmpty ? nil : key, cards: start..<groups.count,
                                    pending: pending, total: total))
        }
    }
}

extension SemanticPhotoSet {
    func automaticCover(using ratings: RatingSnapshot) -> Shot? {
        func rank(_ shot: Shot) -> (Int, Float, Float) {
            let observation = evidence[shot.cacheID]
            return (ratings.knownStars(shot) ?? 0, observation?.quality ?? 0, observation?.representativeness ?? 0)
        }
        return photos.max { rank($0) < rank($1) }
    }
}

extension Ratings {
    // Keep the initial choice by photo identity, independent of path, the
    // matching subset and later ratings. A temporarily missing member never
    // authorizes overwriting this record with a local fallback.
    func selectingCovers(in catalog: PhotoSetCatalog, libraryID: String,
                         using ratings: RatingSnapshot, flag: StopFlag) throws -> PhotoSetCatalog {
        try payloads(String.self, """
            CREATE TABLE IF NOT EXISTS photo_set_cover (
                library TEXT NOT NULL, set_id TEXT NOT NULL, photo TEXT NOT NULL,
                PRIMARY KEY(library, set_id)
            )
            """)
        let rows = try payloads([String].self, """
            SELECT json_array(set_id, photo) FROM photo_set_cover WHERE library=?
            """, [libraryID])
        let saved = Dictionary(uniqueKeysWithValues: rows.map { ($0[0], $0[1]) })
        var initial = [String: String]()
        var sets = catalog.allGroups
        var ordinals = [String: Int]()
        for i in sets.indices where !sets[i].isPending {
            try flag.checkpoint()
            let set = sets[i], prior = catalog.records.sets[set.id]?.value?.cover ?? saved[set.id]
            ordinals[set.day ?? "", default: 0] += 1
            sets[i].number = ordinals[set.day ?? ""]!
            let existing = prior.flatMap { photo in set.photos.first { ratings.corrections.identity($0) == photo } }
            guard let chosen = existing ?? set.automaticCover(using: ratings) else { continue }
            sets[i].displayCover(chosen)
            if prior == nil { initial[set.id] = ratings.corrections.identity(chosen) }
        }
        if !initial.isEmpty {
            try peopleTransaction {
                for (id, photo) in initial {
                    try flag.checkpoint()
                    try payloads(String.self, "INSERT OR IGNORE INTO photo_set_cover VALUES(?,?,?)", [libraryID, id, photo])
                }
            }
        }
        var result = catalog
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
