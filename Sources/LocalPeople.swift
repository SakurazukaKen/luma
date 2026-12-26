#if LUMA2
import Foundation
import SQLite3
import CryptoKit

// The directory is a projection of the current face index and manual records.
// Only explicit group choices are persisted. No paths, images or descriptors
// leave the existing stores, and an edit never creates a person or sample.
final class LocalPeople: PeopleDirectory {
    // Legacy IDs used the then-current detector string as a prefix. Freeze
    // this namespace so new models can reuse a decision on the same box.
    private static let identityPrefix = "SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"
    private(set) var unresolved = [String: String]()

    private struct Member {
        let face: PeopleFace
        let detection: FaceDetection
        let scope: String
        let model: UUID?
        let rejected: Set<UUID>
    }

    private struct Group {
        var members = [Member]()
        var frames = Set<String>()
        var models = Set<UUID>()
        var rejected = Set<UUID>()

        func canMerge(_ other: Group) -> Bool {
            frames.isDisjoint(with: other.frames) && models.isDisjoint(with: other.rejected) &&
            rejected.isDisjoint(with: other.models) && (models.isEmpty || other.models.isEmpty || models == other.models)
        }

        mutating func includeChecked(_ member: Member) throws {
            guard !frames.contains(member.face.frame) else { throw PeopleConflict.frame }
            if let model = member.model, !models.isEmpty && !models.contains(model) { throw PeopleConflict.models }
            guard include(member) else { throw PeopleConflict.denied }
        }

        mutating func include(_ member: Member) -> Bool {
            guard !frames.contains(member.face.frame), models.isDisjoint(with: member.rejected) else { return false }
            if let model = member.model {
                guard !rejected.contains(model), models.isEmpty || models.contains(model) else { return false }
                models.insert(model)
            }
            frames.insert(member.face.frame)
            rejected.formUnion(member.rejected)
            members.append(member)
            return true
        }
    }

    private struct Choices: Codable {
        var exchange: FaceExchange?
        var aliases: [String: Set<String>]?
        var redirects: [String: String]?
        var denied: [String: Set<String>]?
        var ignoredGroups: Set<String>?
        var ignoredMembers: Set<String>?
        // Only opaque location keys survive erasure of the face index.
        var placements: [String: Set<String>]?
        var profiles: [String: UUID]?

        mutating func remember(scope: String, box: [Double]) {
            if placements == nil { placements = [:] }
            placements?[hashName(scope), default: []].insert(hashName(String(describing: box)))
        }

        mutating func link(_ group: String, to profile: UUID?) {
            if profiles == nil { profiles = [:] }
            profiles?[group] = profile
        }

        mutating func visibility(group: String, members: [String]?, ignored: Bool) {
            if let members {
                if ignored {
                    if ignoredMembers == nil { ignoredMembers = [] }
                    ignoredMembers?.formUnion(members)
                } else { ignoredMembers?.subtract(members) }
            } else if ignored {
                if ignoredGroups == nil { ignoredGroups = [] }
                ignoredGroups?.insert(group)
            } else { ignoredGroups?.remove(group) }
        }

        mutating func deny(_ a: String, _ b: String) {
            if denied == nil { denied = [:] }
            denied?[a, default: []].insert(b)
            denied?[b, default: []].insert(a)
        }

        mutating func absorb(_ old: String, into target: String) {
            guard old != target else { return }
            if ignoredGroups?.remove(old) != nil { ignoredGroups?.insert(target) }
            if aliases == nil { aliases = [:] }
            if redirects == nil { redirects = [:] }
            var names = aliases?[old] ?? []
            names.formUnion(exchange?.aliases[old] ?? [])
            if let name = self.names[old], !name.isEmpty { names.insert(name) }
            aliases?[target, default: []].formUnion(names)
            for (id, value) in redirects ?? [:] where value == old { redirects?[id] = target }
            redirects?[old] = target
            for other in denied?[old] ?? [] {
                denied?[other]?.remove(old)
                deny(target, other)
            }
            denied?[old] = nil
        }
        var groups = [String: String]()
        var covers = [String: String]()
        var names = [String: String]()
        var mergedSeeds: Set<String>? // Member keys only, rechecked against present membership.
        var seeds: [String: String]? // Opaque member IDs only. Older choices have no explicit seed.
    }

    // Reuse only explicit face decisions in photo sets. An automatic NAS
    // group, its name or cover is never a confirmed model identity.
    static func photoSetReview(in db: Ratings, access: AnalysisAccess) throws
        -> (_ annotation: String, _ source: String, _ payload: Data?) -> PhotoSetSuggestions.FaceChoices? {
        guard sqlite3_table_column_metadata(db.db, "main", "local_people", nil, nil, nil, nil, nil, nil) == SQLITE_OK,
              let saved = try db.payloads(Choices.self, "SELECT payload FROM local_people").first
        else { return { _, _, _ in .init() } }
        return { annotation, source, payload in
            if let journal = saved.exchange, journal.received.contains(source),
               journal.service != access.shared?.service || journal.review.contains(source) ||
                journal.decisionReview?.contains(source) == true { return nil }
            var choices = PhotoSetSuggestions.FaceChoices()
            guard let pinned = saved.placements?[hashName(annotation + "|" + source)] else { return choices }
            guard let payload, let frame = try? JSONDecoder().decode(FaceFrame.self, from: payload),
                  frame.source == source, frame.model == FaceDetection.version,
                  FaceDetection.validFrame(frame.detections) else { return nil }
            let located = frame.detections.filter { pinned.contains(hashName(String(describing: $0.box))) }
            guard located.count == pinned.count, Set(located.map(\.box)).count == pinned.count else { return nil }
            for face in located {
                let member = hashName(identityPrefix + hashName(annotation + String(describing: face.box)) + source)
                guard let group = saved.groups[member], saved.exchange?.corrections[member]?.isEmpty != false else { return nil }
                if saved.ignoredMembers?.contains(member) == true || saved.ignoredGroups?.contains(group) == true {
                    choices.ignored.insert(face.box)
                } else {
                    choices.group = group
                }
            }
            // A single explicit placement cannot label another face.
            if choices.group != nil, frame.detections.count - choices.ignored.count != 1 { return nil }
            return choices
        }
    }

    private let library: PeopleLibrary
    private let db: Ratings
    private let index: SemanticIndex
    private var choices = Choices()
    private let validation = FrameValidation()
    private var copies = [String: [Shot]]()
    private var galleryIDs = [String: String]()
    private var groups = [String: Group]()
    private var order = [String]()
    private var epoch = ""
    private var scope = ""
    private var version: String { hashName(epoch + scope) }

