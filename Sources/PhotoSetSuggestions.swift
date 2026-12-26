import Accelerate
import Foundation

// Each evaluation is confined to one shooting day, in capture order. Raw
// features never leave the disposable index and this short-lived projection.
struct PhotoSetSuggestions {
    struct Frame {
        let identity: String
        let captured: String?
        let faces: [FaceDetection]
        let vector: [Float]
        var people: [PeopleEdit]? = []
        var faceGroup: String?

        var seconds: Int? {
            guard let captured else { return nil }
            let parts = captured.dropFirst(11).split(separator: ":").compactMap { Int($0) }
            return parts.count == 3 ? parts[0] * 3600 + parts[1] * 60 + parts[2] : nil
        }

        var owner: Occurrence? {
            let owners = (people ?? []).compactMap(\.person).filter(\.role.isSubject)
            return owners.count == 1 ? owners.first : nil
        }

        var face: FaceDetection? {
            guard faces.count == 1, let face = faces.first, face.eyes.count == 2,
                  face.confidence >= 0.75, let box = NormalizedBox(face.box), box.area > 0.0008 else { return nil }
            if let people, !people.isEmpty {
                let matched = people.compactMap(\.person).filter { person in
                    guard let region = NormalizedBox(person.box) else { return false }
                    return region.intersection(box) >= 0.65 * box.area
                }
                guard matched.count == 1, matched[0].role.isSubject else { return nil }
            }
            return face
        }
    }

    let libraryID: String
    let day: String
    let frames: [Frame]
    let flag: StopFlag

    private struct Sample {
        let seed: [Float]
        var sum: [Float]
        var support = 1

        init(_ vector: [Float]) { seed = vector; sum = vector }

        mutating func add(_ vector: [Float]) {
            vDSP.add(sum, vector, result: &sum)
            support += 1
        }

        var center: [Float] { vDSP.divide(sum, max(0.000001, sqrt(vDSP.dot(sum, sum)))) }
    }

    private func subjects(_ evidence: inout [PhotoSetEvidence]) throws -> [[Int]] {
        // First pool near-duplicates around fixed seeds. Choose the best
        // supported representatives before considering isolated faces.
        var samples = [Sample](), known = [String: [[Float]]]()
        var candidates = [(Int, [Float])]()
        var assigned = [String: [Int]]()
        for (i, frame) in frames.enumerated() {
            try flag.checkpoint()
            guard let people = frame.people else { evidence[i].basis = .conflict; continue }
            let owner = frame.owner
            if let id = owner?.photoSetID(in: libraryID, day: day) {
                evidence[i] = PhotoSetEvidence(setID: id, basis: .annotation)
            }
            guard people.isEmpty || owner != nil else { continue }
            let face = frame.face
            evidence[i].quality = Float(face?.confidence ?? 0)
            if let owner, !owner.model.isEmpty {
                let model = owner.model
                if let face { known[model, default: []].append(face.vector) }
                if !frame.vector.isEmpty { assigned[model, default: []].append(i) }
                continue
            }
            guard !frame.vector.isEmpty, let vector = face?.vector else { continue }
            if let group = frame.faceGroup {
                known["group:" + group, default: []].append(vector)
                assigned["group:" + group, default: []].append(i)
                continue
            }
            candidates.append((i, vector))
            if let slot = samples.firstIndex(where: { vDSP.dot($0.seed, vector) >= 0.75 }) {
                samples[slot].add(vector)
            } else { samples.append(Sample(vector)) }
        }
        // Distinct confirmed models always compete, even when the detector
        // returns practically identical embeddings for them.
        var centers = known
        for sample in samples.sorted(by: { $0.support > $1.support }) {
            try flag.checkpoint()
            let center = sample.center
            if !centers.values.contains(where: { $0.contains { vDSP.dot($0, center) >= 0.50 } }) {
                centers["unknown-\(centers.count)"] = [center]
            }
        }
        // Revisit even the earliest seed. No accepted face can shift another
        // person's representative or propagate its own identity to a neighbour.
        for (i, vector) in candidates {
            try flag.checkpoint()
            var best: Float = 0, second: Float = 0, winner = ""
            for (id, references) in centers {
                let score = references.reduce(Float(0)) { max($0, vDSP.dot(vector, $1)) }
                if score > best { second = best; best = score; winner = id }
                else { second = max(second, score) }
            }
            if best >= 0.50 && best - second >= FaceDetection.minGap {
                assigned[winner, default: []].append(i)
            } else { evidence[i].basis = .conflict }
        }
        return assigned.values.map { $0.sorted() }
    }

    private struct Block {
        var offsets: [Int]
        var sample: Sample

