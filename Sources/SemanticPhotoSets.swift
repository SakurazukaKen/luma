import Foundation

enum PhotoSetBasis: String, Codable {
    case annotation, direct, neighbors, missing, conflict
    case linked, editDateConflict, possibleEdit, ambiguousEdit

    var needsReview: Bool { self == .editDateConflict || self == .ambiguousEdit }
}

struct PhotoSetEvidence: Codable {
    var setID: String?
    var basis: PhotoSetBasis = .missing
    var quality: Float = 0
    var representativeness: Float = 0
    var supportingIdentities = [String]()
}

struct SemanticPhotoSet: Identifiable {
    let id: String
    let day: String?
    var photos: [Shot]
    let isPending: Bool
    var isFaceSuggestion = false
    var evidence = [String: PhotoSetEvidence]()
    var recommendations = [String: String]()
    var adjusted = Set<String>()
    var unavailable = Set<String>()
    var number = 0
    var name: String { isPending ? "待整理" : String(format: "套图 %02d", number) }
    // An offline card may show a different photo. Only this identity may
    // travel with a membership edit to the shared library.
    var suggestedCover: String?
    var coverIdentity: String?
    private(set) var coverPhoto: Shot?
    private(set) var previews = [Shot]()
    var cover: Shot { coverPhoto ?? photos[0] }

    mutating func displayCover(_ shot: Shot?) {
        coverPhoto = shot
        guard let shot else { previews = []; return }
        let others = photos.filter { $0.id != shot.id && !unavailable.contains($0.cacheID) }
        // Round to the nearest third, including the first and last frame.
        previews = others.count <= 4 ? others : (0...3).map { others[($0 * (others.count - 1) + 1) / 3] }
    }
}

// Filtering chooses which cards to show. The day organizer can still reach
// every browsable photo, including members outside the current folder.
struct PhotoSetCatalog {
    var allGroups: [SemanticPhotoSet]
    var matching: Set<String>
    let matched: Set<String>
    var records: PhotoSetRecords
    var removals = PhotoSetRemovals()
    var groups: [SemanticPhotoSet] { allGroups.filter { matching.contains($0.id) } }
}

extension Browser {
    var photoSetSourceAllowed: Bool {
        #if LUMA2
        if let state = sharedCheckpoint { return state.root == root && state.revoked != true }
        #endif
        return true
    }

    var photoSetLibraryID: String {
        if let service = sharedCheckpoint?.ratingService, let id = db.identities.ratingLibrary {
            return Ratings.sharedSetLibrary(service: service, id: id)
        }
        return Ratings.localSetLibrary(url: db.url, root: root)
    }
}

extension Ratings {
    static func localSetLibrary(url: URL, root: String) -> String {
        "local:" + hashName(url.path + "\0" + root)
    }
}

// One entry per photo identity. Keep the individual copies for checking
// authorization and frame versions independently of the displayed copy.
struct PhotoSetMember {
    let identity: String
    let copies: [Shot]
    var day: String?
    var follows: String?
    var review: PhotoSetEvidence?
    let people: [PeopleEdit]? // nil means unresolved conflict, [] means no annotations.
    var indexedOnNAS = false
    var shot: Shot { copies[0] }
}

extension PhotoSetMember {
    // A crop may point to a retouch, itself linked to an original. Use the
    // first independent placement, keeping the immediate link for review.
    mutating func resolveOriginal(_ links: [String: String], visible: [String: [Shot]], records: PhotoSetRecords) {
        let manual = records.members[identity]?.value
        if manual?.adjusted == true { day = day ?? manual?.day }
        guard let source = links[identity] else { return }
        var current = identity, visited: Set<String> = [identity]
        var dates = Set(copies.compactMap(\.indexedCaptureDay))
        while let next = links[current], current == identity || records.members[current]?.value?.adjusted != true {
            guard visited.insert(next).inserted, let originals = visible[next] else {
                review = PhotoSetEvidence(basis: .missing)
                return
            }
            let days = Set(originals.compactMap(\.indexedCaptureDay))
            let originalDay = days.first ?? records.members[next]?.value?.day
            dates.formUnion(days)
            if let originalDay { dates.insert(originalDay) }
            guard dates.count <= 1 else {
                review = PhotoSetEvidence(basis: .editDateConflict, supportingIdentities: [source])
                return
            }
            current = next
        }
        guard manual?.adjusted != true else { return }
        follows = current
        day = dates.first
    }

