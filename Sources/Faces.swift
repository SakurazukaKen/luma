import Accelerate
import Foundation

struct FaceDetection: Codable, Equatable {
    static let version = FaceIndexMigration.version
    static let dimensions = 512
    static let minCosine: Float = 0.55, minGap: Float = 0.08

    static func accepts(_ top: Float, runnerUp: Float?) -> Bool {
        top >= minCosine && (runnerUp.map { top - $0 >= minGap } ?? true)
    }

    // Anonymous suggestions only. Model samples keep the stricter gate above.
    static func groups(_ top: Float, runnerUp: Float) -> Bool {
        top >= 0.50 && top >= runnerUp + (top >= 0.65 ? 0.01 : 0.03)
    }

    let box: [Double] // Normalized [left, top, right, bottom] on the oriented frame.
    let eyes: [[Double]]
    let confidence: Double
    let vector: [Float]
}

extension FaceDetection {
    var valid: Bool {
        NormalizedBox(box) != nil &&
            (eyes.isEmpty || (eyes.count == 2 && eyes.allSatisfy { point in
                point.count == 2 && point.allSatisfy { (0...1).contains($0) }
            })) && (0...1).contains(confidence) && vector.count == Self.dimensions &&
            vector.allSatisfy { (-1...1).contains($0) } &&
            abs(vector.reduce(0.0) { $0 + Double($1) * Double($1) } - 1) < 0.001
    }

    static func validFrame(_ detections: [FaceDetection]) -> Bool {
        detections.count <= 64 && detections.allSatisfy(\.valid)
    }

    func similarity(_ other: FaceDetection) -> Float {
        vDSP.dot(vector, other.vector)
    }
}

struct FaceMember: Identifiable {
    let shot: Shot
    let frame: String
    let detection: FaceDetection
    let edit: PeopleEdit?
    var id: String { hashName(frame + String(describing: detection.box)) }
    var qualityIssue: String? {
        if detection.eyes.count != 2 { return "缺少双眼定位" }
        if detection.confidence < 0.9 { return "检测分低于 0.90" }
        return nil
    }
    var clear: Bool { qualityIssue == nil }
    var sampleKey: String? {
        guard clear, let edit, let person = edit.person, !person.model.isEmpty else { return nil }
        return hashName(FaceDetection.version + id + edit.version.uuidString)
    }

    // The original manual marker included a fixed salt and the selected
    // rectangle. Reconstruct only that opaque key, never a former descriptor.
    // A person created by confirming a detection retains that exact rectangle
    // even when the new detector shifts slightly. A larger person box alone
    // cannot establish which face was selected.
    var sampleMarkers: [String] {
        guard let sampleKey, let edit, let person = edit.person else { return [] }
        let salt = "YuNet-2023mar-SFace-2021dec-sRGB2560-960-v1"
        var markers = [sampleKey, hashName(salt + id + edit.version.uuidString)]
        if person.box != detection.box, let region = NormalizedBox(person.box),
           let face = NormalizedBox(detection.box), region.intersection(face) >= 0.75 * max(region.area, face.area) {
            let approvedID = hashName(frame + String(describing: person.box))
            markers.append(hashName(salt + approvedID + edit.version.uuidString))
        }
        return markers
    }
}

struct FaceGroup: Identifiable {
    let anchor: FaceMember
    var members: [FaceMember]
    var id: String { anchor.id }
    var name: String?
    var placement: String? // Existing manual directory assignment, independent of the cover.
    var anchorRivals = [FaceDetection]() // Other eligible faces beside a restored representative.
    // Frozen before matching the pending frames. Arrivals cannot extend a chain.
    var references = [FaceDetection]()
    var samples = [FaceDetection]()
    var center = [Float]()

    mutating func refreshSamples() {
        guard members.count > 1 else { return }
        let count = min(8, members.count - 1)
        samples = (0..<count).map { members[1 + $0 * (members.count - 1) / count].detection }
        samples.removeAll { references.contains($0) }
        var total = anchor.detection.vector
        for sample in samples { vDSP.add(total, sample.vector, result: &total) }
        let length = sqrt(vDSP.dot(total, total))
        center = length > 1e-6 ? vDSP.divide(total, length) : []
    }