    init(library: PeopleLibrary, flag: StopFlag) throws {
        try flag.checkpoint()
        self.library = library
        db = try Ratings(library.url)
        index = try SemanticIndex(directory: db.directory)
        try attachIndex()
        epoch = try currentEpoch()
        choices = try db.payloads(Choices.self, "SELECT payload FROM local_people").first ?? Choices()
        try load(flag)
        try check(nil, flag)
    }

    // Keep a face-specific revision. Unrelated ratings, Gemma and pose
    // writes must not invalidate a user's selection as indexing continues.
    // BEGIN IMMEDIATE also fences changes to the attached index during edits.
    private func attachIndex() throws {
        let path = db.directory.appendingPathComponent(SemanticIndex.namespace + ".sqlite").path
        try db.peopleSQL("ATTACH DATABASE ? AS features", [path])
        try db.peopleSQL("CREATE TABLE IF NOT EXISTS local_people(id INTEGER PRIMARY KEY, payload TEXT NOT NULL)")
        for (schema, tables) in [("main", ["local_people", "face_correction", "people_event", "photo_correction"]),
                                 ("features", ["face_frame"])] {
            try db.peopleSQL("CREATE TABLE IF NOT EXISTS \(schema).people_epoch(id INTEGER PRIMARY KEY, revision INTEGER NOT NULL)")
            try db.peopleSQL("INSERT OR IGNORE INTO \(schema).people_epoch VALUES (1,0)")
            for table in tables {
                // An empty, never-scanned library has no identity tables yet.
                if table == "photo_correction", sqlite3_table_column_metadata(db.db, "main", table, nil, nil, nil, nil, nil, nil) != SQLITE_OK { continue }
                for operation in ["insert", "update", "delete"] {
                    try db.peopleSQL("""
                        CREATE TRIGGER IF NOT EXISTS \(schema).people_watch_\(table)_\(operation)
                        AFTER \(operation) ON \(table) BEGIN UPDATE people_epoch SET revision=revision+1; END
                        """)
                }
            }
        }
    }

    private func currentEpoch() throws -> String {
        guard Set(LibrarySettings().aiExclusions) == library.exclusions,
              library.exclusions.isSubset(of: library.access.folders),
              try index.policyToken() == library.access.token else { throw PeopleDirectoryError.changed }
        let shared = try SharedLibrary(library.url)
        if let saved = try shared.protection() {
            let actual = saved.access(local: library.exclusions, currentRoot: library.root)
            guard actual.token == library.access.token, actual.shared == library.access.shared,
                  actual.folders == library.access.folders, actual.deleted == library.access.deleted
            else { throw PeopleDirectoryError.changed }
        } else {
            let state = try shared.checkpoint()
            guard library.access.shared == nil, state?.protected != true,
                  state.map({ $0.folders($0.aiExcluded).isSubset(of: library.access.folders) }) != false
            else { throw PeopleDirectoryError.changed }
        }
        let values = try db.payloads(Int64.self, """
            SELECT revision FROM main.people_epoch UNION ALL SELECT revision FROM features.people_epoch
            UNION ALL SELECT generation FROM features.pose_epoch
            """)
        return values.map(String.init).joined(separator: ".")
    }

    private func check(_ expected: String?, _ flag: StopFlag) throws {
        try flag.checkpoint()
        guard expected == nil || expected == version, try currentEpoch() == epoch else { throw PeopleDirectoryError.changed }
    }

    // Only stamped copies can participate in a local scan. A shared inventory
    // digest, stale browse hint or matching filename is not evidence of bytes.
    private func available(_ shot: Shot, flag: StopFlag? = nil) -> Bool {
        if let revision = shot.sharedRevision {
            guard let frame = shot.frameVersion, let exchange = choices.exchange,
                  let state = library.checkpoint, state.complete, state.protected == true, state.revoked != true,
                  state.root == library.root, state.ratingService == exchange.service,
                  library.access.shared?.service == exchange.service, library.access.allows(shot),
                  library.corrections.sharedDigest(shot) != nil, shot.sharedDigests != nil,
                  shot.id.hasPrefix(library.root + "/"), revision > 0 else { return false }
            return exchange.received.contains(frame)
        }
        guard shot.unidentified != true, shot.sharedDigests == nil, shot.sharedRevision == nil,
              library.access.allows(shot), let proof = shot.evidence, proof.stamp != nil,
              !shot.paired || shot.jpg.flatMap({ proof.companions?[$0]?.stamp }) != nil else { return false }
        if let shared = library.access.shared,
           shot.folder.caseInsensitiveCompare(shared.root) == .orderedSame ||
            shot.folder.range(of: shared.root + "/", options: [.anchored, .caseInsensitive]) != nil { return false }
        return (try? validation.check(shot, access: library.access, flag: flag)) != nil
    }