        mutating func include(_ i: Int, _ vector: [Float]) {
            offsets.append(i)
            sample.add(vector)
        }
    }

    // Time gaps and scene changes delimit samples, never sets. Compare
    // each run as a whole, including changes of pose or accessories.
    private func blocks(_ offsets: [Int]) throws -> [Block] {
        var blocks = [Block]()
        for i in offsets {
            try flag.checkpoint()
            let vector = frames[i].vector
            if let previous = blocks.last?.offsets.last, i - previous <= 10,
               frames[previous].owner?.photoSetOutfit == frames[i].owner?.photoSetOutfit,
               let t = frames[i].seconds, let prior = frames[previous].seconds, t - prior <= 90,
               vDSP.dot(vector, frames[previous].vector) >= 0.875,
               vDSP.dot(vector, blocks[blocks.count - 1].sample.seed) >= 0.865 {
                blocks[blocks.count - 1].include(i, vector)
            } else {
                blocks.append(Block(offsets: [i], sample: Sample(vector)))
            }
        }
        return blocks.sorted { $0.offsets.count > $1.offsets.count }
    }

    private struct Outfit {
        let label: String?
        var representatives: [[Float]]
        var views: Block

        func score(_ vector: [Float]) -> Float {
            let best = representatives.reduce(Float(0)) { max($0, vDSP.dot($1, vector)) }
            return label != nil ? best : min(best, vDSP.dot(views.sample.center, vector))
        }
    }

    private func outfits(_ offsets: [Int], _ evidence: inout [PhotoSetEvidence]) throws -> [Block] {
        // Keep every labelled outfit as a separate competitor. Only confirmed
        // views may establish another representative for the same outfit.
        var groups = [Outfit]()
        let runs = try blocks(offsets)
        for run in runs {
            guard let label = frames[run.offsets[0]].owner?.photoSetOutfit else { continue }
            if let j = groups.firstIndex(where: { $0.label == label }) {
                groups[j].representatives.append(run.sample.center)
                for i in run.offsets { groups[j].views.include(i, frames[i].vector) }
            } else {
                groups.append(Outfit(label: label, representatives: [run.sample.center], views: run))
            }
        }
        for run in runs where frames[run.offsets[0]].owner?.photoSetOutfit == nil {
            try flag.checkpoint()
            let representative = run.sample.center
            var best: Float = 0, second: Float = 0, winner = 0
            for (j, group) in groups.enumerated() {
                let score = group.score(representative)
                if score > best { second = best; best = score; winner = j }
                else { second = max(second, score) }
            }
            if best < 0.865 {
                groups.append(Outfit(label: nil, representatives: [representative], views: run))
            } else if best - second < 0.025 {
                for i in run.offsets { evidence[i].basis = .conflict }
            } else {
                for i in run.offsets { groups[winner].views.include(i, frames[i].vector) }
            }
        }
        return groups.map(\.views)
    }

    func evaluate() throws -> [PhotoSetEvidence] {
        var evidence = [PhotoSetEvidence](repeating: .init(), count: frames.count)
        for offsets in try subjects(&evidence) {
            let groups = try outfits(offsets, &evidence)
            // Distinct whole-frame similarity alone is not evidence of
            // a costume change. Require repeated direct subject matches.
            for group in groups where group.offsets.count > 1 {
                let anchor = group.offsets.min()!
                let named = group.offsets.compactMap { evidence[$0].setID }
                let id = named.first ?? "auto:" + hashName([libraryID, day, "suggestion", frames[anchor].identity].joined(separator: "\0"))
                let center = group.sample.center
                for i in group.offsets {
                    if evidence[i].setID == nil {
                        evidence[i].setID = id
                        evidence[i].basis = .direct
                    }
                    evidence[i].representativeness = vDSP.dot(frames[i].vector, center)
                }
            }
        }
        return evidence
    }
}

extension PhotoSetSuggestions {
    // Revalidate every individual copy before looking in this bounded cache.
    // A face can compete with every other subject that day. No other day is
    // affected. Retain neither the feature blobs nor shots or previews.
    private final class Day {
        let fingerprint: Int
        let decisions: [String: PhotoSetEvidence]

        init(_ fingerprint: Int, decisions: [String: PhotoSetEvidence]) {
            self.fingerprint = fingerprint
            self.decisions = decisions
        }