    func scores(_ face: FaceDetection) -> (best: Float, support: Float) {
        var best = face.similarity(anchor.detection), support: Float = -1
        for reference in references {
            let score = face.similarity(reference)
            support = max(support, min(best, score))
            best = max(best, score)
        }
        guard best >= 0.32, !center.isEmpty else { return (best, support) }
        var first = best
        for sample in samples {
            let score = face.similarity(sample)
            support = max(support, min(first, score))
            first = max(first, score)
        }
        if support >= 0.43 {
            // Only fixed references can outrank a strong direct match.
            let corroborated = max(min(first + 0.06, vDSP.dot(face.vector, center)), (first + support) / 2)
            best = max(best, min(0.55, corroborated))
        }
        return (best, support)
    }

    var title: String { (name ?? "未命名") + " · " + id.prefix(6) }
}

struct FaceRelocation: Identifiable {
    enum Reason: Equatable {
        case missing(total: Int)
        case overlapping(owners: Int)
        case multiple(count: Int, shared: Int)
    }

    let shot: Shot
    let edit: PeopleEdit
    let reason: Reason
    var id: UUID { edit.id }

    var evidence: String {
        switch reason {
        case let .missing(total):
            return "人物框内未定位到人脸 · 全图检测到 \(total) 张脸"
        case let .overlapping(owners):
            return "人物框重叠 · 同一个人脸检测框匹配 \(owners) 个人物框"
        case let .multiple(count, shared):
            return "框内多张脸 · 检测到 \(count) 张可能匹配的人脸" +
                (shared > 0 ? "，其中 \(shared) 张因人物框重叠也匹配了其他框" : "")
        }
    }

    func subject(_ names: [String: String]) -> String {
        let person = edit.person!
        return person.role.title + " · " + (names[person.model] ?? "未命名") + " · " + id.uuidString.prefix(6)
    }
}

struct FaceCandidate: Identifiable {
    let member: FaceMember
    let sample: FaceMember
    let model: UUID
    let score: Float
    var id: String { member.id }
}

struct FaceReview {
    var samples = [FaceMember]()
    var candidates = [FaceCandidate]()
    var pending = [FaceRelocation]()
    var confirmed = [FaceMember]()
    var groups = [FaceGroup]()
    var coverage = 0
    var detected = 0
    var matchNotes = [String: String]()
    var hasStoredSamples = false
    var lastCorrection: String?
    private(set) var rejected = [String: Set<UUID>]()
    private(set) var manual = [UUID: [FaceMember]]()

    // Corrections stay attached to the uniquely located face. The session
    // editor can honor a veto without assigning or storing a face embedding.
    var sessionFaces: [(edit: UUID, clear: Bool, rejected: Set<String>)] {
        let members = confirmed + groups.flatMap(\.members) + manual.values.flatMap { $0 }
        return members.compactMap { member in
            guard let id = member.edit?.id else { return nil }
            return (id, member.clear, Set((rejected[member.id] ?? []).map(\.uuidString)))
        }
    }