    private func load(_ flag: StopFlag) throws {
        let sources = try index.faceSources(flag: flag)
        let trash = RecycledCopies(directory: db.directory)
        var frames = [String: String]()
        for original in trash.visible(library.photos) {
            try flag.checkpoint()
            guard library.access.allows(original) else { continue }
            var shot = original
            // A background scan can have recorded proof after the gallery was
            // loaded. Promote only a matching stamped listing, never a hint.
            if original.evidence == nil, let listing = original.browseVersion,
               let proof = db.identities.cached[original.id], proof.stamp == listing.primary.stamp,
               sources.contains(proof.digest) || original.paired {
                guard !original.paired || original.jpg.flatMap({ proof.companions?[$0]?.stamp }) == listing.jpeg?.stamp
                else { continue }
                // available() checks the live members and hashes any changed
                // attributes against this prior proof before using the frame.
                shot.evidence = proof
            }
            guard let frame = shot.frameVersion, sources.contains(frame), available(shot, flag: flag),
                  let annotation = library.corrections.annotationFrame(shot) else { continue }
            let key = annotation + "|" + frame
            copies[key, default: []].append(shot)
            galleryIDs[shot.cacheID] = original.cacheID
            frames[key] = annotation
        }
        let inputs = [FaceDetection.version, library.access.token ?? ""] + library.access.folders.sorted()
        scope = hashName((inputs + galleryIDs.values.sorted() + frames.keys.sorted()).joined(separator: "\0"))
        let corrections = try db.faceCorrections()
        let annotated = Set(try db.payloads(String.self,
            "SELECT DISTINCT json_quote(frame) FROM people_current WHERE frame IS NOT NULL"))
        var review = FaceReview()
        var assigned = [String: Int]()
        let merged = Set(choices.redirects?.values.map { $0 } ?? [])
        var references = [String: [(FaceMember, [FaceDetection], Bool)]]()
        var pending = [(faces: [FaceMember], fixed: [FaceDetection], occupied: Set<Int>)]()
        for key in frames.keys.sorted() {
            try flag.checkpoint()
            // The batch above already checked per-copy authorization, stamps
            // and recycle history. Avoid rereading the entire bin per result.
            guard let shot = copies[key]?.first, let frame = frames[key], let source = shot.frameVersion,
                  let detected = try db.payloads(FaceFrame.self,
                    "SELECT CAST(payload AS TEXT) FROM features.face_frame WHERE source=?", [source]).first,
                  detected.model == FaceDetection.version, detected.source == source,
                  FaceDetection.validFrame(detected.detections) else { continue }
            let counts = Dictionary(grouping: detected.detections, by: \.box)
            var faces = detected.detections.filter { counts[$0.box]?.count == 1 }
                .sorted { $0.box.lexicographicallyPrecedes($1.box) }
            // When any manual location disappeared, retain only the unique
            // exact matches on this rendering. Similarity cannot disambiguate
            // a replacement box or reintroduce an ignored person as a new face.
            if let pinned = choices.placements?[hashName(key)],
               !pinned.isSubset(of: faces.map({ hashName(String(describing: $0.box)) })) {
                unresolved[source] = hashName(String(describing: pinned.sorted()) + String(describing: faces.map(\.box)))
                faces.removeAll { !pinned.contains(hashName(String(describing: $0.box))) }
            }
            if let journal = choices.exchange, journal.review.contains(source), journal.received.contains(source) {
                faces.removeAll { face in
                    let id = hashName(Self.identityPrefix + hashName(frame + String(describing: face.box)) + source)
                    return journal.members[id] == nil
                }
            }
            let people = annotated.contains(frame)
                ? try db.peopleSQL("SELECT payload FROM people_current WHERE frame=? ORDER BY entity", [frame]) : []
            var regions = corrections.regions[frame] ?? []
            if let journal = choices.exchange {
                for face in faces {
                    let key = hashName(Self.identityPrefix + hashName(frame + String(describing: face.box)) + source)
                    for record in journal.corrections[key] ?? [] where !regions.contains(where: { $0.group == record.id }) {
                        // Old group operations are already represented by the stable placement.
                        switch record.action {
                        case .ignore, .reject:
                            regions.append(FaceRegion(group: record.id, action: record.action, box: face.box))
                        default: break
                        }
                    }
                }
            }
            let located = review.locate(faces, on: shot, frame: frame, people: people, corrections: regions)
            // Restore both sides of every manual split before matching any new
            // faces, including ones that sort earlier than the original seed.
            var remaining = [FaceMember](), fixed = located.fixed, occupied = Set<Int>()
            let pinned = choices.placements?[hashName(key)]
            for member in located.unknown {
                let key = hashName(Self.identityPrefix + member.id + source)
                guard let id = choices.groups[key] else {
                    remaining.append(member)
                    continue
                }
                let explicit = choices.mergedSeeds?.contains(key) == true
                if merged.contains(id), choices.ignoredGroups?.contains(id) != true,
                   choices.ignoredMembers?.contains(key) != true,
                   explicit || pinned?.contains(hashName(String(describing: member.detection.box))) == true {
                    let rivals = located.unknown.filter { $0.id != member.id }.map(\.detection) + located.fixed
                    references[id, default: []].append((member, rivals, explicit))
                }
                let index = assigned[id] ?? review.groups.count
                if assigned[id] == nil || choices.seeds?[id] == key {
                    let rivals = located.unknown.filter { $0.id != member.id }.map(\.detection) + located.fixed
                    var group = FaceGroup(anchor: member, members: [member], placement: id, anchorRivals: rivals)
                    if assigned[id] == nil {
                        review.groups.append(group)
                        assigned[id] = index
                    } else {
                        group.members += review.groups[index].members
                        review.groups[index] = group
                    }
                } else {
                    review.groups[index].members.append(member)
                }
                occupied.insert(index)
                fixed.append(member.detection)
            }
            if !remaining.isEmpty { pending.append((remaining, fixed, occupied)) }
        }
        for (id, candidates) in references {
            guard let index = assigned[id] else { continue }
            var group = review.groups[index]
            // Legacy and synchronized merges may have no individual seed keys.
            // Select distinct views from the fixed members, independently of the cover.
            for (member, rivals, _) in candidates.sorted(by: { $0.2 && !$1.2 }) where member.id != group.anchor.id {
                guard group.scores(member.detection).best < 0.90 else { continue }
                group.references.append(member.detection)
                group.anchorRivals += rivals
                if group.references.count == 24 { break }
            }
            review.groups[index] = group
        }
        for (id, index) in assigned where choices.ignoredGroups?.contains(id) != true {
            review.groups[index].refreshSamples()
        }
        for item in pending {
            try flag.checkpoint()
            review.group(item.faces, fixed: item.fixed, occupied: item.occupied)
        }

        // Prior manual placements are independent of automatic representatives.
        // Scope choices to the placement so later manual corrections take precedence.
        func add(_ candidate: FaceMember, to base: String, constraint: String = "") {
            guard let frame = candidate.shot.frameVersion else { return }
            let legacy = hashName(Self.identityPrefix + candidate.id + frame + constraint)
            let plain = hashName(Self.identityPrefix + candidate.id + frame)
            let id = choices.groups[legacy] != nil ? legacy : plain
            let face = PeopleFace(id: id, frame: frame, box: candidate.detection.box, shot: candidate.shot)
            let member = Member(face: face, detection: candidate.detection, scope: candidate.frame + "|" + frame,
                                model: candidate.edit?.person.flatMap { UUID(uuidString: $0.model) },
                                rejected: review.rejected[candidate.id] ?? [])
            let target = choices.groups[id] ?? base
            if !groups[target, default: Group()].include(member) {
                _ = groups[hashName("separate" + id), default: Group()].include(member)
            }
        }
        for candidate in review.confirmed {
            let model = candidate.edit!.person!.model
            add(candidate, to: hashName("confirmed" + model), constraint: model)
        }
        for (uuid, members) in review.manual {
            let key = hashName("manual" + uuid.uuidString)
            if choices.names[key] == nil { choices.names[key] = corrections.names[uuid] }
            for candidate in members { add(candidate, to: key, constraint: uuid.uuidString) }
        }
        for group in review.groups {
            try flag.checkpoint()
            let key = group.placement ?? hashName(Self.identityPrefix + group.id)
            for candidate in group.members { add(candidate, to: key) }
        }
        refreshOrder()
    }

