import Foundation

// The derived index stores no URLs or images. Resolve even a cached card
// against today's permitted copies and the exact analyzed frame.
struct SetPhotoRef: Codable {
    let identity: String
    let frame: String?

    init(_ shot: Shot, _ corrections: PhotoCorrections) {
        identity = corrections.identity(shot)
        frame = shot.frameVersion
    }
}

struct SetDaySummary: Codable {
    struct Card: Codable {
        let id, name, time: String
        let total: Int
        let cover: SetPhotoRef
        let previews: [SetPhotoRef]
    }
    let day: String
    let pending, total: Int
    let cards: [Card]

    init(_ item: PhotoSetDay, wall: PhotoSetWall, corrections: PhotoCorrections) {
        day = item.id
        pending = item.pending
        total = item.total
        cards = wall.cards[item.cards].map { card in
            Card(id: card.id, name: card.name, time: card.timeRange, total: card.total,
                 cover: SetPhotoRef(card.cover, corrections), previews: card.previews.map { SetPhotoRef($0, corrections) })
        }
    }
}

// Kept separately from the summary so a scroll never decodes member lists,
// evidence or recommendations, even for a very large shooting day.
struct SetGroupDetail: Codable {
    struct Member: Codable {
        let photo: SetPhotoRef
        let evidence: PhotoSetEvidence?
        let recommendation: String?
        let adjusted: Bool
    }
    let id, day: String
    let number: Int
    let pending, suggested: Bool
    let cover, suggestion: String?
    let members: [Member]

    init(_ group: SemanticPhotoSet, corrections: PhotoCorrections) {
        id = group.id
        day = group.day ?? ""
        pending = group.isPending
        number = group.number
        suggested = group.isFaceSuggestion
        cover = group.coverIdentity
        suggestion = group.suggestedCover
        members = group.photos.map { shot in
            let key = shot.cacheID
            return Member(photo: SetPhotoRef(shot, corrections), evidence: group.evidence[key],
                          recommendation: group.recommendations[key], adjusted: group.adjusted.contains(key))
        }
    }
}

struct SetPageVersion: Codable, Equatable {
    let scope: String
    let edits, people: Int64
    let recycle: [Date?]
}

struct SetPageSource {
    let library: UnifiedLibrary
    let access: AnalysisAccess
    let libraryID: String
    let url: URL
    let previews: PhotoSetPreviews
    let scope: String
    var directory: URL { url.deletingLastPathComponent() }

    init(_ browser: Browser, access: AnalysisAccess, failed: Set<String> = []) {
        library = browser.combined
        self.access = access
        libraryID = browser.photoSetLibraryID
        url = browser.db.url
        previews = PhotoSetPreviews(browser, failed: failed)
        let parts = [libraryID, browser.root, access.token ?? "", SemanticProfile.shared.remoteID,
                     String(library.peopleCorrectionsCount), String(previews.online)]
        // A purge retires a photo's manual membership. Re-importing those
        // same bytes can restore a visible copy without a new policy token,
        // vector or operation. Only inspect identities in the removal ledger.
        let inventory = browser.combined
        let returned = access.purgedPhotos.filter { identity in
            inventory.copies(identity).contains(where: access.visible)
        }
        let rules = access.folders.sorted() + [""] + access.browseOnly.sorted()
        scope = hashName((parts + rules + [""] + returned.sorted()).joined(separator: "\0"))
    }