    func search(_ query: String) -> [FaceGroup] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return groups.filter { group in
            key.isEmpty || group.title.localizedCaseInsensitiveContains(key) ||
                group.members.contains { $0.shot.main.localizedCaseInsensitiveContains(key) }
        }
    }

    func searchPending(_ query: String, names: [String: String]) -> [FaceRelocation] {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return pending.filter { item in
            key.isEmpty || item.shot.main.localizedCaseInsensitiveContains(key) ||
                item.subject(names).localizedCaseInsensitiveContains(key) ||
                item.evidence.localizedCaseInsensitiveContains(key)
        }
    }

    mutating func add(_ detections: [FaceDetection], on shot: Shot, frame: String, people: [PeopleEdit],
                      corrections: [FaceRegion] = []) {
        let located = locate(detections, on: shot, frame: frame, people: people, corrections: corrections)
        group(located.unknown, fixed: located.fixed)
    }

    // Only a unique location in both directions can reuse an existing edit.
    // Ambiguous, background and ignored regions never become candidates.
    mutating func locate(_ detections: [FaceDetection], on shot: Shot, frame: String, people: [PeopleEdit],
                         corrections: [FaceRegion]) -> (unknown: [FaceMember], fixed: [FaceDetection]) {
        guard FaceDetection.validFrame(detections) else { return ([], []) }
        var unknown = [FaceMember]()
        var fixed = [FaceDetection]()
        let overlaps = detections.map { face in
            people.filter { edit in
                guard let owner = NormalizedBox(edit.person!.box), let detected = NormalizedBox(face.box) else { return false }
                return owner.intersection(detected) >= 0.65 * detected.area
            }
        }
        // Each match records how many people boxes also claimed that detection.
        var matches = [UUID: [Int]]()
        for owners in overlaps {
            for owner in owners { matches[owner.id, default: []].append(owners.count) }
        }
        for (face, owners) in zip(detections, overlaps) {
            if owners.count > 1 { continue }
            let member = FaceMember(shot: shot, frame: frame, detection: face, edit: owners.first)
            if let owner = owners.first {
                guard matches[owner.id]?.count == 1, let person = owner.person, person.role.isSubject else { continue }
                if !person.model.isEmpty {
                    confirmed.append(member)
                    fixed.append(face)
                    continue
                }
            }
            var assignment: UUID?, ignored = false
            for region in corrections where region.contains(face) {
                // A moved or ambiguous region must not transfer a correction to a neighbour.
                guard detections.filter(region.contains).count == 1 else { ignored = true; break }
                switch region.action {
                case .ignore: ignored = true
                case let .reject(model): rejected[member.id, default: []].insert(model)
                case .split, .merge, .rename: assignment = region.group
                }
            }
            if ignored { continue }
            if let group = assignment {
                manual[group, default: []].append(member)
                fixed.append(face)
            } else {
                unknown.append(member)
            }
        }
        for edit in people where edit.person?.role.isSubject == true {
            let counts = matches[edit.id] ?? []
            let reason: FaceRelocation.Reason
            switch counts.count {
            case 0: reason = .missing(total: detections.count)
            case 1 where counts[0] == 1: continue
            case 1: reason = .overlapping(owners: counts[0])
            default: reason = .multiple(count: counts.count, shared: counts.filter { $0 > 1 }.count)
            }
            pending.append(FaceRelocation(shot: shot, edit: edit, reason: reason))
        }
        return (unknown, fixed)
    }

    // Every update remains anchored to a fixed view, even as the center evolves.
    // Reject ambiguous matches and competing claims from the same photograph.
    mutating func group(_ faces: [FaceMember], fixed: [FaceDetection], occupied: Set<Int> = []) {
        let targets: [Int?] = faces.enumerated().map { index, face in
            var best: Int?, top: Float = -1, second: Float = -1, support: Float = -1
            for i in groups.indices where !occupied.contains(i) {
                let (score, corroboration) = groups[i].scores(face.detection)
                if score > top { second = top; top = score; best = i; support = corroboration }
                else if score > second { second = score }
            }
            guard let best else { return nil }
            let group = groups[best]
            if group.placement == nil {
                guard FaceDetection.groups(top, runnerUp: second) else { return nil }
            } else if !group.references.isEmpty && support >= 0.48 {
                guard top >= 0.50, top >= second + 0.04 else { return nil }
            } else if !FaceDetection.accepts(top, runnerUp: second) { return nil }
            // Check the reverse match against every face in this frame, even
            // one whose own first choice is a different group.
            for other in faces.indices where other != index {
                if top < group.scores(faces[other].detection).best + 0.08 { return nil }
            }
            // A fixed placement may veto a competing match, never move.
            if fixed.contains(where: { top < group.scores($0).best + 0.08 }) { return nil }
            // Restored groups are loaded first. Do not let one recruit a
            // former anchor that could not distinguish its two subjects.
            if groups[best].anchorRivals.contains(where: { top < $0.similarity(face.detection) + 0.08 }) { return nil }
            return best
        }
        for (face, target) in zip(faces, targets) {
            if let target {
                groups[target].members.append(face)
                groups[target].refreshSamples()
            } else {
                groups.append(FaceGroup(anchor: face, members: [face]))
            }
        }
    }
}

extension Ratings {
    func faceCorrections() throws -> (names: [UUID: String], regions: [String: [FaceRegion]], last: String?) {
        var last: String?
        var names = [UUID: String](), corrections = [String: [FaceRegion]]()
        for change in try payloads(FaceCorrection.self, "SELECT payload FROM face_correction ORDER BY seq") {
            last = "\(change.action.title) · \(change.members.count) 人次"
            if case let .rename(name) = change.action { names[change.id] = name }
            for member in change.members {
                corrections[member.frame, default: []].append(
                    FaceRegion(group: change.id, action: change.action, box: member.box))
            }
        }
        return (names, corrections, last)
    }