    // Hidden members still constrain co-occurrences and seed future matches.
    private func visible(_ id: String, ignored: Bool = false) -> [Member] {
        guard let group = groups[id] else { return [] }
        if choices.ignoredGroups?.contains(id) == true { return ignored ? group.members : [] }
        guard let hidden = choices.ignoredMembers else { return ignored ? [] : group.members }
        return group.members.filter { hidden.contains($0.face.id) == ignored }
    }

    private func refreshOrder() {
        order = groups.keys.sorted {
            let a = groups[$0]!.members.count, b = groups[$1]!.members.count
            return a == b ? $0 < $1 : a > b
        }
    }

    private func verified(_ member: Member, _ trash: RecycledCopies) throws -> [Shot] {
        let shots = trash.visible(copies[member.scope] ?? []).filter { available($0) }
        guard !shots.isEmpty else { throw PeopleDirectoryError.changed }
        return shots
    }

    private func preview(_ member: Member, _ trash: RecycledCopies) throws -> PeopleFace {
        let face = member.face
        return try PeopleFace(id: face.id, frame: face.frame, box: face.box, shot: verified(member, trash).first)
    }

    private func page<T>(_ rows: [T], _ offset: Int, _ limit: Int) throws -> ArraySlice<T> {
        guard offset >= 0, (1...80).contains(limit) else { throw fault("人物分页范围无效") }
        return rows.dropFirst(offset).prefix(limit)
    }

    func ignored(q: String, offset: Int, limit: Int, version: String?, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try groupPage(target: nil, ignored: true, q: q, offset: offset, limit: limit, version: version, flag: flag)
    }

    func list(q: String, offset: Int, limit: Int, version: String?, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try groupPage(target: nil, q: q, offset: offset, limit: limit, version: version, flag: flag)
    }

    func similar(group: String, q: String, offset: Int, limit: Int, version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try groupPage(target: group, q: q, offset: offset, limit: limit, version: version, flag: flag)
    }

    private func groupPage(target: String?, ignored: Bool = false, q: String, offset: Int, limit: Int, version: String?,
                           flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try check(version, flag)
        let text = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty || PhotoCollection.validText(text, limit: 48) else { throw fault("请填写 48 字以内的组名") }
        var matches = text.isEmpty ? order : order.filter { id in
            choices.names[id]?.localizedCaseInsensitiveContains(text) == true ||
            choices.aliases?[id]?.contains(where: { $0.localizedCaseInsensitiveContains(text) }) == true ||
            choices.exchange?.aliases[id]?.contains(where: { $0.localizedCaseInsensitiveContains(text) }) == true
        }
        matches.removeAll { visible($0, ignored: ignored).isEmpty }
        if let target {
            guard let kept = groups[target], !visible(target).isEmpty else { throw PeopleDirectoryError.changed }
            // Use one fixed exemplar, independent of the chosen cover. Even
            // very dissimilar groups stay available for manual corrections.
            let reference = kept.members[0].detection
            var ranked = [(id: String, score: Float)]()
            for id in matches where id != target {
                try flag.checkpoint()
                guard choices.denied?[target]?.contains(id) != true, let other = groups[id], kept.canMerge(other) else { continue }
                ranked.append((id, reference.similarity(other.members[0].detection)))
            }
            ranked.sort { $0.score == $1.score ? $0.id < $1.id : $0.score > $1.score }
            matches = ranked.map(\.id)
        }
        let trash = RecycledCopies(directory: db.directory)
        let rows = try page(matches, offset, limit).map { id in
            try flag.checkpoint()
            let members = visible(id, ignored: ignored)
            let cover = choices.covers[id].flatMap { key in members.first { $0.face.id == key } } ?? members[0]
            return try PeopleGroup(id: id, name: choices.names[id] ?? "", count: members.count, cover: preview(cover, trash),
                                   frames: groups[id]!.frames, models: groups[id]!.models, rejected: groups[id]!.rejected,
                                   denied: choices.denied?[id] ?? [], profile: choices.profiles?[id],
                                   membership: membership(members))
        }
        try check(version, flag)
        return PeopleDirectoryPage(version: self.version, total: matches.count, rows: rows)
    }

