import Foundation

struct SemanticPhotoSet: Identifiable {
    let id: String
    let day: String?
    var photos: [Shot]
    let isPending: Bool
    var isFaceSuggestion = false
    var number = 0
    var name: String { isPending ? "待整理" : String(format: "套图 %02d", number) }
    private(set) var coverPhoto: Shot?
    private(set) var previews = [Shot]()
    var cover: Shot { coverPhoto ?? photos[0] }

    mutating func displayCover(_ shot: Shot) {
        coverPhoto = shot
        let others = photos.filter { $0.id != shot.id }
        // Round to the nearest third, including the first and last frame.
        previews = others.count <= 4 ? others : (0...3).map { others[($0 * (others.count - 1) + 1) / 3] }
    }
}

// Filtering chooses which cards to show. The day organizer can still reach
// every browsable photo, including members outside the current folder.
struct PhotoSetCatalog {
    let allGroups: [SemanticPhotoSet]
    let matching: Set<String>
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
        if let service = sharedCheckpoint?.ratingService { return "shared:" + service }
        return "local:" + hashName(db.url.path + "\0" + root)
    }
}

// One entry per photo identity. Keep the individual copies for checking
// authorization and frame versions independently of the displayed copy.
struct PhotoSetMember {
    let identity: String
    let copies: [Shot]
    let day: String?
    let people: [PeopleEdit]? // nil means unresolved conflict, [] means no annotations.
    var shot: Shot { copies[0] }

    func confirmedSetID(in libraryID: String) -> String? {
        guard let day, let people else { return nil }
        let owners = people.compactMap(\.person).filter(\.role.isSubject)
        guard owners.count == 1, let owner = owners.first, !owner.model.isEmpty,
              let outfit = owner.photoSetOutfit else { return nil }
        return hashName([libraryID, day, owner.model, outfit].joined(separator: "\0"))
    }
}

extension Occurrence {
    var photoSetOutfit: String? {
        if let costume = cos?.costume, !costume.isEmpty { return "costume:" + costume }
        let label = look.trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : "look:" + label
    }
}

extension Ratings {
    func semanticPhotoSets(_ ranked: [Shot], access: AnalysisAccess,
                           flag: StopFlag = StopFlag()) throws -> [SemanticPhotoSet] {
        try photoSetCatalog(ranked, matching: ranked, libraryID: url.path, access: access, flag: flag).groups
    }

    func photoSetCatalog(_ photos: [Shot], matching hits: [Shot], libraryID: String,
                         access: AnalysisAccess, flag: StopFlag) throws -> PhotoSetCatalog {
        try flag.checkpoint()
        let index = try SemanticIndex(directory: directory)
        let epoch = try index.analysisGeneration()
        let revision = try payloads(Int64.self, "PRAGMA data_version")
        guard try index.policyToken() == access.token else { throw fault("套图检索授权已变化") }

        let selected = Set(hits.map(\.cacheID))
        var copies = [String: [Shot]](), matched = Set<String>()
        for shot in RecycledCopies(directory: directory).visible(photos) {
            try flag.checkpoint()
            guard access.visible(shot), !isRecyclePath(shot.folder) else { continue }
            let key = identity(shot)
            copies[key, default: []].append(shot)
            if selected.contains(shot.cacheID) { matched.insert(key) }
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
                let labels = owners.map { $0.model + "\0" + ($0.photoSetOutfit ?? "") }.sorted()
                if let subjects, labels != subjects { return nil }
                subjects = labels
                // Never transport regions across different rendered frames.
                if offset == 0 { displayed = edits }
            }
            return displayed
        }

        let members = try copies.map { key, copies -> PhotoSetMember in
            try flag.checkpoint()
            let days = Set(copies.compactMap(\.indexedCaptureDay))
            return try PhotoSetMember(identity: key, copies: copies, day: days.count == 1 ? days.first : nil,
                                      people: annotations(copies))
        }.sorted { a, b in
            if a.day != b.day { return (a.day ?? "") > (b.day ?? "") }
            return (a.shot.capture?.captured ?? "~", a.identity) < (b.shot.capture?.captured ?? "~", b.identity)
        }

        var slots = [String: Int](), groups = [SemanticPhotoSet](), matching = Set<String>()
        for member in members {
            try flag.checkpoint()
            let confirmed = member.confirmedSetID(in: libraryID)
            let id = confirmed ?? "pending:" + libraryID + ":" + (member.day ?? "")
            if matched.contains(member.identity) { matching.insert(id) }
            if let slot = slots[id] { groups[slot].photos.append(member.shot) }
            else {
                slots[id] = groups.count
                groups.append(SemanticPhotoSet(id: id, day: member.day, photos: [member.shot], isPending: confirmed == nil))
            }
        }
        try flag.checkpoint()
        guard try revision == payloads(Int64.self, "PRAGMA data_version"),
              RecycledCopies(directory: directory).visible(members.map(\.shot)).count == members.count,
              try index.policyToken() == access.token, try index.analysisGeneration() == epoch else {
            throw fault("标注、分析或授权已变化，请重新检索")
        }
        return PhotoSetCatalog(allGroups: groups, matching: matching)
    }
}
