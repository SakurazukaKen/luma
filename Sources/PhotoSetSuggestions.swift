import Accelerate
import CryptoKit
import Foundation

// Each evaluation is confined to one shooting day, in capture order. Raw
// features never leave the disposable index and this short-lived projection.
struct PhotoSetSuggestions {
    struct Frame {
        let identity: String
        let seconds: Int?
        let hasFaceResult: Bool
        let faces: [FaceDetection]
        let vector: [Float]
        var people: [PeopleEdit]? = []
        var faceGroup: String?

        static func seconds(_ captured: String?) -> Int? {
            guard let captured else { return nil }
            let parts = captured.dropFirst(11).split(separator: ":").compactMap { Int($0) }
            return parts.count == 3 ? parts[0] * 3600 + parts[1] * 60 + parts[2] : nil
        }

        var owners: [Occurrence] { (people ?? []).compactMap(\.person).filter(\.role.isSubject) }

        var owner: Occurrence? {
            let subjects = owners
            return subjects.count == 1 ? subjects.first : nil
        }

        static func clear(_ face: FaceDetection) -> Bool {
            face.eyes.count == 2 && face.confidence >= 0.75 && (NormalizedBox(face.box)?.area ?? 0) > 0.0008
        }

        static func contains(_ person: Occurrence, _ face: FaceDetection) -> Bool {
            guard let region = NormalizedBox(person.box), let box = NormalizedBox(face.box) else { return false }
            return region.intersection(box) >= 0.65 * box.area
        }

        var foreground: [FaceDetection] {
            guard faces.count > 1 || people?.isEmpty == false else { return faces }
            let bystanders = (people ?? []).compactMap(\.person).filter { !$0.role.isSubject }
            let visible = faces.filter { face in !bystanders.contains { Self.contains($0, face) } }
            // Only a clearly dominant subject can relegate tiny background
            // faces. Explicitly marked subjects always take precedence.
            guard visible.count > 1, owners.isEmpty else { return visible }
            let areas = visible.map { NormalizedBox($0.box)?.area ?? 0 }
            guard let largest = areas.max(), let i = areas.firstIndex(of: largest),
                  Self.clear(visible[i]) else { return visible }
            return visible.indices.compactMap { areas[$0] > largest * 0.24 ? visible[$0] : nil }
        }