    func members(group: String, offset: Int, limit: Int, version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleFace> {
        try check(version, flag)
        let people = visible(group)
        guard !people.isEmpty else { throw PeopleDirectoryError.changed }
        let trash = RecycledCopies(directory: db.directory)
        let rows = try page(people, offset, limit).map { member in
            try flag.checkpoint()
            var face = try preview(member, trash)
            if let proposed = choices.profiles?[group], member.model == nil, !member.rejected.contains(proposed) {
                face.candidate = proposed
            }
            return face
        }
        try check(version, flag)
        return PeopleDirectoryPage(version: version, total: people.count, rows: rows)
    }

    private func selected(_ ids: [String]) throws -> [Group] {
        guard (1...12).contains(ids.count), Set(ids).count == ids.count else { throw fault("请选择 1–12 个不同的人脸组") }
        return try ids.map { id in
            guard let group = groups[id] else { throw PeopleDirectoryError.changed }
            return group
        }
    }

    private func membership(_ members: [Member]) -> String {
        hashName(members.map(\.face.frame).sorted().joined(separator: ","))
    }

    func currentGroupIfPresent(_ old: PeopleGroup, version: String, flag: StopFlag) throws -> PeopleGroup? {
        try check(version, flag)
        var id = choices.redirects?[old.id] ?? old.id
        // Automatically grouped faces can acquire an earlier seed on import.
        // Only follow the original face if no manual group or redirect exists.
        if groups[id] == nil, id == old.id, !choices.groups.values.contains(id),
           let found = groups.first(where: { $0.value.members.contains { $0.face.id == old.cover.id } }) {
            id = found.key
        }
        guard groups[id] != nil else { return nil }
        let members = visible(id)
        let cover = choices.covers[id].flatMap { key in members.first { $0.face.id == key } } ?? members.first
        let face = try cover.map { try preview($0, RecycledCopies(directory: db.directory)) } ??
            PeopleFace(id: old.cover.id, frame: "", box: [], shot: nil)
        return PeopleGroup(id: id, name: choices.names[id] ?? "", count: members.count, cover: face,
                           membership: membership(members))
    }

    func search(groups ids: [String], mode: PeopleMode, version: String, flag: StopFlag) throws -> PeopleMatches {
        try check(version, flag)
        var uniqueGroups = Set<String>()
        let resolved = ids.map { choices.redirects?[$0] ?? $0 }.filter { uniqueGroups.insert($0).inserted }
        guard mode != .all || resolved.count == ids.count else { throw PeopleDirectoryError.changed }
        _ = try selected(resolved)
        let selected = resolved.map { visible($0) }
        var frames = Set(selected[0].map(\.face.frame))
        for group in selected.dropFirst() {
            if mode == .all { frames.formIntersection(group.map(\.face.frame)) }
            else { frames.formUnion(group.map(\.face.frame)) }
        }
        let trash = RecycledCopies(directory: db.directory)
        var cacheIDs = Set<String>(), seen = Set<String>()
        for group in selected {
            for member in group where frames.contains(member.face.frame) && seen.insert(member.scope).inserted {
                try flag.checkpoint()
                cacheIDs.formUnion(try verified(member, trash).compactMap { galleryIDs[$0.cacheID] })
            }
        }
        try check(version, flag)
        return PeopleMatches(cacheIDs: cacheIDs, total: frames.count, represented: frames.count)
    }

    func change(_ edit: PeopleChange, version: String, flag: StopFlag) throws -> (version: String, group: String) {
        try check(version, flag)
        var saved = choices, changes = [String: Group](), removed = [String]()
        let target: String
        var replacement: String?
        switch edit {
        case let .rename(group, raw):
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard PhotoCollection.validText(name, limit: 48) else { throw fault("请填写 1–48 字的组名") }
            target = group
            changes[group] = try selected([group])[0]
            if let previous = saved.names[group], !previous.isEmpty, previous != name {
                if saved.aliases == nil { saved.aliases = [:] }
                saved.aliases?[group, default: []].insert(previous)
            }
            saved.names[group] = name
        case let .cover(group, member):
            let current = try selected([group])[0]
            guard current.members.contains(where: { $0.face.id == member }) else { throw PeopleDirectoryError.changed }
            target = group
            changes[group] = current
            saved.covers[group] = member
        case let .split(group, members, destination):
            let current = try selected([group])[0]
            let moving = Set(members)
            guard (1...1000).contains(members.count), moving.count == members.count, moving.count < current.members.count
            else { throw fault("请在组内选择部分人脸，最多 1,000 张") }
            switch destination {
            case .new(let name):
                target = UUID().uuidString.lowercased()
                if !name.isEmpty {
                    guard PhotoCollection.validText(name, limit: 48) else { throw fault("请填写 48 字以内的组名") }
                    saved.names[target] = name
                }
            case .existing(let destination):
                target = destination
                guard destination != group, saved.denied?[group]?.contains(destination) != true else {
                    throw PeopleConflict.denied
                }
                changes[target] = try selected([destination])[0]
            }
            let movingMembers = current.members.filter { moving.contains($0.face.id) }
            guard movingMembers.count == moving.count else { throw PeopleDirectoryError.changed }
            for member in current.members {
                let id = moving.contains(member.face.id) ? target : group
                try changes[id, default: Group()].includeChecked(member)
            }
            if let cover = current.members.first(where: { $0.face.id == saved.covers[group] }) ?? current.members.first,
               moving.contains(cover.face.id) {
                if case .new = destination { saved.covers[target] = cover.face.id }
                replacement = changes[group]?.members.first?.face.id
                saved.covers[group] = replacement
            }
        case let .link(group, _):
            target = group
            changes[group] = try selected([group])[0]
        case let .visibility(group, members, ignored):
            target = group
            let current = try selected([group])[0]
            changes[group] = current
            if let members {
                guard !members.isEmpty, Set(members).isSubset(of: visible(group, ignored: !ignored).map(\.face.id))
                else { throw PeopleDirectoryError.changed }
                saved.visibility(group: group, members: members, ignored: ignored)
            } else if !ignored, saved.ignoredGroups?.contains(group) != true {
                saved.visibility(group: group, members: current.members.map(\.face.id), ignored: false)
            } else {
                saved.visibility(group: group, members: nil, ignored: ignored)
            }
        case let .deny(ids):
            guard ids.count == 2 else { throw PeopleDirectoryError.changed }
            let sources = try selected(ids)
            target = ids[0]
            changes = Dictionary(uniqueKeysWithValues: zip(ids, sources))
            saved.deny(ids[0], ids[1])
        case let .merge(ids):
            guard ids.allSatisfy({ saved.denied?[$0]?.isDisjoint(with: ids) != false }) else {
                throw PeopleConflict.denied
            }
            guard ids.count > 1 else { throw fault("请至少选择两组人脸") }
            let sources = try selected(ids)
            let profiles = Set(ids.compactMap { saved.profiles?[$0] })
            guard profiles.count <= 1 else { throw PeopleConflict.models }
            target = ids[0]
            saved.link(target, to: profiles.first)
            removed = Array(ids.dropFirst())
            var merged = sources[0]
            for source in sources.dropFirst() {
                for member in source.members {
                    try merged.includeChecked(member)
                }
            }
            // If a former cover was removed, pin the currently displayed
            // fallback before another group's earlier members can take over.
            if !sources[0].members.contains(where: { $0.face.id == saved.covers[target] }) {
                saved.covers[target] = sources[0].members.first?.face.id
            }
            if saved.mergedSeeds == nil { saved.mergedSeeds = [] }
            saved.mergedSeeds?.formUnion(sources.compactMap { $0.members.first?.face.id })
            for id in removed { saved.absorb(id, into: target) }
            changes[target] = merged
        }

        // Freeze both sides of a split, even when it moves the automatic
        // representative. A future scan may discover an earlier frame.
        let trash = RecycledCopies(directory: db.directory)
        if saved.seeds == nil { saved.seeds = [:] }
        for id in removed { saved.seeds?[id] = nil }
        for (id, group) in changes {
            saved.seeds?[id] = group.members.first?.face.id
            if saved.covers[id] == nil { saved.covers[id] = group.members.first?.face.id }
            for member in group.members {
                try flag.checkpoint()
                _ = try verified(member, trash)
                saved.groups[member.face.id] = id
                saved.remember(scope: member.scope, box: member.face.box)
            }
        }
        try db.peopleSQL("BEGIN IMMEDIATE")
        do {
            try check(version, flag)
            var outgoing = edit
            if case let .link(group, choice) = edit {
                let model: UUID
                switch choice {
                case let .existing(id):
                    guard try db.profiles().contains(where: { $0.id == id }) else { throw PeopleDirectoryError.changed }
                    model = id
                case let .new(name):
                    model = try db.saveProfile(ModelProfile(cn: name)).id
                }
                saved.link(group, to: model)
                outgoing = .link(group: group, profile: .existing(model))
            }
            try saved.exchange?.enqueue(outgoing, target: target, replacement: replacement, offset: db.identities.clockOffset)
            let json = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
            try db.peopleSQL("INSERT OR REPLACE INTO local_people VALUES (1,?)", [json])
            let updated = try currentEpoch()
            try flag.checkpoint()
            try db.peopleSQL("COMMIT")
            epoch = updated
        } catch {
            _ = try? db.peopleSQL("ROLLBACK")
            throw error
        }
        choices = saved
        for id in removed { groups[id] = nil }
        for (id, group) in changes { groups[id] = group }
        refreshOrder()
        return (self.version, target)
    }
}

extension LocalPeople {
    var paired: Bool {
        guard let exchange = choices.exchange, exchange.version != nil else { return false }
        return exchange.service == library.checkpoint?.ratingService
    }

