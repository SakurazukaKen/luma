import Foundation

// Each member retains its own place in the filtered search result. A gallery
// cover does not give the other members its similarity score or evidence.
struct SemanticPhotoSet: Identifiable {
    fileprivate(set) var photos: [Shot]
    let isFaceSuggestion: Bool
    var cover: Shot { photos[0] }
    var id: String { cover.cacheID }
}

private struct SetSubject: Hashable {
    let model, session, look, work, character, costume: String
    let hair, clothing, backgrounds: Set<String>

    init?(_ person: Occurrence, backgrounds: Set<String>) {
        guard !person.model.isEmpty, !person.session.isEmpty else { return nil }
        self.backgrounds = backgrounds
        model = person.model
        session = person.session
        look = person.look
        work = person.cos?.work ?? ""
        character = person.cos?.character ?? ""
        costume = person.cos?.costume ?? ""
        hair = Set((person.colors?.hair ?? []).map(ManualColors.key))
        clothing = Set((person.colors?.clothing ?? []).map(ManualColors.key))
    }
}

extension Ratings {
    // Pass all hits after strict filtering and before paging. Preserve their original order.
    func semanticPhotoSets(_ ranked: [Shot], access: AnalysisAccess,
                           flag: StopFlag = StopFlag()) throws -> [SemanticPhotoSet] {
        try flag.checkpoint()
        let index = try SemanticIndex(directory: directory)
        let epoch = try index.analysisGeneration()
        let revision = try payloads(Int64.self, "PRAGMA data_version")
        guard try index.policyToken() == access.token else { throw fault("套图检索授权已变化") }
        func approved(_ edit: PeopleEdit) throws -> Bool {
            try peopleConflict(edit) == nil && !peopleNeedsReview(edit)
        }
        let models = Set(try profiles().filter(approved).map { $0.id.uuidString })
        let annotated = Set(try payloads(String.self,
            "SELECT DISTINCT json_quote(frame) FROM people_current WHERE frame IS NOT NULL"))
        let indexedFaces = try index.faceSources(flag: flag)
        let ratings = RatingSnapshot(self)
        let corrections = try faceCorrections().regions
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "yyyy:MM:dd HH:mm:ss"

        var seen = Set<String>()
        var photos = [Shot]()
        var firstCopy = [String: Int](), copies = [Int: Int]()
        var subjects = [SetSubject: Int]()
        var assignments = [Int]()
        var candidates = [(offset: Int, time: Date, face: FaceDetection, frame: String, scene: Set<String>)]()
        for shot in RecycledCopies(directory: directory).visible(ranked) {
            try flag.checkpoint()
            guard access.allows(shot), !isRecyclePath(shot.folder), seen.insert(shot.id).inserted else { continue }
            let offset = photos.count
            photos.append(shot)
            assignments.append(offset)
            guard let frame = annotationFrame(shot) else { continue }
            if let first = firstCopy[frame] {
                copies[offset] = first
                continue
            }
            firstCopy[frame] = offset
            let hasEdits = annotated.contains(frame)
            guard hasEdits || shot.frameVersion.map(indexedFaces.contains) == true else { continue }
            let scene = SceneMarks(ratings, on: shot)
            guard !scene.backgroundConflict else { continue }
            let edits = hasEdits ? try people(on: shot) : []
            let owners = edits.compactMap(\.person).filter(\.role.isSubject)
            if owners.count == 1, let key = SetSubject(owners[0], backgrounds: scene.backgrounds),
               models.contains(key.model), try edits.allSatisfy(approved) {
                if let first = subjects[key] { assignments[offset] = first }
                else { subjects[key] = offset }
            } else if !hasEdits, corrections[frame] == nil,
                      // Never re-hash unstamped files just to display suggested groups.
                      shot.evidence?.stamp != nil,
                      !shot.paired || shot.jpg.flatMap({ shot.evidence?.companions?[$0]?.stamp }) != nil,
                      let time = shot.capture?.captured.flatMap(clock.date),
                      let detections = try index.faceFrame(on: shot, access: access)?.detections,
                      detections.count == 1, let face = detections.first,
                      FaceMember(shot: shot, frame: frame, detection: face, edit: nil).clear {
                candidates.append((offset, time, face, frame, scene.backgrounds))
            }
        }

        // Unknown faces are suggestions, never edits. Keep the fixed representative and
        // ambiguity checks of FaceReview, bounded to a single local time window.
        candidates.sort {
            let a = photos[$0.offset], b = photos[$1.offset]
            return (a.folder, $0.time, a.id) < (b.folder, $1.time, b.id)
        }
        var reviews = [Set<String>: FaceReview]()
        var start: Date?, folder: String?
        var suggested = Set<Int>()
        var offsets = [String: Int]()
        for item in candidates {
            try flag.checkpoint()
            let shot = photos[item.offset]
            if folder != shot.folder || item.time.timeIntervalSince(start ?? .distantPast) > 900 {
                start = item.time
                folder = shot.folder
                reviews.removeAll()
            }
            offsets[shot.id] = item.offset
            reviews[item.scene, default: FaceReview()].add([item.face], on: shot, frame: item.frame, people: [])
            if let group = reviews[item.scene]?.groups.first(where: { $0.members.last?.shot.id == shot.id }),
               let anchor = offsets[group.anchor.shot.id] {
                assignments[item.offset] = anchor
                if anchor != item.offset { suggested.insert(anchor) }
            }
        }

        var slots = [Int: Int]()
        var result = [SemanticPhotoSet]()
        for (offset, shot) in photos.enumerated() {
            if offset % 256 == 0 { try flag.checkpoint() }
            let group = assignments[copies[offset] ?? offset]
            if let slot = slots[group] { result[slot].photos.append(shot) }
            else {
                slots[group] = result.count
                result.append(.init(photos: [shot], isFaceSuggestion: suggested.contains(group)))
            }
        }
        try flag.checkpoint()
        guard try revision == payloads(Int64.self, "PRAGMA data_version"),
              RecycledCopies(directory: directory).visible(photos).count == photos.count,
              try index.policyToken() == access.token, try index.analysisGeneration() == epoch else {
            throw fault("标注、分析或授权已变化，请重新检索")
        }
        return result
    }
}