    func faceReview(_ photos: [Shot], access: AnalysisAccess, flag: StopFlag = StopFlag(), gallery: [Shot] = []) throws -> FaceReview {
        let index = try SemanticIndex(directory: directory)
        var review = FaceReview(), seen = Set<String>()
        let (names, corrections, last) = try faceCorrections()
        review.lastCorrection = last
        for shot in photos.sorted(by: { $0.id < $1.id }) {
            try flag.checkpoint()
            guard let frame = annotationFrame(shot), !seen.contains(frame),
                  let result = try index.faceFrame(on: shot, access: access) else { continue }
            seen.insert(frame)
            review.coverage += 1
            review.detected += result.detections.count
            let ordered = result.detections.sorted { $0.box.lexicographicallyPrecedes($1.box) }
            try review.add(ordered, on: shot, frame: frame, people: people(on: shot),
                           corrections: corrections[frame] ?? [])
        }
        review.groups += review.manual.map { key, members in
            FaceGroup(anchor: members[0], members: members, name: names[key])
        }.sorted { $0.id < $1.id }
        for face in review.confirmed {
            if try index.isFaceSample(face) { review.samples.append(face) }
        }
        // Revalidate only sample sources outside the scope. Never import their groups or claims.
        if !gallery.isEmpty {
            let sources = try index.faceSampleSources(flag: flag)
            review.hasStoredSamples = !sources.isEmpty
            if !sources.isEmpty {
                for shot in gallery {
                    try flag.checkpoint()
                    guard let source = shot.frameVersion, sources.contains(source),
                          let frame = annotationFrame(shot), !seen.contains(frame),
                          let result = try index.faceFrame(on: shot, access: access) else { continue }
                    seen.insert(frame)
                    var reference = FaceReview()
                    try reference.add(result.detections, on: shot, frame: frame, people: people(on: shot),
                                      corrections: corrections[frame] ?? [])
                    for face in reference.confirmed {
                        if try index.isFaceSample(face) { review.samples.append(face) }
                    }
                }
            }
        }
        if !review.samples.isEmpty {
            var claims = [String: Int](), matches = [FaceCandidate]()
            for person in review.confirmed {
                claims[person.frame + person.edit!.person!.model] = 1
            }
            for member in review.groups.flatMap(\.members) where member.clear {
                try flag.checkpoint()
                if let match = review.match(member) {
                    matches.append(match)
                    claims[member.frame + match.model.uuidString, default: 0] += 1
                }
            }
            for match in matches {
                if claims[match.member.frame + match.model.uuidString] == 1 {
                    review.candidates.append(match)
                } else {
                    review.matchNotes[match.id] = "同画面多人对应同一模特"
                }
            }
        }
        return review
    }

    func reviewPerson(for item: FaceRelocation, access: AnalysisAccess) throws -> PeopleEdit {
        let current = try faceReview([item.shot], access: access)
        guard let match = current.pending.first(where: { $0.edit == item.edit && $0.reason == item.reason })
        else { throw fault("人物、画面、定位或授权已变化，请刷新后重新核对") }
        return match.edit
    }

    func confirmCandidate(_ item: FaceCandidate, access: AnalysisAccess) throws {
        let review = try faceReview([item.member.shot, item.sample.shot], access: access)
        guard review.candidates.contains(where: {
            $0.model == item.model && $0.id == item.id && $0.sample.sampleKey == item.sample.sampleKey &&
                $0.sample.detection == item.sample.detection
        }) else { throw fault("参考样本或候选已变化，请刷新") }
        try confirmFace(item.member, model: item.model, access: access)
    }

    @discardableResult
    func confirmFace(_ face: FaceMember, model: UUID, access: AnalysisAccess) throws -> PeopleEdit {
        let current = try faceReview([face.shot], access: access)
        guard current.groups.contains(where: {
            $0.anchor.frame == face.frame && $0.anchor.detection == face.detection && $0.anchor.edit == face.edit
        }) else { throw fault("人物、画面或授权已变化，请重新核对") }
        var person = face.edit?.person ?? Occurrence(frame: face.frame, box: face.detection.box, role: .primary)
        person.model = model.uuidString
        return try savePerson(person, on: face.shot, replacing: face.edit)
    }
}

enum FaceAction: Codable {
    case split, merge, rename(String), ignore, reject(UUID)

    var title: String {
        switch self {
        case .split: return "拆分"
        case .merge: return "合并"
        case let .rename(name): return "改名为 " + name
        case .ignore: return "忽略"
        case .reject: return "否决模特候选"
        }
    }
}

// A correction records the user's decision on specific regions of a particular
// frame. No image, embedding or path is copied out of the disposable index.
private struct FaceCorrection: Codable {
    let id: UUID
    let action: FaceAction
    struct Member: Codable {
        let frame: String
        let box: [Double]
    }
    let members: [Member]
}