    private func stored(_ frame: String) throws -> FaceFrame? {
        try db.payloads(FaceFrame.self,
            "SELECT CAST(payload AS TEXT) FROM features.face_frame WHERE source=?", [frame]).first
    }

    private func save(_ value: Choices) throws {
        let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        try db.peopleSQL("INSERT OR REPLACE INTO local_people VALUES (1,?)", [json])
        epoch = try currentEpoch()
        choices = value
    }

    func refreshAfterUndo(device: LibraryDevice, flag: StopFlag) throws {
        let store = try SharedLibrary(library.url)
        guard let snapshot = try store.snapshot(root: library.root),
              snapshot.state.cursor == library.checkpoint?.cursor else { throw SharedResultFailure.changed }
        _ = try exchange(device: device, snapshot: snapshot, flag: flag) {
            guard try store.checkpoint()?.cursor == snapshot.state.cursor,
                  try store.protection()?.hasLocalChanges(directory: self.db.directory) == false
            else { throw SharedResultFailure.changed }
        }
    }

    func exchange(device: LibraryDevice, snapshot: SharedSnapshot, flag: StopFlag, manualOnly: Bool = false,
                  incremental: Bool = false,
                  verify: () throws -> Void) throws -> (frames: Set<String>, review: Set<String>, change: String?) {
        var exchanged = Set<String>()
        guard let token = library.access.token else { throw SharedResultFailure.changed }
        let profile = "face/" + FaceDetection.version
        var journal = choices.exchange ?? FaceExchange(service: device.serviceID)
        let previous = journal.version
        guard journal.service == device.serviceID else { throw DeviceFailure.identity }
        let auth = ["token": token, "inventory": snapshot.state.cursor, "profile": profile]
        func call(_ operation: String, _ fields: [String: Any]) throws -> [String: Any] {
            try verify()
            try check(nil, flag)
            var input = fields.merging(auth) { _, approved in approved }
            if operation == "faces.apply" { input.removeValue(forKey: "profile") }
            let reply = try device.call(operation, input)
            try verify()
            try check(nil, flag)
            return reply
        }
        let recycle = RecycleSnapshot(db.directory)
        let trash = try recycle.current()
        var targets = [String: Shot]()
        for photo in trash.visible(snapshot.photos) {
            guard let frame = photo.frameVersion, photo.sharedRevision != nil, photo.sharedDigests != nil,
                  library.access.allows(photo), library.corrections.sharedDigest(photo) != nil else { continue }
            targets[frame] = photo
        }
        let hasEdits = !journal.pending.isEmpty
        if manualOnly && !hasEdits { return ([], journal.review, nil) }
        let legacy = try db.faceCorrections().regions
        var assignments = [String: [[String: Any]]]()
        let eligible = Set(groups.compactMap { id, group in
            group.members.contains { targets[$0.face.frame] != nil } ? id : nil
        })
        for (id, group) in groups where eligible.contains(id) {
            for member in group.members where choices.groups[member.face.id] != nil || choices.names[id] != nil {
                guard journal.members[member.face.id] == nil,
                      let photo = member.face.shot, library.corrections.sharedDigest(photo) != nil else { continue }
                var choice: [String: Any] = [
                    "box": member.face.box, "local": journal.localIDs[id] ?? hashName(id),
                    "name": choices.names[id] ?? "", "cover": choices.covers[id] == member.face.id
                ]
                if choices.ignoredGroups?.contains(id) == true { choice["groupIgnored"] = true }
                if choices.ignoredMembers?.contains(member.face.id) == true { choice["ignored"] = true }
                choice["profile"] = choices.profiles?[id]?.uuidString.lowercased()
                if let denied = choices.denied?[id]?.intersection(eligible), !denied.isEmpty {
                    choice["denied"] = denied.map { journal.localIDs[$0] ?? hashName($0) }.sorted()
                }
                assignments[member.face.frame, default: []].append(choice)
            }
        }
        // Migrate explicit group choices before accepting the server projection.
        // A Mac-only frame has no eligible target, even if its name matches.
        var sent = Set<String>()
        for candidates in copies.values where !manualOnly {
            try flag.checkpoint()
            guard let local = candidates.first(where: { $0.sharedRevision == nil }),
                  let frame = local.frameVersion, let target = targets[frame], let revision = target.sharedRevision,
                  library.corrections.sharedDigest(local) != nil, sent.insert(frame).inserted,
                  let annotation = library.corrections.annotationFrame(local),
                  let value = try stored(frame), value.model == FaceDetection.version, value.source == frame,
                  FaceDetection.validFrame(value.detections) else { continue }
            var records = [[String: Any]]()
            for correction in legacy[annotation] ?? [] {
                let matches = value.detections.filter(correction.contains)
                guard matches.count == 1 else { journal.review.insert(frame); continue }
                let key = hashName(Self.identityPrefix + hashName(annotation + String(describing: matches[0].box)) + frame)
                guard journal.corrections[key]?.contains(where: { $0.id == correction.group }) != true else { continue }
                records.append(["id":correction.group.uuidString.lowercased(), "box":matches[0].box,
                                "action":try JSONSerialization.jsonObject(with: JSONEncoder().encode(correction.action))])
            }
            guard !journal.received.contains(frame) || assignments[frame] != nil || !records.isEmpty else { continue }
            let features = FaceExchange.Features(digest: value.visual.digest, width: value.visual.width,
                                                 height: value.visual.height, detections: value.detections)
            let row: [String: Any] = ["frame":frame, "revision":String(revision), "choices":assignments[frame] ?? [],
                "corrections":records, "faces":try JSONSerialization.jsonObject(with: JSONEncoder().encode(features))]
            let digest = hashName(String(decoding: try JSONSerialization.data(withJSONObject: row,
                                                                              options: .sortedKeys), as: UTF8.self))
            guard journal.published[frame] != digest, available(local, flag: flag),
                  try recycle.current().visible([local, target]).count == 2 else { continue }
            let response = try call("faces.publish", ["row":row])
            if ["held", "stale"].contains(response["state"] as? String ?? "") { continue }
            try SharedResultFailure.requireOK(response)
            if (response["review"] as? Int ?? 0) > 0 { journal.review.insert(frame) }
            else { journal.review.remove(frame) }
            journal.published[frame] = digest
            exchanged.insert(frame)
        }
        // Apply pending decisions only after publishing any newly verified
        // corrections so a late merge cannot override a manual veto.
        for edit in journal.pending where journal.receipts?.contains(edit.id) != true {
            guard let change = try JSONSerialization.jsonObject(with: edit.fields) as? [String:Any] else {
                throw SharedResultFailure.incompatible
            }
            // Resolve redirects on the server. Rewriting an operation after a
            // lost receipt would change its durable identity on the next retry.
            var fields: [String:Any] = ["id": edit.id, "change": change]
            fields["base"] = edit.base
            fields["at"] = edit.at
            fields["offset"] = edit.offset
            if edit.at != nil { fields["sentAt"] = RatingChange.now }
            let result = try call("faces.apply", fields)
            try SharedResultFailure.requireOK(result)
            guard let id = result["group"] as? String, UUID(uuidString: id) != nil else {
                throw SharedResultFailure.incompatible
            }
            // A receipt can refer to a review, even when the group is unchanged.
            // Fetch the projection from its start before retiring this operation.
            journal.receipts = (journal.receipts ?? []).union([edit.id])
            journal.after = nil
            journal.version = nil
        }
        if manualOnly {
            var saved = choices
            saved.exchange = journal
            try db.peopleTransaction {
                try check(nil, flag)
                try save(saved)
            }
            return ([], journal.review, nil)
        }
        if incremental && !hasEdits && journal.after == nil && journal.previous == nil {
            try syncChanges(targets, journal: &journal, exchanged: &exchanged, flag: flag, call: call)
            let change = previous == journal.version && exchanged.isEmpty ? nil : journal.version
            return (exchanged, journal.review.union(journal.decisionReview ?? []).intersection(targets.keys), change)
        }
        // Each accepted page commits the cursor, decisions and descriptors
        // together. A crash can replay the last upload but never skip a page.
        if !journal.received.isSubset(of: targets.keys) { journal.version = nil; journal.after = nil }
        repeat {
            var fields = [String: Any]()
            fields["version"] = journal.version
            fields["after"] = journal.after
            let response = try call("faces.sync", fields)
            if response["state"] as? String == "stale", journal.after != nil {
                journal.after = nil
                journal.version = nil
                continue
            }
            try SharedResultFailure.requireOK(response)
            let page = try JSONDecoder().decode(FaceExchange.Page.self,
                from: JSONSerialization.data(withJSONObject: response))
            guard page.token == token, page.profile == profile, !page.version.isEmpty,
                  journal.after == nil || journal.version == page.version,
                  page.complete || !page.rows.isEmpty && page.rows.last?.frame != journal.after else {
                throw SharedResultFailure.incompatible
            }
            if !hasEdits, page.version == journal.version, journal.after == nil, page.rows.isEmpty,
               journal.head == page.head, choices.exchange?.published == journal.published { break }
            var saved = choices
            try db.peopleTransaction {
                try check(nil, flag)
                journal.stamps = nil
                if journal.after == nil, journal.version != page.version {
                    journal.previous = (journal.previous ?? []).union(journal.received)
                    journal.received = []
                }
                for row in page.rows {
                    try flag.checkpoint()
                    guard let photo = targets[row.frame] else { continue }
                    try accept(row, photo: photo, saved: &saved, journal: &journal)
                    exchanged.insert(row.frame)
                }
                journal.version = page.version
                if page.complete {
                    journal.head = page.head
                    journal.pending.removeAll()
                    journal.receipts = nil
                }
                journal.after = page.complete ? nil : page.rows.last?.frame
                if page.complete {
                    let local = Set(copies.values.flatMap { $0 }.compactMap { $0.sharedRevision == nil ? $0.frameVersion : nil })
                    for frame in (journal.previous ?? []).subtracting(journal.received).subtracting(local) {
                        try db.peopleSQL("DELETE FROM features.face_frame WHERE source=?", [frame])
                        try db.peopleSQL("DELETE FROM features.face_sample WHERE source=?", [frame])
                    }
                    journal.previous = nil
                }
                saved.exchange = journal
                try save(saved)
            }
        } while journal.after != nil || journal.version == nil
        // A complete removal can advance the directory with zero returned rows.
        let change = previous == journal.version && exchanged.isEmpty ? nil : journal.version
        return (exchanged, journal.review.union(journal.decisionReview ?? []).intersection(targets.keys), change)
    }