        var face: FaceDetection? {
            let visible = foreground
            guard visible.count == 1, let face = visible.first, Self.clear(face) else { return nil }
            if let owner, !Self.contains(owner, face) { return nil }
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

    // Equal scores must remain competitors, including a tie for first.
    private struct Candidates<ID> {
        private(set) var winner: ID?
        private(set) var best: Float = 0
        private var second: Float = 0
        var gap: Float { best - second }

        mutating func consider(_ id: ID, score: Float) {
            if score > best {
                second = best
                best = score
                winner = id
            } else { second = max(second, score) }
        }
    }

    private struct Subjects {
        var assigned: [Int: String]
        var centers: [String: [[Float]]]
        var diverse = Set<String>()

        func covers(_ vector: [Float], isolated: Bool) -> Bool {
            centers.contains { id, views in
                let cutoff: Float = isolated && diverse.contains(id) ? 0.435 : 0.50
                return views.contains { vDSP.dot($0, vector) >= cutoff }
            }
        }

        func subject(for vector: [Float], direct: Bool = false) -> String? {
            var candidates = Candidates<String>()
            for (id, references) in centers {
                let score = references.reduce(Float(0)) { max($0, vDSP.dot(vector, $1)) }
                candidates.consider(id, score: score)
            }
            guard let winner = candidates.winner else { return nil }
            if candidates.best >= 0.50 && candidates.gap >= FaceDetection.minGap { return winner }
            // A clear profile can agree with the pooled face more than
            // with any individual view. Never extend this to weak evidence.
            return direct && diverse.contains(winner) && candidates.best > 0.435 && candidates.gap > 0.085 ? winner : nil
        }
    }

    private func subjects(_ evidence: inout [PhotoSetEvidence]) throws -> Subjects {
        // First pool near-duplicates around fixed seeds. Choose the best
        // supported representatives before considering isolated faces.
        var samples = [Sample](), known = [String: [[Float]]]()
        var candidates = [(Int, [Float])]()
        var assigned = [Int: String]()
        for (i, frame) in frames.enumerated() {
            try flag.checkpoint()
            guard frame.people != nil else { evidence[i].basis = .conflict; continue }
            guard frame.owners.count <= 1, frame.foreground.count <= 1 else { continue }
            let owner = frame.owner
            if let id = owner?.photoSetID(in: libraryID, day: day) {
                evidence[i] = PhotoSetEvidence(setID: id, basis: .annotation)
            }
            let face = frame.face
            evidence[i].quality = Float(face?.confidence ?? 0)
            if let owner, !owner.model.isEmpty {
                let model = owner.model
                if let face { known[model, default: []].append(face.vector) }
                if !frame.vector.isEmpty { assigned[i] = model }
                continue
            }
            guard !frame.vector.isEmpty, let vector = face?.vector else { continue }
            if let group = frame.faceGroup {
                known["group:" + group, default: []].append(vector)
                assigned[i] = "group:" + group
                continue
            }
            candidates.append((i, vector))
            if let slot = samples.firstIndex(where: { vDSP.dot($0.seed, vector) >= 0.75 }) {
                samples[slot].add(vector)
            } else { samples.append(Sample(vector)) }
        }
        var matches = Subjects(assigned: assigned, centers: known)
        try addRepresentatives(samples, to: &matches)
        // Revisit even the earliest seed. No accepted face can shift another
        // person's representative or propagate its own identity to a neighbour.
        for (i, vector) in candidates {
            try flag.checkpoint()
            if let winner = matches.subject(for: vector, direct: true) {
                matches.assigned[i] = winner
            } else { evidence[i].basis = .conflict }
        }
        return matches
    }

    private func addRepresentatives(_ samples: [Sample], to matches: inout Subjects) throws {
        // Rank distinct views by support. Squared excess gives close
        // neighbours more weight than marginal matches to several people.
        let views = samples.map(\.center)
        var density = samples.map { Float($0.support) * 0.5 * 0.5 }
        for i in views.indices {
            try flag.checkpoint()
            for j in 0..<i {
                let match = vDSP.dot(views[i], views[j]) - 0.50
                guard match > 0 else { continue }
                density[i] += match * match * Float(samples[j].support)
                density[j] += match * match * Float(samples[i].support)
            }
        }

        // Pool different views around fixed, well-supported faces. A
        // member never moves the seed used to admit another member.
        var pools = [(views: Sample, count: Int)]()
        for i in views.indices.sorted(by: { density[$0] > density[$1] }) {
            try flag.checkpoint()
            let view = views[i]
            var candidates = Candidates<Int>()
            for (j, pool) in pools.enumerated() {
                candidates.consider(j, score: vDSP.dot(pool.views.seed, view))
            }
            if candidates.best < 0.50 {
                pools.append((Sample(view), samples[i].support))
            } else if let winner = candidates.winner, candidates.gap >= FaceDetection.minGap {
                pools[winner].views.add(view)
                pools[winner].count += samples[i].support
            }
        }
        // Distinct confirmed models always compete, even when the detector
        // returns practically identical embeddings for them.
        for pool in pools.sorted(by: { $0.count > $1.count }) {
            try flag.checkpoint()
            let center = pool.views.center
            // An isolated angle is a query, not its own rival. Repeated
            // faces still compete, as do all manually confirmed people.
            if !matches.covers(center, isolated: pool.count == 1) {
                let id = "unknown-\(matches.centers.count)"
                matches.centers[id] = [center]
                if pool.views.support >= 3 { matches.diverse.insert(id) }
            }
        }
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
               continuous(i, previous),
               vDSP.dot(vector, blocks[blocks.count - 1].sample.seed) >= 0.865 {
                blocks[blocks.count - 1].include(i, vector)
            } else {
                blocks.append(Block(offsets: [i], sample: Sample(vector)))
            }
        }
        return blocks.sorted { $0.offsets.count > $1.offsets.count }
    }

