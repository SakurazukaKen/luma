#if LUMA2
import Foundation
import SQLite3

// The directory is a projection of the current face index and manual records.
// Only explicit group choices are persisted. No paths, images or descriptors
// leave the existing stores, and an edit never creates a person or sample.
final class LocalPeople: PeopleDirectory {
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
        var groups = [String: String]()
        var covers = [String: String]()
        var names = [String: String]()
        var seeds: [String: String]? // Opaque member IDs only. Older choices have no explicit seed.
    }

    private let library: PeopleLibrary
    private let db: Ratings
    private let index: SemanticIndex
    private var choices = Choices()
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
    private func available(_ shot: Shot) -> Bool {
        guard shot.unidentified != true, shot.sharedDigests == nil, shot.sharedRevision == nil,
              library.access.allows(shot), let proof = shot.evidence, proof.stamp != nil,
              !shot.paired || shot.jpg.flatMap({ proof.companions?[$0]?.stamp }) != nil else { return false }
        if let shared = library.access.shared,
           shot.folder.caseInsensitiveCompare(shared.root) == .orderedSame ||
            shot.folder.range(of: shared.root + "/", options: [.anchored, .caseInsensitive]) != nil { return false }
        guard let live = shot.browsed(nil).browseVersion, live.primary.matches(proof),
              !shot.paired || shot.jpg.flatMap({ proof.companions?[$0] }).map({ live.jpeg?.matches($0) == true }) == true
        else { return false }
        return (try? library.access.stamps(shot)) != nil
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
                shot = original.browsed(proof)
                guard shot.browseVersion == listing, shot.evidence != nil else { continue }
            }
            guard let frame = shot.frameVersion, sources.contains(frame), available(shot),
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
            let faces = detected.detections.filter { counts[$0.box]?.count == 1 }
                .sorted { $0.box.lexicographicallyPrecedes($1.box) }
            let people = annotated.contains(frame)
                ? try db.peopleSQL("SELECT payload FROM people_current WHERE frame=? ORDER BY entity", [frame]) : []
            let located = review.locate(faces, on: shot, frame: frame, people: people, corrections: corrections.regions[frame] ?? [])
            // Restore both sides of every manual split before matching any new
            // faces, including ones that sort earlier than the original seed.
            var remaining = [FaceMember](), fixed = located.fixed, occupied = Set<Int>()
            for member in located.unknown {
                let key = hashName(FaceDetection.version + member.id + source)
                guard let id = choices.groups[key] else {
                    remaining.append(member)
                    continue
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
        for item in pending {
            try flag.checkpoint()
            review.group(item.faces, fixed: item.fixed, occupied: item.occupied)
        }

        // Prior manual placements are independent of automatic representatives.
        // Scope choices to the placement so later manual corrections take precedence.
        func add(_ candidate: FaceMember, to base: String, constraint: String = "") {
            guard let frame = candidate.shot.frameVersion else { return }
            let id = hashName(FaceDetection.version + candidate.id + frame + constraint)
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
            let key = group.placement ?? hashName(FaceDetection.version + group.id)
            for candidate in group.members { add(candidate, to: key) }
        }
        refreshOrder()
    }

    private func refreshOrder() {
        order = groups.keys.sorted {
            let a = groups[$0]!.members.count, b = groups[$1]!.members.count
            return a == b ? $0 < $1 : a > b
        }
    }

    private func verified(_ member: Member, _ trash: RecycledCopies) throws -> [Shot] {
        let shots = trash.visible(copies[member.scope] ?? []).filter(available)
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

    func list(q: String, offset: Int, limit: Int, version: String?, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try groupPage(target: nil, q: q, offset: offset, limit: limit, version: version, flag: flag)
    }

    func similar(group: String, q: String, offset: Int, limit: Int, version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try groupPage(target: group, q: q, offset: offset, limit: limit, version: version, flag: flag)
    }

    private func groupPage(target: String?, q: String, offset: Int, limit: Int, version: String?,
                           flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try check(version, flag)
        let text = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty || PhotoCollection.validText(text, limit: 48) else { throw fault("请填写 48 字以内的组名") }
        var matches = text.isEmpty ? order : order.filter { choices.names[$0]?.localizedCaseInsensitiveContains(text) == true }
        if let target {
            guard let kept = groups[target] else { throw PeopleDirectoryError.changed }
            // Use one fixed exemplar, independent of the chosen cover. Even
            // very dissimilar groups stay available for manual corrections.
            let reference = kept.members[0].detection
            var ranked = [(id: String, score: Float)]()
            for id in matches where id != target {
                try flag.checkpoint()
                guard let other = groups[id], kept.canMerge(other) else { continue }
                ranked.append((id, reference.similarity(other.members[0].detection)))
            }
            ranked.sort { $0.score == $1.score ? $0.id < $1.id : $0.score > $1.score }
            matches = ranked.map(\.id)
        }
        let trash = RecycledCopies(directory: db.directory)
        let rows = try page(matches, offset, limit).map { id in
            try flag.checkpoint()
            let members = groups[id]!.members
            let cover = choices.covers[id].flatMap { key in members.first { $0.face.id == key } } ?? members[0]
            return try PeopleGroup(id: id, name: choices.names[id] ?? "", count: members.count, cover: preview(cover, trash))
        }
        try check(version, flag)
        return PeopleDirectoryPage(version: self.version, total: matches.count, rows: rows)
    }

    func members(group: String, offset: Int, limit: Int, version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleFace> {
        try check(version, flag)
        guard let group = groups[group] else { throw PeopleDirectoryError.changed }
        let trash = RecycledCopies(directory: db.directory)
        let rows = try page(group.members, offset, limit).map { member in
            try flag.checkpoint()
            return try preview(member, trash)
        }
        try check(version, flag)
        return PeopleDirectoryPage(version: version, total: group.members.count, rows: rows)
    }

    private func selected(_ ids: [String]) throws -> [Group] {
        guard (1...12).contains(ids.count), Set(ids).count == ids.count else { throw fault("请选择 1–12 个不同的人脸组") }
        return try ids.map { id in
            guard let group = groups[id] else { throw PeopleDirectoryError.changed }
            return group
        }
    }

    func search(groups ids: [String], mode: PeopleMode, version: String, flag: StopFlag) throws -> PeopleMatches {
        try check(version, flag)
        let selected = try selected(ids)
        var frames = selected[0].frames
        for group in selected.dropFirst() {
            if mode == .all { frames.formIntersection(group.frames) } else { frames.formUnion(group.frames) }
        }
        let trash = RecycledCopies(directory: db.directory)
        var cacheIDs = Set<String>(), seen = Set<String>()
        for group in selected {
            for member in group.members where frames.contains(member.face.frame) && seen.insert(member.scope).inserted {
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
        switch edit {
        case let .rename(group, raw):
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard PhotoCollection.validText(name, limit: 48) else { throw fault("请填写 1–48 字的组名") }
            target = group
            changes[group] = try selected([group])[0]
            saved.names[group] = name
        case let .cover(group, member):
            let current = try selected([group])[0]
            guard current.members.contains(where: { $0.face.id == member }) else { throw PeopleDirectoryError.changed }
            target = group
            changes[group] = current
            saved.covers[group] = member
        case let .split(group, members):
            let current = try selected([group])[0]
            let moving = Set(members)
            guard (1...1000).contains(members.count), moving.count == members.count, moving.count < current.members.count
            else { throw fault("请在组内选择部分人脸，最多 1,000 张") }
            target = UUID().uuidString
            for member in current.members {
                let id = moving.contains(member.face.id) ? target : group
                _ = changes[id, default: Group()].include(member)
            }
            guard changes[target]?.members.count == moving.count else { throw PeopleDirectoryError.changed }
            if let cover = saved.covers[group], moving.contains(cover) {
                saved.covers[target] = cover
                saved.covers[group] = nil
            }
        case let .merge(ids):
            guard ids.count > 1 else { throw fault("请至少选择两组人脸") }
            let sources = try selected(ids)
            target = ids[0]
            removed = Array(ids.dropFirst())
            var merged = sources[0]
            for source in sources.dropFirst() {
                for member in source.members {
                    guard merged.include(member) else { throw PeopleDirectoryError.conflict }
                }
            }
            // If a former cover was removed, pin the currently displayed
            // fallback before another group's earlier members can take over.
            if !sources[0].members.contains(where: { $0.face.id == saved.covers[target] }) {
                saved.covers[target] = sources[0].members.first?.face.id
            }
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
            }
        }
        let json = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        try db.peopleSQL("BEGIN IMMEDIATE")
        do {
            try check(version, flag)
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
#endif