        // Keep only the opaque ID when unambiguous surviving direct members
        // agree. A split, merge or manual decision never inherits it this way.
        func preserveIDs(_ current: inout [String: PhotoSetEvidence]) {
            var votes = [String: Set<String>](), successors = [String: Set<String>]()
            var surviving = [String: Int]()
            for (photo, decision) in current {
                guard let next = decision.setID, next.hasPrefix("auto:"),
                      let old = decisions[photo]?.setID, old.hasPrefix("auto:") else { continue }
                votes[next, default: []].insert(old)
                successors[old, default: []].insert(next)
                surviving[next, default: 0] += 1
            }
            let reserved = Set(current.values.compactMap(\.setID))
            for (photo, decision) in current {
                guard let next = decision.setID, surviving[next, default: 0] >= 2, votes[next]?.count == 1,
                      let old = votes[next]?.first, !reserved.contains(old), successors[old]?.count == 1 else { continue }
                current[photo]?.setID = old
            }
        }
    }

    private static let cache: NSCache<NSString, Day> = {
        let cache = NSCache<NSString, Day>()
        cache.totalCostLimit = 150_000
        return cache
    }()

    private struct Input {
        let member: PhotoSetMember
        let features: SemanticIndex.SetFeatures?
        let people: [PeopleEdit]?
        var faceGroup: String?

        func fingerprint(_ hash: inout Hasher) {
            hash.combine(member.identity)
            hash.combine(member.shot.capture?.captured)
            hash.combine(member.shot.frameVersion)
            hash.combine(people?.map(\.version))
            hash.combine(faceGroup)
            for bytes in [features?.faces, features?.vector] {
                hash.combine(bytes?.count)
                bytes?.withUnsafeBytes { hash.combine(bytes: $0) }
            }
        }

        func frame(_ profile: SemanticProfile) -> Frame {
            var vector = [Float](), faces = [FaceDetection]()
            if let data = features?.faces, let stored = try? JSONDecoder().decode(FaceFrame.self, from: data),
               stored.source == member.shot.frameVersion, stored.model == FaceDetection.version,
               FaceDetection.validFrame(stored.detections) {
                faces = stored.detections
            }
            if let bytes = features?.vector, profile.validUnitVector(bytes) {
                vector = bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            }
            return Frame(identity: member.identity, captured: member.shot.capture?.captured,
                         faces: faces, vector: vector, people: people, faceGroup: faceGroup)
        }
    }

    static func evaluate(_ members: [PhotoSetMember], libraryID: String, db: Ratings, index: SemanticIndex,
                         access: AnalysisAccess, flag: StopFlag) throws -> [String: PhotoSetEvidence] {
        let corrections = try db.faceCorrections().regions
        #if LUMA2
        let review = try LocalPeople.photoSetReview(in: db, access: access)
        #endif
        var result = [String: PhotoSetEvidence]()
        try index.withSetFeatures(access: access) { read in
            for (day, offsets) in Dictionary(grouping: members.indices, by: { members[$0].day }) {
                guard let day else { continue }
                let inputs = try offsets.map { i -> Input in
                    try flag.checkpoint()
                    let member = members[i]
                    if let annotation = db.annotationFrame(member.shot), corrections[annotation] != nil {
                        return Input(member: member, features: nil,
                                     people: member.people?.isEmpty == true ? nil : member.people)
                    }
                    var features: SemanticIndex.SetFeatures?
                    for shot in member.copies where shot.frameVersion == member.shot.frameVersion {
                        guard let found = try read(shot) else { continue }
                        features = found
                        if found.vector != nil { break }
                    }
                    #if LUMA2
                    if let payload = features?.faces, let source = member.shot.frameVersion,
                       let annotation = db.annotationFrame(member.shot) {
                        let choice = review(annotation, source, payload)
                        guard choice.allowed else { return Input(member: member, features: nil, people: nil) }
                        return Input(member: member, features: features, people: member.people, faceGroup: choice.group)
                    }
                    #endif
                    return Input(member: member, features: features, people: member.people)
                }
                var hash = Hasher()
                for input in inputs { input.fingerprint(&hash) }
                let fingerprint = hash.finalize()
                let key = [db.url.path, libraryID, day].joined(separator: "\0") as NSString
                let prior = cache.object(forKey: key)
                if let prior, prior.fingerprint == fingerprint {
                    result.merge(prior.decisions) { _, new in new }
                    continue
                }
                let frames = try inputs.map { input in
                    try flag.checkpoint()
                    return input.frame(index.profile)
                }
                let suggestions = Self(libraryID: libraryID, day: day, frames: frames, flag: flag)
                var decisions = Dictionary(uniqueKeysWithValues: zip(frames.map(\.identity), try suggestions.evaluate()))
                prior?.preserveIDs(&decisions)
                cache.setObject(Day(fingerprint, decisions: decisions), forKey: key, cost: inputs.count)
                result.merge(decisions) { _, new in new }
            }
        }
        return result
    }
}