    private struct Outfit {
        let label: PhotoSetOutfit?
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
            var candidates = Candidates<Int>()
            for (j, group) in groups.enumerated() {
                candidates.consider(j, score: group.score(representative))
            }
            if candidates.best < 0.865 {
                groups.append(Outfit(label: nil, representatives: [representative], views: run))
            } else if candidates.gap < 0.025 {
                for i in run.offsets { evidence[i].basis = .conflict }
            } else if let winner = candidates.winner {
                for i in run.offsets { groups[winner].views.include(i, frames[i].vector) }
            }
        }
        return groups.map(\.views)
    }

    private func continuous(_ i: Int, _ j: Int) -> Bool {
        let left = frames[i], right = frames[j]
        guard let t = left.seconds, let u = right.seconds, abs(t - u) <= 90,
              !left.vector.isEmpty, !right.vector.isEmpty else { return false }
        return vDSP.dot(left.vector, right.vector) >= 0.875
    }

    // A whole-frame vector cannot establish what each person is wearing.
    // Require independent, repeated single-person views for each face, in
    // the same short take. Do not use other group shots as references.
    private func nearbyOutfits(_ i: Int, _ evidence: [PhotoSetEvidence], subjects: Subjects) -> [String]? {
        let faces = frames[i].foreground
        guard faces.allSatisfy(Frame.clear) else { return nil }
        var outfits = [String](), participants = Set<String>()
        let range = max(0, i - 10)...min(i + 10, frames.count - 1)
        for face in faces {
            guard let participant = subjects.subject(for: face.vector),
                  participants.insert(participant).inserted else { return nil }
            var matches = [String: Int]()
            for j in range {
                guard subjects.assigned[j] == participant, let id = evidence[j].setID, let other = frames[j].face,
                      face.similarity(other) >= FaceDetection.minCosine, continuous(i, j) else { continue }
                matches[id, default: 0] += 1
            }
            guard matches.count == 1, let (id, count) = matches.first, count >= 2,
                  !outfits.contains(id) else { return nil }
            outfits.append(id)
        }
        return outfits
    }

    private func groupPortraits(_ evidence: inout [PhotoSetEvidence], subjects: Subjects) throws {
        var combinations = [String: [Int]]()
        for (i, frame) in frames.enumerated() {
            try flag.checkpoint()
            let owners = frame.owners
            let outfits: [String]
            if owners.count > 1 {
                guard frame.foreground.count <= owners.count else { continue }
                outfits = owners.compactMap { $0.photoSetID(in: libraryID, day: day) }
                guard outfits.count == owners.count else { continue }
                guard Set(owners.map(\.model)).count == owners.count else {
                    evidence[i].basis = .conflict
                    continue
                }
            } else if frame.people != nil, owners.isEmpty, frame.foreground.count > 1,
                      let nearby = nearbyOutfits(i, evidence, subjects: subjects) {
                outfits = nearby
            } else { continue }
            let id = hashName((["portrait"] + outfits.sorted()).joined(separator: "\0"))
            combinations[id, default: []].append(i)
        }
        for (id, portraits) in combinations where portraits.count > 1 {
            var sample: Sample?
            for i in portraits where !frames[i].vector.isEmpty {
                if sample == nil { sample = Sample(frames[i].vector) }
                else { sample?.add(frames[i].vector) }
            }
            let center = sample?.center
            for i in portraits {
                try flag.checkpoint()
                let faces = frames[i].foreground, owners = frames[i].owners
                let clear = faces.count >= owners.count && faces.allSatisfy(Frame.clear)
                let quality = clear ? Float(faces.map(\.confidence).min() ?? 0) : 0
                evidence[i] = PhotoSetEvidence(setID: id, basis: owners.isEmpty ? .direct : .annotation,
                                               quality: quality)
                if let center, !frames[i].vector.isEmpty {
                    evidence[i].representativeness = vDSP.dot(frames[i].vector, center)
                }
            }
        }
    }