    // Compare a protected, version-pinned list of opaque frame fingerprints.
    // Commit each changed batch with its own stamps. A restart can recompare
    // that prefix, but may only remove absent frames after the complete list.
    private func syncChanges(_ targets: [String: Shot], journal: inout FaceExchange,
                             exchanged: inout Set<String>, flag: StopFlag,
                             call: (String, [String: Any]) throws -> [String: Any]) throws {
        let cached = Set(try db.payloads(String.self, "SELECT json_quote(source) FROM features.face_frame"))
        let baseline = journal.version
        var version: String?, after: String?, head: Int64?
        var manifest = [String: String]()
        let canSkip = journal.stamps != nil && journal.received.isSubset(of: cached) &&
            journal.received.isSubset(of: targets.keys) && journal.published == choices.exchange?.published
        repeat {
            var fields: [String: Any] = ["manifest": true]
            fields["after"] = after
            fields["version"] = after == nil ? (canSkip ? baseline : nil) : version
            let reply = try call("faces.sync", fields)
            try SharedResultFailure.requireOK(reply)
            let part = try JSONDecoder().decode(FaceExchange.Manifest.self, from: JSONSerialization.data(withJSONObject: reply))
            guard part.token == library.access.token, part.profile == "face/" + FaceDetection.version,
                  !part.version.isEmpty, version == nil || version == part.version,
                  part.complete || !part.stamps.isEmpty else { throw SharedResultFailure.incompatible }
            if part.unchanged == true {
                guard after == nil, canSkip, part.complete, part.version == baseline, part.stamps.isEmpty
                else { throw SharedResultFailure.incompatible }
                return
            }
            for pair in part.stamps {
                guard pair.count == 2, Data(base64Encoded: pair[0])?.count == 16,
                      pair[1].utf8.count == 64, pair[1].allSatisfy({ $0.isHexDigit }),
                      manifest.updateValue(pair[1], forKey: pair[0]) == nil else { throw SharedResultFailure.incompatible }
            }
            version = part.version
            head = part.head
            after = part.complete ? nil : part.stamps.last?.first
        } while after != nil
        guard let version else { throw SharedResultFailure.incompatible }
        var current = [String: String]()
        for frame in targets.keys {
            try flag.checkpoint()
            let id = Data(SHA256.hash(data: Data(frame.utf8)).prefix(16)).base64EncodedString()
            if let stamp = manifest[id] { current[frame] = stamp }
        }
        let removed = journal.received.subtracting(current.keys)
        // A complete legacy projection of this exact version is a valid baseline.
        let bootstrap = journal.stamps == nil && baseline == version
        var stamps = journal.stamps ?? [:]
        var needed = Set(current.keys.filter { frame in
            guard cached.contains(frame), journal.received.contains(frame) else { return true }
            return !bootstrap && stamps[frame] != current[frame]
        })
        while !needed.isEmpty {
            let batch = Array(needed.prefix(64))
            var known = [String: String]()
            for frame in batch where cached.contains(frame) && journal.received.contains(frame) {
                if let old = stamps[frame] { known[frame] = String(old.prefix(32)) }
            }
            let reply = try call("faces.sync", ["frames": batch, "version": version, "cached": known])
            try SharedResultFailure.requireOK(reply)
            let page = try JSONDecoder().decode(FaceExchange.Page.self, from: JSONSerialization.data(withJSONObject: reply))
            guard page.token == library.access.token, page.profile == "face/" + FaceDetection.version,
                  page.version == version, !page.rows.isEmpty else { throw SharedResultFailure.changed }
            var saved = choices
            try db.peopleTransaction {
                try check(nil, flag)
                for row in page.rows {
                    guard batch.contains(row.frame), needed.remove(row.frame) != nil,
                          let photo = targets[row.frame], let stamp = current[row.frame],
                          row.faces != nil || known[row.frame] == String(stamp.prefix(32)) else {
                        throw SharedResultFailure.incompatible
                    }
                    try accept(row, photo: photo, saved: &saved, journal: &journal)
                    stamps[row.frame] = stamp
                    exchanged.insert(row.frame)
                }
                journal.version = nil
                journal.stamps = stamps
                saved.exchange = journal
                try save(saved)
            }
        }
        var saved = choices
        try db.peopleTransaction {
            try check(nil, flag)
            if !removed.isEmpty {
                let local = Set(copies.values.flatMap { $0 }.compactMap { $0.sharedRevision == nil ? $0.frameVersion : nil })
                for frame in removed.subtracting(local) {
                    try db.peopleSQL("DELETE FROM features.face_frame WHERE source=?", [frame])
                    try db.peopleSQL("DELETE FROM features.face_sample WHERE source=?", [frame])
                }
                journal.received.subtract(removed)
            }
            journal.version = version
            journal.head = head
            journal.stamps = current.filter { journal.received.contains($0.key) }
            saved.exchange = journal
            try save(saved)
        }
    }