    // Name matching is a review aid only. Never treat another undated
    // export, a known edit or a second copy as proof of an original.
    static func suggestOriginals(in members: inout [Self], excluding links: [String: String]) {
        let sources = Dictionary(grouping: members.filter {
            links[$0.identity] == nil && ($0.day != nil || $0.shot.raw != nil)
        }) { $0.shot.stem.lowercased() }
        let suffixes: Set<String> = ["edit", "edited", "crop", "retouch", "精修", "裁切", "修图"]
        for i in members.indices {
            let member = members[i]
            guard links[member.identity] == nil, member.shot.raw == nil, member.people?.isEmpty == true else { continue }
            var stem = member.shot.stem.lowercased()
            if let index = stem.lastIndex(where: { "-_ ".contains($0) }),
               suffixes.contains(String(stem[stem.index(after: index)...])) {
                stem = String(stem[..<index])
            }
            guard let matches = sources[stem] else { continue }
            let candidates = matches.filter {
                $0.identity != member.identity && ($0.shot.raw != nil || $0.people?.isEmpty == false ||
                    member.day == nil || stem != member.shot.stem.lowercased())
            }.map(\.identity).sorted()
            guard !candidates.isEmpty else { continue }
            members[i].review = PhotoSetEvidence(basis: candidates.count > 1 ? .ambiguousEdit : .possibleEdit,
                                                supportingIdentities: Array(candidates.prefix(4)))
        }
    }
}

// Keep the two annotation vocabularies separate. A confirmed costume is
// usable when no more specific clothing label was recorded for this shot.
// These are grouping hints only. Neither writes back to the person record.
enum PhotoSetOutfit: Equatable {
    case label(String)
    case costume(String)

    var key: String {
        switch self {
        case .label(let text): return "look:" + text
        case .costume(let id): return "costume:" + id
        }
    }

    private static let colors: Set<String> = [
        "黑", "白", "银", "灰", "金", "棕", "红", "粉", "紫", "蓝", "青", "绿", "黄", "橙", "米", "未知"
    ]