    // Freeze the direct votes. An inferred detail cannot endorse another
    // detail, even within the same uninterrupted take.
    private func fillGaps(_ evidence: inout [PhotoSetEvidence], subjects: Subjects) throws {
        let direct = evidence.map(\.setID)
        let weak = frames.indices.map { i in
            let frame = frames[i]
            return evidence[i].basis == .missing && frame.people?.isEmpty == true &&
                frame.faces.count <= 1 && frame.face == nil && frame.faceGroup == nil && !frame.vector.isEmpty
        }
        for i in frames.indices where weak[i] {
            try flag.checkpoint()
            guard let time = frames[i].seconds else { continue }
            var nearby = [Int](), intervening = [Int]()
            for step in [-1, 1] {
                let count = nearby.count
                for distance in 1...10 {
                    let j = i + distance * step
                    guard frames.indices.contains(j), let other = frames[j].seconds, abs(other - time) <= 45,
                          continuous(j - step, j) else { break }
                    if direct[j] == nil {
                        if nearby.count == count && (!weak[j] || !frames[j].faces.isEmpty) {
                            intervening.append(j)
                        }
                        if !weak[j] { break }
                    } else {
                        guard continuous(i, j) else { break }
                        nearby.append(j)
                    }
                }
            }
            // A visually close frame alone can suggest an original for
            // review, but cannot establish a link or a set membership.
            if nearby.count == 1, let j = nearby.first, frames[i].faces.isEmpty,
               vDSP.dot(frames[i].vector, frames[j].vector) > 0.915 {
                evidence[i] = PhotoSetEvidence(basis: .possibleEdit, supportingIdentities: [frames[j].identity])
            }
            guard nearby.count >= 2, let id = direct[nearby[0]] else { continue }
            // Even a single competing face without a set must veto a
            // return to the preceding portraits.
            guard nearby.allSatisfy({ direct[$0] == id }),
                  intervening.allSatisfy({ j in
                      guard weak[j], let face = frames[j].faces.first,
                            let subject = subjects.subject(for: face.vector) else { return false }
                      return subject == subjects.assigned[nearby[0]]
                  }) else {
                evidence[i].basis = .conflict
                continue
            }

            if let face = frames[i].faces.first {
                guard let subject = subjects.subject(for: face.vector),
                      nearby.allSatisfy({ subjects.assigned[$0] == subject }) else { continue }
                nearby = nearby.filter { j in
                    guard let other = frames[j].face else { return false }
                    return face.similarity(other) >= FaceDetection.minCosine
                }
                guard nearby.count >= 2 else { continue }
            }
            if let left = nearby.first(where: { $0 < i }), let right = nearby.first(where: { $0 > i }) {
                guard continuous(left, right) else { continue }
            } else {
                // One-sided votes need a current detection result, a close
                // visual match to both votes and one very near hit.
                guard frames[i].hasFaceResult else { continue }
                nearby = nearby.filter { vDSP.dot(frames[i].vector, frames[$0].vector) > 0.915 }
                let close = (time - 15)...(time + 15)
                guard nearby.count >= 2, nearby.contains(where: { frames[$0].seconds.map(close.contains) == true })
                else { continue }
            }
            evidence[i] = PhotoSetEvidence(setID: id, basis: .neighbors,
                supportingIdentities: nearby.sorted().map { frames[$0].identity })
        }
    }