struct FaceRegion {
    let group: UUID
    let action: FaceAction
    let box: [Double]

    func contains(_ face: FaceDetection) -> Bool {
        guard let region = NormalizedBox(box), let detected = NormalizedBox(face.box) else { return false }
        return region.intersection(detected) >= 0.75 * max(region.area, detected.area)
    }
}

extension Ratings {
    func correctFaces(_ members: [FaceMember], action: FaceAction, access: AnalysisAccess) throws {
        let review = try faceReview(members.map(\.shot), access: access)
        let current = review.groups.flatMap(\.members)
        guard !members.isEmpty, members.allSatisfy({ face in
            current.contains { $0.frame == face.frame && $0.detection == face.detection && $0.edit == face.edit }
        }) else { throw fault("人物、画面或授权已变化，请重新核对") }
        if case let .rename(name) = action {
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 80 else {
                throw fault("请填写 80 字以内的组名")
            }
        }
        if case .merge = action, Set(members.map(\.frame)).count != members.count {
            throw fault("同一画面的人脸不能合为一组")
        }
        let change = FaceCorrection(id: UUID(), action: action, members: members.map {
            .init(frame: $0.frame, box: $0.detection.box)
        })
        let json = String(decoding: try JSONEncoder().encode(change), as: UTF8.self)
        try peopleSQL("INSERT INTO face_correction(payload) VALUES (?)", [json])
    }

    func undoFaceCorrection() throws {
        try peopleSQL("DELETE FROM face_correction WHERE seq=(SELECT max(seq) FROM face_correction)")
    }
}

extension Ratings {
    func setFaceSample(_ face: FaceMember, enabled: Bool, access: AnalysisAccess) throws {
        let review = try faceReview([face.shot], access: access)
        guard review.confirmed.contains(where: {
            $0.frame == face.frame && $0.detection == face.detection && $0.edit == face.edit
        }) else { throw fault("请先核对并确认此人的模特档案") }
        try SemanticIndex(directory: directory).setFaceSample(face, enabled: enabled, access: access)
    }
}

extension FaceReview {
    fileprivate mutating func match(_ face: FaceMember) -> FaceCandidate? {
        var best = [UUID: FaceCandidate]()
        for sample in samples where sample.frame != face.frame {
            guard let model = UUID(uuidString: sample.edit?.person?.model ?? "") else { continue }
            let score = face.detection.similarity(sample.detection)
            if score > (best[model]?.score ?? -1) {
                best[model] = FaceCandidate(member: face, sample: sample, model: model, score: score)
            }
        }
        let matches = best.values.sorted { $0.score > $1.score }
        guard let first = matches.first else {
            matchNotes[face.id] = "没有其他画面的可比样本"
            return nil
        }
        if rejected[face.id]?.contains(first.model) == true {
            matchNotes[face.id] = "已否决"
            return nil
        }
        guard FaceDetection.accepts(first.score, runnerUp: matches.dropFirst().first?.score) else {
            matchNotes[face.id] = first.score < FaceDetection.minCosine
                ? String(format: "样本相似度不足 · %.3f", first.score) : "不同模特分差不足 0.08"
            return nil
        }
        return first
    }
}

extension FaceReview {
    var guidance: String {
        if coverage == 0 { return "待检测或原片无法核验 · 请连接原片后启动检测" }
        if detected == 0 { return "已核验画面未检出人脸 · 侧脸或遮挡可在原图手动画框" }
        if !candidates.isEmpty { return "匹配候选 \(candidates.count) 人次 · 请逐人核对参考照" }
        if !pending.isEmpty { return "人物框需复核 · 请查看「定位待核」" }
        if groups.isEmpty && confirmed.isEmpty { return "仅检出背景或已忽略的人脸" }
        if !groups.isEmpty && !groups.contains(where: { $0.members.contains(where: { $0.clear }) }) {
            return "未知人脸缺少双眼定位或检测分低于 0.90 · 请人工复核"
        }
        if samples.isEmpty {
            if hasStoredSamples { return "样本未载入、定位已变化或无法核验 · 请载入原片，重新检测并核对样本" }
            if groups.isEmpty && !confirmed.contains(where: { $0.clear }) {
                return "已确认人脸未达到采样条件 · 请另选清晰正脸"
            }
            return "无可比样本 · 确认模特后，在「已确认」添加清晰真人样本"
        }
        if groups.isEmpty { return "没有待匹配的未知人脸" }
        return "无合格匹配 · 在「人脸组」逐人查看原因"
    }
}
