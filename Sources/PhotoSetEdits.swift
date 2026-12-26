import Foundation

extension SemanticPhotoSet {
    // Moving an original carries its edits. Only a separate move of an edit
    // constitutes a manual override, even when the user selects the whole set.
    func movingSelection(_ selected: Set<String>, db: Ratings) -> (photos: Set<String>, manual: Set<String>) {
        let moving = Set(photos.filter { selected.contains($0.cacheID) }.map(db.identity))
        var children = [String: [Shot]]()
        for shot in photos {
            guard !adjusted.contains(shot.cacheID), let link = evidence[shot.cacheID], link.basis == .linked,
                  let source = link.supportingIdentities.first else { continue }
            children[source, default: []].append(shot)
        }
        var manual = moving, included = selected, queue = Array(moving)
        while let source = queue.popLast() {
            for edit in children[source] ?? [] {
                let key = db.identity(edit)
                if included.insert(edit.cacheID).inserted { queue.append(key) }
                manual.remove(key)
            }
        }
        return (included, manual)
    }
}

extension PhotoSetCatalog {
    // Both columns retain their identities. Rebuild only their day, preserving
    // every photo's original search hit and shooting order.
    func moving(from source: SemanticPhotoSet, to target: SemanticPhotoSet, selected: Set<String>,
                db: Ratings, operation: inout PhotoSetOperation) -> PhotoSetCatalog {
        let ratings = RatingSnapshot(db)
        var source = source, target = target
        let sourceCover = source.cover.cacheID, targetCover = target.coverPhoto?.cacheID
        for shot in source.photos where selected.contains(shot.cacheID) {
            target.photos.append(shot)
            if source.unavailable.remove(shot.cacheID) != nil { target.unavailable.insert(shot.cacheID) }
            if operation.moved.contains(db.identity(shot)) { target.adjusted.insert(shot.cacheID) }
            source.adjusted.remove(shot.cacheID)
            source.recommendations.removeValue(forKey: shot.cacheID)
            target.evidence[shot.cacheID] = source.evidence.removeValue(forKey: shot.cacheID)
        }
        source.photos.removeAll { selected.contains($0.cacheID) }
        func earlier(_ a: Shot, _ b: Shot) -> Bool {
            (a.capture?.captured ?? "~", ratings.corrections.identity(a)) <
                (b.capture?.captured ?? "~", ratings.corrections.identity(b))
        }
        target.photos.sort(by: earlier)
        let moved = Set(target.photos.filter { selected.contains($0.cacheID) }.map(db.identity))
        func updateCover(_ set: inout SemanticPhotoSet, keeping id: String?) {
            guard !set.isPending else { return }
            let existing = set.photos.first { $0.cacheID == id && !set.unavailable.contains($0.cacheID) }
            let chosen = existing ?? set.automaticCover(using: ratings)
            if set.photos.isEmpty || set.coverIdentity.map(moved.contains) ?? true {
                set.coverIdentity = chosen.map(ratings.corrections.identity)
            }
            set.displayCover(chosen)
        }
        updateCover(&source, keeping: sourceCover)
        updateCover(&target, keeping: targetCover)
        var result = self
        var day = allGroups.filter { $0.day == source.day && $0.id != source.id && $0.id != target.id }
        if !source.photos.isEmpty { day.append(source) }
        day.append(target)
        day.sort { earlier($0.photos[0], $1.photos[0]) }
        var ordinal = 0
        for i in day.indices where !day[i].isPending {
            ordinal += 1
            day[i].number = ordinal
        }
        if let start = allGroups.firstIndex(where: { $0.day == source.day }),
           let end = allGroups.lastIndex(where: { $0.day == source.day }) {
            result.allGroups.replaceSubrange(start...end, with: day)
        }
        for group in [source, target] {
            if group.photos.contains(where: { matched.contains(ratings.corrections.identity($0)) }) {
                result.matching.insert(group.id)
            } else { result.matching.remove(group.id) }
        }
        operation.protect(source, in: records, db: db)
        operation.protect(target, in: records, db: db)
        for key in moved {
            guard let link = records.links?[key], let value = link.value, value.linked else { continue }
            if operation.requiredLinks == nil { operation.requiredLinks = [:] }
            operation.requiredLinks?[link.version] = value.source
            if !operation.moved.contains(key), operation.after.members[key] != nil {
                if operation.following == nil { operation.following = [:] }
                operation.following?[key] = link.version
            }
        }
        result.records.members.merge(operation.after.members) { _, new in new }
        result.records.sets.merge(operation.after.sets) { _, new in new }
        return result
    }
}

struct PhotoSetUndo {
    let operation: PhotoSetOperation
    let day: String?
    let group: String
    let groups: [SemanticPhotoSet]
    let matching: Set<String>

    init(_ operation: PhotoSetOperation, from source: SemanticPhotoSet, catalog: PhotoSetCatalog) {
        self.operation = operation
        day = source.day
        group = source.id
        groups = catalog.allGroups.filter { $0.day == source.day }
        matching = catalog.matching.intersection(groups.map(\.id))
    }

    func restoring(_ catalog: PhotoSetCatalog, offset: Int64?) throws -> (PhotoSetCatalog, PhotoSetOperation) {
        // Consecutive undos can have restored a value under a newer version.
        // Use only the versions this session has committed and the user saw.
        var inverse = PhotoSetOperation(moved: operation.moved, offset: offset, undoOf: operation.id)
        inverse.requiredLinks = operation.requiredLinks
        for (key, expected) in operation.after.members {
            let observed = catalog.records.members[key]
            guard observed?.value == expected.value else { throw fault("照片归属已变化") }
            inverse.before.members[key] = observed
            inverse.after.members[key] = PhotoSetRevision(version: inverse.id, value: operation.before.members[key]?.value)
        }
        for (key, expected) in operation.after.sets {
            let observed = catalog.records.sets[key]
            guard observed?.value == expected.value else { throw fault("套图封面已变化") }
            inverse.before.sets[key] = observed
            inverse.after.sets[key] = PhotoSetRevision(version: inverse.id, value: operation.before.sets[key]?.value)
        }
        var result = catalog
        guard let start = result.allGroups.firstIndex(where: { $0.day == day }),
              let end = result.allGroups.lastIndex(where: { $0.day == day }) else { throw fault("日期已变化") }
        result.matching.subtract(result.allGroups[start...end].map(\.id))
        result.matching.formUnion(matching)
        result.allGroups.replaceSubrange(start...end, with: groups)
        result.records.members.merge(inverse.after.members) { _, new in new }
        result.records.sets.merge(inverse.after.sets) { _, new in new }
        return (result, inverse)
    }
}