    func version(_ db: Ratings) throws -> SetPageVersion {
        let bin = directory.appendingPathComponent("Recycle", isDirectory: true)
        let recycle = [bin, bin.appendingPathComponent("Deleted", isDirectory: true)].map {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        return SetPageVersion(scope: scope, edits: try db.photoSetRevision(libraryID),
                              people: try db.peopleEditRevision(), recycle: recycle)
    }

    func resolve(_ ref: SetPhotoRef, trash: RecycledCopies) throws -> Shot {
        let copies = trash.visible(library.copies(ref.identity)).filter {
            $0.frameVersion == ref.frame && access.visible($0) && !isRecyclePath($0.folder)
        }
        guard let first = copies.first else { throw SetPageError.outdated }
        if copies.count > 1, let available = copies.first(where: { previews.available($0) }) { return available }
        return first
    }

    func page(version: SetPageVersion, previous: PhotoSetWall? = nil, limit: Int = pageSize) throws -> PhotoSetWall {
        let trash = RecycledCopies(directory: directory)
        let (totals, days, more) = try SemanticIndex.setPage(in: directory, access: access, version: version,
                                                           before: previous?.cursor, limit: limit)
        var wall = previous ?? PhotoSetWall(totals: totals)
        for day in days {
            let cards = try day.cards.map { card in
                try PhotoSetCard(id: card.id, name: card.name, timeRange: card.time, total: card.total,
                                 cover: resolve(card.cover, trash: trash),
                                 previews: card.previews.map { try resolve($0, trash: trash) })
            }
            wall.append(day.day, pending: day.pending, total: day.total, cards: cards)
        }
        wall.cursor = more ? days.last?.day : nil
        return wall
    }

    static let pageSize = 6

    func groups(version: SetPageVersion, id: String? = nil, day: String? = nil,
                ratings: RatingSnapshot, flag: StopFlag) throws -> [SemanticPhotoSet] {
        let trash = RecycledCopies(directory: directory)
        let rows = try SemanticIndex.setDetails(in: directory, access: access, version: version, id: id, day: day)
        return try rows.map { detail in
            var group = SemanticPhotoSet(id: detail.id, day: detail.day.isEmpty ? nil : detail.day,
                                         photos: [], isPending: detail.pending, isFaceSuggestion: detail.suggested,
                                         number: detail.number, suggestedCover: detail.suggestion, coverIdentity: detail.cover)
            var chosen: Shot?
            for member in detail.members {
                try flag.checkpoint()
                let shot = try resolve(member.photo, trash: trash)
                group.photos.append(shot)
                if id != nil { continue }
                let key = shot.cacheID
                group.evidence[key] = member.evidence
                group.recommendations[key] = member.recommendation
                if member.adjusted { group.adjusted.insert(key) }
                if !previews.available(shot) { group.unavailable.insert(key) }
                else if member.photo.identity == detail.cover { chosen = shot }
            }
            if id == nil && !detail.pending { group.displayCover(chosen ?? group.automaticCover(using: ratings)) }
            return group
        }
    }

    // Run on the library's writer queue, independently of any SwiftUI view.
    func prepare(flag: StopFlag) throws -> (SetPageVersion, Bool) {
        let index = try SemanticIndex(directory: directory)
        let db = try Ratings(url)
        try db.watchPeopleEdits()
        let before = try version(db)
        let generation = try index.setListGeneration()
        let ratings = RatingSnapshot(db)
        let groups = try db.photoSetCatalog(library.local.photos + library.source.photos, matching: nil,
                                            libraryID: libraryID, access: access, flag: flag, previews: previews)
        let catalog = try db.selectingCovers(in: groups, libraryID: libraryID, using: ratings, flag: flag)
        let repaired = catalog.records.sets != groups.records.sets || catalog.records.members != groups.records.members
        let after = try version(db)
        guard before.people == after.people, before.recycle == after.recycle, after.edits == before.edits + (repaired ? 1 : 0)
        else { throw SetPageError.outdated }
        try index.saveSetList(PhotoSetWall(catalog, focusing: nil), groups: catalog.allGroups, version: after,
                              generation: generation, access: access, corrections: ratings.corrections, flag: flag)
        return (after, repaired)
    }
}

enum SetPageError: Error { case outdated }

private extension UnifiedLibrary {
    var peopleCorrectionsCount: Int {
        #if LUMA2
        return peopleCorrections
        #else
        return 0
        #endif
    }
}

extension SetPageSource {
    // Serialize cold builds and read a previously built version directly.
    // A stale cursor is replaced by the same number of leading days.
    func read(_ known: SetPageVersion?, previous: PhotoSetWall?, through: Int,
              flag: StopFlag) throws -> (PhotoSetWall, SetPageVersion, Bool) {
        try flag.checkpoint()
        if let known {
            do {
                return try (page(version: known, previous: previous, limit: previous == nil ? through : Self.pageSize),
                            known, false)
            } catch SetPageError.outdated {}
        }
        // A cold request may have joined the queue behind the initial
        // warm-up, before the people revision table was installed.
        if known == nil, let db = try? Ratings(url), let current = try? version(db),
           let first = try? page(version: current, limit: through) { return (first, current, false) }
        let (current, repaired) = try prepare(flag: flag)
        return try (page(version: current, limit: through), current, repaired)
    }
}

extension Browser {
    var usesSetPages: Bool {
        !singlePhoto && sharedCheckpoint?.complete == true && sharedCheckpoint?.ratingService != nil &&
            photoSetSourceAllowed && db.identities.ratingLibrary != nil
    }

    func warmSetPages() {
        guard usesSetPages, !clearingAnalysis, !warmingSetPages else { return }
        warmingSetPages = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self else { return }
            self.warmingSetPages = false
            guard self.usesSetPages, !self.clearingAnalysis, self.photoSetSession == nil,
                  let access = try? self.browsingAnalysisAccess(), access.shared != nil else { return }
            let source = SetPageSource(self, access: access)
            let version = try? source.version(self.db)
            self.setPageQueue.async { [weak self] in
                guard let (_, _, repaired) = try? source.read(version, previous: nil, through: 1, flag: StopFlag()),
                      repaired else { return }
                DispatchQueue.main.async { self?.scheduleRatingCheck() }
            }
        }
    }
}