    private func accept(_ row: FaceExchange.Frame, photo: Shot, saved: inout Choices,
                        journal: inout FaceExchange) throws {
        if row.decisionReview == true {
            if journal.decisionReview == nil { journal.decisionReview = [] }
            journal.decisionReview?.insert(row.frame)
        } else { journal.decisionReview?.remove(row.frame) }
        let existing = try stored(row.frame)
        let input: FaceExchange.Features
        if let faces = row.faces { input = faces }
        else if let prior = existing, prior.model == FaceDetection.version, prior.source == row.frame,
                journal.stamps?[row.frame] != nil {
            input = FaceExchange.Features(digest: prior.visual.digest, width: prior.visual.width,
                                          height: prior.visual.height, detections: prior.detections)
        } else { throw SharedResultFailure.incompatible }
        if let review = row.review {
            if review > 0 { journal.review.insert(row.frame) }
            else if journal.published[row.frame] == nil { journal.review.remove(row.frame) }
        }
        guard (1...2560).contains(input.width), (1...2560).contains(input.height),
              Data(base64Encoded: input.digest)?.count == 32, FaceDetection.validFrame(input.detections),
              let annotation = library.corrections.annotationFrame(photo),
              row.members.count <= input.detections.count else { throw SharedResultFailure.incompatible }
        if let prior = existing, prior.visual.digest != input.digest {
            journal.review.insert(row.frame)
            return
        }
        let visual = existing?.visual ?? VisualVersion(source: photo.jpg == nil ? .decoded : .jpeg,
            preprocessing: "sRGB-2560-v1", digest: input.digest, orientation: 1, width: input.width, height: input.height)
        let value = FaceFrame(source: row.frame, model: FaceDetection.version, visual: visual, detections: input.detections)
        if row.faces != nil {
            let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            try db.peopleSQL("INSERT OR REPLACE INTO features.face_frame VALUES (?,CAST(? AS BLOB))", [row.frame, json])
        }
        try db.peopleSQL("INSERT OR REPLACE INTO features.origin VALUES (?,?)", [photo.id, row.frame])
        journal.received.insert(row.frame)
        for member in row.members {
            guard UUID(uuidString: member.id) != nil, UUID(uuidString: member.group) != nil,
                  input.detections.filter({ $0.box == member.box }).count == 1 else {
                journal.review.insert(row.frame)
                continue
            }
            let key = hashName(Self.identityPrefix + hashName(annotation + String(describing: member.box)) + row.frame)
            let group = member.group
            // A previously absorbed group can exist again after an undo.
            saved.redirects?[group] = nil
            saved.aliases?[group] = Set(member.aliases)
            if let old = saved.groups[key], journal.members[key] == nil, old != group {
                saved.absorb(old, into: group)
                journal.localIDs[group] = hashName(old)
                for (id, prior) in saved.groups where prior == old { saved.groups[id] = group }
            }
            for id in member.redirects ?? [] where saved.redirects?[id] != group {
                saved.absorb(id, into: group)
            }
            if let denied = member.denied {
                if saved.denied == nil { saved.denied = [:] }
                saved.denied?[group] = Set(denied)
            }
            saved.link(group, to: member.profile)
            if let hidden = member.groupIgnored { saved.visibility(group: group, members: nil, ignored: hidden) }
            if let hidden = member.ignored { saved.visibility(group: group, members: [key], ignored: hidden) }
            if member.managed == true { saved.remember(scope: annotation + "|" + row.frame, box: member.box) }
            saved.groups[key] = group
            saved.names[group] = member.name
            journal.members[key] = member.id
            journal.corrections[key] = member.corrections
            journal.aliases[group] = member.aliases
            if member.cover { saved.covers[group] = key }
            if member.previousCover { journal.previousCovers[group, default: []].insert(key) }
        }
    }
}
#endif