    init?(_ person: Occurrence) {
        // The free-form 妆造 field can include separate makeup, hair and
        // accessory notes. Keep named outfits, discard those notes alone.
        let labels = person.look.components(separatedBy: CharacterSet(charactersIn: "、，,；;"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { item in
                !item.isEmpty && !Self.colors.contains(ManualColors.key(item)) &&
                    !["妆容", "发型", "发色", "道具", "外搭"].contains(where: item.hasPrefix) &&
                    !["妆", "发", "马尾", "帽"].contains(where: item.hasSuffix)
            }
        // Several unlabeled notes have no reliable order or primary item.
        guard labels.count <= 1 else { return nil }
        if let label = labels.first { self = .label(label) }
        else if let id = person.cos?.costume, !id.isEmpty { self = .costume(id) }
        else { return nil }
    }
}

extension Occurrence {
    func photoSetID(in libraryID: String, day: String) -> String? {
        guard !model.isEmpty, let outfit = photoSetOutfit else { return nil }
        return hashName([libraryID, day, model, outfit.key].joined(separator: "\0"))
    }

    var photoSetOutfit: PhotoSetOutfit? { PhotoSetOutfit(self) }
}

extension Ratings {
    // nil lists every eligible member. An empty search must still match none.
    func photoSetCatalog(_ photos: [Shot], matching hits: [Shot]?, libraryID: String,
                         access: AnalysisAccess, flag: StopFlag, previews: PhotoSetPreviews? = nil,
                         preparing: PhotoSetPreparation? = nil) throws -> PhotoSetCatalog {
        try flag.checkpoint()
        let index = try SemanticIndex(directory: directory)
        let epoch = try index.analysisGeneration()
        guard try index.policyToken() == access.token else { throw fault("套图检索授权已变化") }

        // All annotation, link and membership reads belong to one WAL snapshot.
        // A transfer may commit locations or ratings while we group the day.
        // Finish the read before choosing or persisting covers on this connection.
        try peopleSQL("BEGIN DEFERRED")
        defer { _ = try? peopleSQL("ROLLBACK") }

        let selected = hits.map { Set($0.map(\.cacheID)) }
        var copies = [String: [Shot]](), matched = Set<String>()
        let trash = RecycledCopies(directory: directory)
        for shot in trash.visible(photos) {
            try flag.checkpoint()
            guard access.visible(shot), !isRecyclePath(shot.folder) else { continue }
            let key = identity(shot)
            copies[key, default: []].append(shot)
            if selected?.contains(shot.cacheID) == true { matched.insert(key) }
        }

        func approved(_ edit: PeopleEdit) throws -> Bool {
            try peopleConflict(edit) == nil && !peopleNeedsReview(edit)
        }
        let models = Set(try profiles().filter(approved).map { $0.id.uuidString })
        let annotated = Set(try payloads(String.self,
            "SELECT DISTINCT json_quote(frame) FROM people_current WHERE frame IS NOT NULL"))
        func annotations(_ copies: [Shot]) throws -> [PeopleEdit]? {
            var examined = Set<String>(), displayed = [PeopleEdit]()
            var subjects: [String]?
            for (offset, shot) in copies.enumerated() {
                guard let frame = annotationFrame(shot), annotated.contains(frame),
                      examined.insert(frame).inserted else { continue }
                let edits = try people(on: shot)
                guard try edits.allSatisfy(approved) else { return nil }
                let owners = edits.compactMap(\.person).filter(\.role.isSubject)
                guard owners.allSatisfy({ $0.model.isEmpty || models.contains($0.model) }) else { return nil }
                let labels = owners.map { $0.model + "\0" + ($0.photoSetOutfit?.key ?? "") }.sorted()
                if let subjects, labels != subjects { return nil }
                subjects = labels
                // Never transport regions across different rendered frames.
                if offset == 0 { displayed = edits }
            }
            return displayed
        }

        let records = try photoSetRecords(libraryID)
        let links = identities.corrections.sources(in: libraryID, links: records.links ?? [:])
        let eligibility = try access.shared.map { _ in try index.indexedSetCopies(access: access, flag: flag) }
        if let indexed = eligibility {
            // Preserve deliberate placements and explicit original/edit links
            // even on a device which has not received the corresponding vector.
            let linked = Set(links.keys).union(links.values)
            copies = copies.filter { key, group in
                if group.contains(where: indexed) { return true }
                return preparing == nil && (records.members[key]?.value != nil || linked.contains(key) ||
                    group.contains { annotationFrame($0).map(annotated.contains) == true })
            }
        }
        if selected == nil { matched = Set(copies.keys) }
        var unavailable = Set<String>()
        var members = try copies.map { key, copies -> PhotoSetMember in
            try flag.checkpoint()
            var copies = copies
            if let previews {
                if let i = copies.firstIndex(where: { previews.available($0) }) { copies.swapAt(0, i) }
                else { unavailable.insert(key) }
            }
            let days = Set(copies.compactMap(\.indexedCaptureDay))
            return try PhotoSetMember(identity: key, copies: copies, day: days.count == 1 ? days.first : nil,
                                      people: annotations(copies),
                                      indexedOnNAS: copies.contains {
                                          $0.sharedRevision != nil && $0.frameVersion == copies[0].frameVersion && eligibility?($0) == true
                                      })
        }
        for i in members.indices {
            members[i].resolveOriginal(links, visible: copies, records: records)
        }
        PhotoSetMember.suggestOriginals(in: &members, excluding: links)
        members.sort { a, b in
            if a.day != b.day { return (a.day ?? "") > (b.day ?? "") }
            return (a.shot.capture?.captured ?? "~", a.identity) < (b.shot.capture?.captured ?? "~", b.identity)
        }

        let independent = members.filter { $0.follows == nil && $0.review == nil }
        var preparedCovers = [String: String]()
        let suggestions = try PhotoSetSuggestions.evaluate(independent, libraryID: libraryID, db: self, index: index,
                                                           access: access, flag: flag, preparing: preparing,
                                                           covers: &preparedCovers)
        // After a restart the first direct hit used for an automatic ID may
        // change. Only retained members can point to the prior set. A moved
        // photo is never evidence for suggesting its new destination.
        var retained = [String: Set<String>](), successors = [String: Set<String>]()
        for member in members where !records.members.isEmpty {
            guard let placement = records.members[member.identity]?.value, placement.day == member.day, !placement.adjusted,
                  let prior = placement.setID, let protection = records.sets[prior]?.value,
                  protection.locked || (prior.hasPrefix("auto:") && protection.cover == member.identity),
                  let guess = suggestions[member.identity], guess.basis == .direct,
                  let id = guess.setID, id.hasPrefix("auto:") else { continue }
            retained[id, default: []].insert(prior)
            successors[prior, default: []].insert(id)
        }
        // A cover-only pin is also a durable direct member. Reuse its ID
        // only for a unique successor, never collapse two current groups.
        let reserved = Set(suggestions.values.compactMap(\.setID))
        var aliases = [String: String]()
        for (id, candidates) in retained where candidates.count == 1 {
            guard let prior = candidates.first, records.sets[prior]?.value?.locked == false,
                  successors[prior]?.count == 1, !reserved.contains(prior),
                  records.sets[id]?.value == nil else { continue }
            aliases[id] = prior
        }
        var slots = [String: Int](), groups = [SemanticPhotoSet](), matching = Set<String>()
        for member in members {
            try flag.checkpoint()
            let subject = member.follows ?? member.identity
            var evidence = member.review ?? suggestions[subject] ?? PhotoSetEvidence()
            let manual = records.members[subject]?.value
            if let id = evidence.setID, let prior = aliases[id] { evidence.setID = prior }
            var placement = evidence.setID, recommendation: String?
            if let manual {
                placement = manual.day == member.day ? manual.setID : nil
            } else if let proposed = placement, records.sets[proposed]?.value?.locked == true {
                recommendation = proposed
                placement = nil
            } else if let proposed = placement, let alternatives = retained[proposed],
                      alternatives.contains(where: { records.sets[$0]?.value?.locked == true }) {
                if alternatives.count == 1 { recommendation = alternatives.first }
                placement = nil
            }
            if member.follows != nil, let source = links[member.identity] {
                evidence = PhotoSetEvidence(setID: placement, basis: .linked, supportingIdentities: [source])
                recommendation = nil
            }
            let id = placement ?? "pending:" + libraryID + ":" + (member.day ?? "")
            if matched.contains(member.identity) { matching.insert(id) }
            let slot = slots[id] ?? groups.count
            if slot == groups.count {
                slots[id] = slot
                groups.append(SemanticPhotoSet(id: id, day: member.day, photos: [], isPending: placement == nil,
                                               suggestedCover: preparedCovers[id]))
            }
            groups[slot].photos.append(member.shot)
            if unavailable.contains(member.identity) { groups[slot].unavailable.insert(member.shot.cacheID) }
            groups[slot].evidence[member.shot.cacheID] = evidence
            if let recommendation { groups[slot].recommendations[member.shot.cacheID] = recommendation }
            if member.follows == nil, manual?.adjusted == true { groups[slot].adjusted.insert(member.shot.cacheID) }
            if evidence.basis == .direct { groups[slot].isFaceSuggestion = true }
        }
        try flag.checkpoint()
        guard RecycledCopies(directory: directory).visible(members.map(\.shot)).count == members.count else {
            throw fault("套图中的照片已被回收")
        }
        guard try index.policyToken() == access.token else { throw fault("套图检索授权已变化") }
        guard try index.analysisGeneration() == epoch else {
            throw fault("套图使用的分析结果已被清理")
        }
        let removals = PhotoSetRemovals(trash: trash, access: access, visible: copies.keys, corrections: identities.corrections)
        return PhotoSetCatalog(allGroups: groups, matching: matching, matched: matched, records: records, removals: removals)
    }
}