    func evaluate() throws -> [PhotoSetEvidence] {
        var evidence = [PhotoSetEvidence](repeating: .init(), count: frames.count)
        let subjects = try subjects(&evidence)
        let singles = Dictionary(grouping: subjects.assigned, by: \.value)
        for members in singles.values {
            let groups = try outfits(members.map(\.key).sorted(), &evidence)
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
        try groupPortraits(&evidence, subjects: subjects)
        try fillGaps(&evidence, subjects: subjects)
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
                guard decision.basis == .direct, decisions[photo]?.basis == .direct,
                      let next = decision.setID, next.hasPrefix("auto:"),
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

    struct FaceChoices: Hashable {
        var group: String?
        var ignored = Set<[Double]>()
    }

    // Two JSONEncoder instances may write the same detections in different
    // key orders. Include the actual face inputs, not per-Mac preview metadata.
    private static let faceKeys: NSCache<NSData, NSData> = {
        let keys = NSCache<NSData, NSData>()
        keys.countLimit = 100_000
        return keys
    }()

    private static func faceDigest(_ bytes: Data) -> Data {
        let key = Data(SHA256.hash(data: bytes)) as NSData
        if let value = faceKeys.object(forKey: key) { return value as Data }
        guard let frame = try? JSONDecoder().decode(FaceFrame.self, from: bytes) else { return key as Data }
        var digest = SHA256()
        digest.update(data: Data((frame.source + "\0" + frame.model).utf8))
        for face in frame.detections {
            (face.box + [face.confidence] + face.eyes.flatMap { $0 }).withUnsafeBytes { digest.update(bufferPointer: $0) }
            face.vector.withUnsafeBytes { digest.update(bufferPointer: $0) }
        }
        let result = Data(digest.finalize())
        faceKeys.setObject(result as NSData, forKey: key)
        return result
    }

    private struct Input {
        let member: PhotoSetMember
        let features: SemanticIndex.SetFeatures?
        let people: [PeopleEdit]?
        var choices = FaceChoices()

        func fingerprint(_ hash: inout Hasher) {
            hash.combine(member.identity)
            hash.combine(member.shot.capture?.captured)
            hash.combine(member.shot.frameVersion)
            hash.combine(people?.map(\.version))
            hash.combine(choices)
            for bytes in [features?.faces, features?.vector] {
                hash.combine(bytes?.count)
                bytes?.withUnsafeBytes { hash.combine(bytes: $0) }
            }
        }

        // Swift Hasher is process-local. Use the exact ordered inputs for a
        // portable day key, independent of a Mac's mount path and polling cursor.
        func fingerprint(_ hash: inout SHA256) {
            func append(_ value: String) { hash.update(data: Data((value + "\0").utf8)) }
            append(member.identity)
            append(member.shot.frameVersion ?? "")
            append(member.shot.capture?.captured ?? "")
            append(people?.map { $0.version.uuidString }.joined(separator: ",") ?? "conflict")
            append(choices.group ?? "")
            for box in choices.ignored.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                append(box.map { String($0.bitPattern) }.joined(separator: ","))
            }
            if let faces = features?.faces {
                hash.update(data: PhotoSetSuggestions.faceDigest(faces))
            } else { append("none") }
            if let vector = features?.vector { hash.update(data: vector) }
        }

        func frame(_ profile: SemanticProfile) -> Frame {
            var vector = [Float](), faces = [FaceDetection](), hasFaceResult = false
            if let data = features?.faces, let stored = try? JSONDecoder().decode(FaceFrame.self, from: data),
               stored.source == member.shot.frameVersion, stored.model == FaceDetection.version,
               FaceDetection.validFrame(stored.detections) {
                faces = stored.detections
                hasFaceResult = true
            }
            if let bytes = features?.vector, profile.validUnitVector(bytes) {
                vector = bytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            }
            var edits = people
            if !choices.ignored.isEmpty {
                let hidden = faces.filter { choices.ignored.contains($0.box) }
                faces.removeAll { choices.ignored.contains($0.box) }
                // Do not transfer a vanished or ambiguous correction, or
                // reintroduce an ignored subject through a whole-frame match.
                if Set(hidden.map(\.box)) != choices.ignored || hidden.count != choices.ignored.count || faces.isEmpty {
                    edits = nil
                }
                edits?.removeAll { edit in
                    guard let person = edit.person else { return false }
                    return hidden.contains { Frame.contains(person, $0) }
                }
            }
            return Frame(identity: member.identity, seconds: Frame.seconds(member.shot.capture?.captured),
                         hasFaceResult: hasFaceResult,
                         faces: faces, vector: vector, people: edits, faceGroup: choices.group)
        }
    }

    static func evaluate(_ members: [PhotoSetMember], libraryID: String, db: Ratings, index: SemanticIndex,
                         access: AnalysisAccess, flag: StopFlag, preparing: PhotoSetPreparation?,
                         covers: inout [String: String]) throws -> [String: PhotoSetEvidence] {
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
                    let annotation = db.annotationFrame(member.shot)
                    var choices = FaceChoices()
                    if let annotation, let regions = corrections[annotation] {
                        for region in regions {
                            guard case .ignore = region.action else {
                                return Input(member: member, features: nil,
                                             people: member.people?.isEmpty == true ? nil : member.people)
                            }
                            choices.ignored.insert(region.box)
                        }
                    }
                    var features: SemanticIndex.SetFeatures?
                    for shot in member.copies where shot.frameVersion == member.shot.frameVersion {
                        guard let found = try read(shot) else { continue }
                        features = found
                        if found.vector != nil { break }
                    }
                    #if LUMA2
                    if let source = member.shot.frameVersion, let annotation {
                        guard let choice = review(annotation, source, features?.faces) else {
                            return Input(member: member, features: nil, people: nil)
                        }
                        choices.ignored.formUnion(choice.ignored)
                        choices.group = choice.group
                    }
                    #endif
                    return Input(member: member, features: features, people: member.people, choices: choices)
                }
                var signature: String?
                if let token = access.token, access.shared != nil, inputs.allSatisfy({ input in
                    // A review can deliberately withhold face evidence from an
                    // indexed frame. Keep its conflict beside the other decisions.
                    guard input.member.indexedOnNAS,
                          let source = input.member.shot.frameVersion,
                          source.components(separatedBy: ".").first == input.member.identity else { return false }
                    return true
                }) {
                    var digest = SHA256()
                    digest.update(data: Data(["sets-v1", libraryID, token, day, index.profile.remoteID].joined(separator: "\0").utf8))
                    for input in inputs { input.fingerprint(&digest) }
                    let key = digest.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
                    signature = key
                    if let stored = try index.preparedDay(day, signature: key) {
                        result.merge(stored.decisions) { _, new in new }
                        covers.merge(stored.covers) { _, new in new }
                        if let preparing, !preparing.remote.contains(key) { preparing.publish.append(stored) }
                        continue
                    }
                    if let preparing, preparing.remote.contains(key) {
                        // Fetch only after closing the SQLite read transaction.
                        preparing.fetch.append((day, key, inputs.compactMap { $0.member.shot.frameVersion }))
                        continue
                    }
                }
                var hash = Hasher()
                for input in inputs { input.fingerprint(&hash) }
                let fingerprint = hash.finalize()
                let key = [db.url.path, libraryID, day].joined(separator: "\0") as NSString
                let prior = cache.object(forKey: key)
                var decisions: [String: PhotoSetEvidence]
                if let prior, prior.fingerprint == fingerprint {
                    decisions = prior.decisions
                } else {
                    let frames = try inputs.map { input in
                        try flag.checkpoint()
                        return input.frame(index.profile)
                    }
                    let suggestions = Self(libraryID: libraryID, day: day, frames: frames, flag: flag)
                    decisions = Dictionary(uniqueKeysWithValues: zip(frames.map(\.identity), try suggestions.evaluate()))
                    prior?.preserveIDs(&decisions)
                    cache.setObject(Day(fingerprint, decisions: decisions), forKey: key, cost: inputs.count)
                }
                if let signature, let preparing {
                    preparing.prepare(day: day, signature: signature, members: inputs.map(\.member), decisions: decisions)
                }
                result.merge(decisions) { _, new in new }
            }
        }
        return result
    }
}
