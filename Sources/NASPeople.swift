#if LUMA2
import Foundation

// The paired Mac uses the server's current face directory. Neither descriptors
// nor local paths cross this boundary. Each instance owns one inventory grant.
final class NASPeople: PeopleDirectory {
    private let library: PeopleLibrary
    private let device: LibraryDevice
    private let store: SharedLibrary
    private let token, cursor: String
    private(set) var liveReferences = false
    let previewAccess: AnalysisAccess
    var portraitSource: PeoplePortraits.Remote {
        PeoplePortraits.Remote(device: device, token: token, inventory: cursor)
    }

    init(library: PeopleLibrary, device: LibraryDevice, flag: StopFlag, refresh: Bool = true) throws {
        try flag.checkpoint()
        let store = try SharedLibrary(library.url, inventory: library.checkpoint == nil ? .results : .shared)
        if let service = try store.checkpoint()?.ratingService, service != device.serviceID { throw DeviceFailure.identity }
        if let saved = try store.protection(), saved.service != device.serviceID { throw DeviceFailure.identity }
        if let checkpoint = library.checkpoint {
            guard checkpoint.root == library.root, checkpoint.ratingService == device.serviceID, checkpoint.revoked != true,
                  checkpoint.complete, checkpoint.protected == true else { throw SharedResultFailure.inventory }
        } else if refresh {
            // Only the explicit NAS refresh can sync the results-only inventory.
            // Never enumerate the mount, enable shared browsing or exchange ratings.
            _ = try store.resultInventory(device, root: library.root, flag: flag, locations: []) { _ in }
        }
        guard let state = try store.checkpoint(), state.revoked != true, state.root == library.root, state.ratingService == device.serviceID,
              state.complete, state.protected == true, !state.cursor.isEmpty,
              library.checkpoint.map({ $0.cursor == state.cursor }) ?? true,
              let saved = try store.protection(), saved.root == library.root, saved.service == device.serviceID,
              !saved.pending, saved.quarantineToken == nil, let token = saved.page?.token, !token.isEmpty
        else { throw PeopleDirectoryError.changed }
        if library.checkpoint != nil || !refresh {
            guard library.access.token == token else { throw PeopleDirectoryError.changed }
        }
        var access = saved.access(local: library.exclusions.union(library.access.folders), device: device as? MacDevice)
        access.browseOnly = library.access.browseOnly
        for item in SharedRemoval.local(directory: library.url.deletingLastPathComponent(), root: library.root)
            where !saved.localHistory.contains(item.key) {
            access.browseOnly.insert(library.root + "/" + item.location)
        }
        self.library = library
        self.device = device
        self.store = store
        self.token = token
        cursor = state.cursor
        previewAccess = access
        try check(flag)
    }

    func usesInventory(_ checkpoint: LibraryCheckpoint?) -> Bool {
        checkpoint?.cursor == library.checkpoint?.cursor
    }

    private func check(_ flag: StopFlag) throws {
        try flag.checkpoint()
        guard let state = try store.checkpoint(), state.revoked != true, state.complete, state.cursor == cursor, state.protected == true,
              state.root == library.root, state.ratingService == device.serviceID,
              let policy = try store.protection(), policy.service == device.serviceID, policy.root == library.root,
              !policy.pending, policy.quarantineToken == nil, policy.page?.token == token,
              Set(LibrarySettings().aiExclusions) == library.exclusions else { throw PeopleDirectoryError.changed }
    }

    fileprivate struct Member: Decodable, Equatable {
        let id, frame, revision: String
        let candidate: UUID?
        let box: [Double]

        func validate() throws {
            let parts = frame.components(separatedBy: ".")
            guard !id.isEmpty, let value = Int(revision), value > 0, String(value) == revision,
                  parts.count <= 2, parts.allSatisfy({ Data(base64Encoded: $0)?.count == 32 }),
                  NormalizedBox(box) != nil else { throw SharedResultFailure.incompatible }
        }
    }

    fileprivate struct Group: Decodable, Equatable {
        let id, name: String
        let count: Int
        let cover: Member
        let sharedFrames: Set<String>?
        let membership: String?
        let profile: UUID?
    }

    private struct Groups: Decodable {
        let version: String
        let total: Int
        let groups: [Group]
    }

    // Owned by the browser, accessed only on PeopleCache.queue. Retain
    // response metadata, never a device, grant, path or authorized Shot.
    final class Wall {
        fileprivate var service = ""
        fileprivate var version = ""
        fileprivate var total = 0
        fileprivate var rows = [Group]()
    }

    private func request<T: Decodable>(_ fields: [String: Any], version: String?, flag: StopFlag, writing: Bool = false) throws -> T {
        var payload = fields
        payload["token"] = token
        payload["inventory"] = cursor
        payload["version"] = version
        try check(flag)
        let response: [String: Any]
        do { response = try device.call("faces.groups", payload) }
        catch DeviceFailure.unauthorized { throw PeopleDirectoryError.changed }
        try check(flag)
        switch response["state"] as? String {
        case "inventory": throw PeopleDirectoryError.inventory
        case "stale" where version != nil: throw PeopleDirectoryError.stale
        case "changed", "stale": throw PeopleDirectoryError.changed
        case "invalid" where ["merge", "move"].contains(fields["action"] as? String ?? ""):
            if let reason = response["reason"] as? String, let conflict = PeopleConflict(rawValue: reason) { throw conflict }
            throw PeopleDirectoryError.conflict
        case "invalid": throw fault("人物分组操作无效，请检查选择和组名。")
        case "unavailable": throw fault("NAS 人物分组尚不可用。")
        default: try SharedResultFailure.requireOK(response)
        }
        guard let current = response["version"] as? String, (1...256).contains(current.utf8.count),
              writing ? version != current : (version == nil || version == current) else { throw PeopleDirectoryError.changed }
        guard let data = try? JSONSerialization.data(withJSONObject: response),
              let result = try? JSONDecoder().decode(T.self, from: data) else { throw SharedResultFailure.incompatible }
        if response["liveReferences"] as? Bool == true { liveReferences = true }
        return result
    }

    // Index only the in-memory gallery. A receipt is usable only when its
    // recorded stamps still match the exact primary and paired JPEG.
    private var indexes: [String: [Int]]?

    private func resolve(_ frames: Set<String>, flag: StopFlag) throws -> (covers: [String: Shot], ids: Set<String>) {
        guard !frames.isEmpty else { return ([:], []) }
        if indexes == nil {
            var lookup = [String: [Int]]()
            for (index, shot) in library.photos.enumerated() {
                if index % 512 == 0 { try flag.checkpoint() }
                let receipt = library.corrections.previousCopies.frameVersion(shot)
                if let frame = shot.frameVersion ?? receipt, receipt == nil || receipt == frame {
                    lookup[frame, default: []].append(index)
                }
            }
            indexes = lookup
        }
        var covers = [String: Shot](), ids = Set<String>(), source = [Shot]()
        let trash = RecycledCopies(directory: library.url.deletingLastPathComponent())
        func resolveSource() throws {
            guard !source.isEmpty else { return }
            try flag.checkpoint()
            let catalog = try NASDispatch.Catalog(store, root: library.root, cursor: cursor, photos: source,
                                                  exclusions: library.exclusions, corrections: library.corrections)
            guard catalog.token == token, catalog.service == device.serviceID else { throw PeopleDirectoryError.changed }
            for photo in source {
                guard let known = catalog.option(photo), let frame = known.frameVersion,
                      frame == (photo.frameVersion ?? library.corrections.previousCopies.frameVersion(photo)) else { continue }
                ids.insert(photo.cacheID)
                if covers[frame] == nil { covers[frame] = known }
            }
            source.removeAll(keepingCapacity: true)
        }
        for frame in frames {
            try flag.checkpoint()
            for index in indexes?[frame] ?? [] {
                let original = library.photos[index]
                var photo = original
                if photo.frameVersion == nil, let browse = photo.browseVersion {
                    let digests = FrameDigests(stored: frame)
                    photo.evidence = PhotoEvidence(digest: digests.primary, stamp: browse.primary.stamp,
                                                   changeSeconds: browse.primary.seconds, changeNanos: browse.primary.nanos)
                    if let name = photo.jpg, let digest = digests.paired, let jpeg = browse.jpeg {
                        photo.evidence?.companions = [name: PhotoEvidence(digest: digest, stamp: jpeg.stamp,
                                                                         changeSeconds: jpeg.seconds, changeNanos: jpeg.nanos)]
                    }
                }
                guard photo.frameVersion == frame, previewAccess.allows(photo), library.access.allows(photo),
                      library.corrections.sharedDigest(photo) != nil, !trash.visible([photo]).isEmpty else { continue }
                if photo.id.hasPrefix(library.root + "/") {
                    source.append(original)
                    if source.count == 500 { try resolveSource() }
                } else if photo.sharedRevision == nil, photo.sharedDigests == nil,
                          photo.evidence?.stamp != nil, !photo.paired || photo.jpg.flatMap({ photo.evidence?.companions?[$0]?.stamp }) != nil,
                          (try? previewAccess.stamps(photo)) != nil {
                    ids.insert(original.cacheID)
                    covers[frame] = photo
                }
            }
        }
        try resolveSource()
        try check(flag)
        return (covers, ids)
    }

    // Some folders are not loaded in the gallery, especially in results-only
    // mode. Lazily index the local SQLite metadata once, without walking SMB.
    // These copies may supply a preview, never a new gallery search hit.
    private var locations: [Int: String]?

    private func previewCopies(_ members: [Member], flag: StopFlag) throws -> [String: Shot] {
        guard !members.isEmpty else { return [:] }
        if locations == nil {
            guard let snapshot = try store.snapshot(root: library.root), snapshot.state.cursor == cursor
            else { throw PeopleDirectoryError.changed }
            var byRevision = [Int: String]()
            for (i, photo) in snapshot.photos.enumerated() {
                if i % 512 == 0 { try flag.checkpoint() }
                if let revision = photo.sharedRevision, photo.id.hasPrefix(library.root + "/") {
                    byRevision[revision] = String(photo.id.dropFirst(library.root.count + 1))
                }
            }
            locations = byRevision
        }
        let paths = members.compactMap { Int($0.revision).flatMap { locations?[$0] } }
        guard let page = try store.snapshot(root: library.root, locations: paths), page.state.cursor == cursor
        else { throw PeopleDirectoryError.changed }
        let trash = RecycledCopies(directory: library.url.deletingLastPathComponent())
        var result = [String: Shot]()
        for photo in trash.visible(page.photos) {
            guard let frame = photo.frameVersion, let revision = photo.sharedRevision,
                  members.contains(where: { $0.frame == frame && $0.revision == String(revision) }),
                  previewAccess.allows(photo), library.access.allows(photo),
                  library.corrections.sharedDigest(photo) != nil else { continue }
            result[frame] = photo
        }
        try check(flag)
        return result
    }

    private var revisions: [Int: Int]?

    // Covers already carry exact inventory revisions. Do not compute frame
    // digests, consult receipts or stat local duplicates for the entire gallery.
    private func sharedCovers(_ members: [Member], flag: StopFlag) throws -> [String: Shot] {
        guard library.checkpoint != nil, !members.isEmpty else { return [:] }
        if revisions == nil {
            var index = [Int: Int]()
            index.reserveCapacity(library.photos.count)
            for i in library.photos.indices {
                if i % 1024 == 0 { try flag.checkpoint() }
                if let revision = library.photos[i].sharedRevision { index[revision] = i }
            }
            revisions = index
        }
        let photos = members.compactMap { member -> Shot? in
            guard let rev = Int(member.revision), let i = revisions?[rev] else { return nil }
            let photo = library.photos[i]
            guard photo.frameVersion == member.frame, library.access.allows(photo),
                  previewAccess.allows(photo) else { return nil }
            return photo
        }
        guard !photos.isEmpty else { return [:] }
        let catalog = try NASDispatch.Catalog(store, root: library.root, cursor: cursor, photos: photos,
                                              exclusions: library.exclusions, corrections: library.corrections)
        guard catalog.token == token, catalog.service == device.serviceID else { throw PeopleDirectoryError.changed }
        var result = [String: Shot]()
        for photo in photos {
            if let known = catalog.option(photo), let frame = known.frameVersion,
               previewAccess.allows(known), library.access.allows(known) { result[frame] = known }
        }
        try check(flag)
        return result
    }

    private func covers(_ members: [Member], flag: StopFlag) throws -> [PeopleFace] {
        for member in members { try member.validate() }
        var copies = try sharedCovers(members, flag: flag)
        let unresolved = Set(members.map(\.frame)).subtracting(copies.keys)
        copies.merge(try resolve(unresolved, flag: flag).covers) { current, _ in current }
        let missing = members.filter { copies[$0.frame] == nil }
        copies.merge(try previewCopies(missing, flag: flag)) { current, _ in current }
        return members.map { PeopleFace(id: $0.id, frame: $0.frame, box: $0.box, candidate: $0.candidate, shot: copies[$0.frame]) }
    }

    private func validatePage(_ ids: [String], total: Int, offset: Int, limit: Int) throws {
        guard total >= 0, offset >= 0, (1...80).contains(limit), ids.count == min(limit, max(0, total - offset)),
              !ids.contains(""), Set(ids).count == ids.count else { throw SharedResultFailure.incompatible }
    }

    func ignored(q: String, offset: Int, limit: Int, version: String?, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try groupPage(target: nil, ignored: true, q: q, offset: offset, limit: limit, version: version, flag: flag)
    }

    func list(q: String, offset: Int, limit: Int, version: String?, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try groupPage(target: nil, q: q, offset: offset, limit: limit, version: version, flag: flag)
    }

    func wall(_ recent: Wall, offset: Int, version: String?, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try groupPage(target: nil, q: "", offset: offset, limit: 80, version: version, flag: flag, recent: recent)
    }

    func similar(group: String, q: String, offset: Int, limit: Int, version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try groupPage(target: group, q: q, offset: offset, limit: limit, version: version, flag: flag)
    }

    func targets(from origin: String, q: String, offset: Int, limit: Int,
                 version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleGroup> {
        try groupPage(target: nil, movingFrom: origin, q: q, offset: offset, limit: limit, version: version, flag: flag)
    }

    private func groupPage(target: String?, ignored: Bool = false, movingFrom: String? = nil, q: String, offset: Int, limit: Int, version: String?,
                           flag: StopFlag, recent: Wall? = nil) throws -> PeopleDirectoryPage<PeopleGroup> {
        var fields: [String: Any] = ["action": target == nil ? "list" : "similar", "q": q, "offset": offset, "limit": limit]
        fields["group"] = target
        fields["moveFrom"] = movingFrom
        if ignored { fields["ignored"] = true }
        let page: Groups = try request(fields, version: version, flag: flag)
        try validatePage(page.groups.map(\.id), total: page.total, offset: offset, limit: limit)
        guard page.groups.allSatisfy({ $0.count > 0 && $0.id != target }) else { throw SharedResultFailure.incompatible }
        var records = page.groups
        if let recent {
            let same = recent.service == device.serviceID && recent.version == page.version && recent.total == page.total
            if offset == 0 {
                // The first page always comes from the live server. Only a
                // matching snapshot may restore the already browsed prefix.
                if same && recent.rows.starts(with: records) { records = recent.rows }
                recent.service = device.serviceID
                recent.version = page.version
                recent.total = page.total
                recent.rows = records
            } else if same && recent.rows.count == offset && offset + records.count <= 480 {
                recent.rows += records
            }
        }
        let faces = try covers(records.map(\.cover), flag: flag)
        let rows = zip(records, faces).map {
            PeopleGroup(id: $0.id, name: $0.name, count: $0.count, cover: $1, frames: $0.sharedFrames ?? [], profile: $0.profile, membership: $0.membership)
        }
        return PeopleDirectoryPage(version: page.version, total: page.total, rows: rows)
    }

    private struct Members: Decodable {
        let version: String
        let total: Int
        let group: Group
        let members: [Member]
    }

    func members(group: String, offset: Int, limit: Int, version: String, flag: StopFlag) throws -> PeopleDirectoryPage<PeopleFace> {
        let page: Members = try request(["action": "members", "group": group, "offset": offset, "limit": limit],
                                        version: version, flag: flag)
        guard page.group.id == group, page.group.count == page.total else { throw PeopleDirectoryError.changed }
        try validatePage(page.members.map(\.id), total: page.total, offset: offset, limit: limit)
        return try PeopleDirectoryPage(version: page.version, total: page.total, rows: covers(page.members, flag: flag))
    }

    private struct References: Decodable {
        struct Reference: Decodable {
            let id, name: String
            let membership: String?
        }
        let groups: [Reference]
        let version: String
    }

    // Before the first offline exchange there is no local redirect journal.
    // Ask for names and group IDs only, under the same inventory and version.
    func currentGroupIfPresent(_ prior: PeopleGroup, version: String, flag: StopFlag) throws -> PeopleGroup? {
        do { return try currentGroups([prior], version: version, flag: flag, refreshing: true).first }
        catch PeopleDirectoryError.stale {
            // A missing group and a newer generation both return stale. Only
            // treat the reference as missing if the version still holds.
            _ = try list(q: "", offset: 0, limit: 1, version: version, flag: flag)
            return nil
        }
    }

    func currentGroups(_ groups: [PeopleGroup], version: String, flag: StopFlag, refreshing: Bool) throws -> [PeopleGroup] {
        guard refreshing else { return groups }
        return try references(groups, version: version, flag: flag).groups
    }

    // Resolve only the selected IDs at submit time. The new version pins
    // both the positive and excluded pages to this one directory snapshot.
    func references(_ groups: [PeopleGroup], version: String?, flag: StopFlag) throws -> (groups: [PeopleGroup], version: String) {
        let page: References = try request(["action": "references", "groups": groups.map(\.id)],
                                           version: version, flag: flag)
        guard page.groups.count == groups.count else { throw SharedResultFailure.incompatible }
        let current = try zip(groups, page.groups).map { old, latest in
            guard UUID(uuidString: latest.id) != nil else { throw SharedResultFailure.incompatible }
            if version == nil, old.id == latest.id, old.membership != nil, old.membership == latest.membership {
                var retained = old
                retained.name = latest.name
                return retained
            }
            let placeholder = PeopleFace(id: old.cover.id, frame: "", box: [], shot: nil)
            return PeopleGroup(id: latest.id, name: latest.name, count: 0, cover: placeholder, membership: latest.membership)
        }
        return (current, page.version)
    }

    private struct Matches: Decodable {
        let total: Int
        let matches: [Member]
    }

    func search(groups: [String], mode: PeopleMode, version: String, flag: StopFlag) throws -> PeopleMatches {
        guard (1...12).contains(groups.count), Set(groups).count == groups.count else {
            throw fault("请选择 1 到 12 个不同的人物分组。")
        }
        var frames = Set<String>(), total: Int?
        repeat {
            let page: Matches = try request(["action": "search", "groups": groups, "mode": mode.rawValue,
                                             "offset": frames.count, "limit": 80], version: version, flag: flag)
            guard total == nil || total == page.total else { throw PeopleDirectoryError.changed }
            total = page.total
            guard page.total >= frames.count, page.matches.count == min(80, page.total - frames.count)
            else { throw SharedResultFailure.incompatible }
            for member in page.matches {
                try member.validate()
                guard frames.insert(member.frame).inserted else { throw PeopleDirectoryError.changed }
            }
        } while frames.count != total
        let result = try resolve(frames, flag: flag)
        return PeopleMatches(cacheIDs: result.ids, total: frames.count, represented: result.covers.count)
    }

    struct Entry: Decodable, Identifiable {
        let id, name, source, action: String
        let at: Int64?
        let review, model: String?
        let canUndo, undone: Bool

        var title: String {
            let label = ["rename":"改名", "cover":"换封面", "merge":"合并", "split":"拆分", "move":"迁移",
                         "ignore":"忽略", "restore":"恢复", "link":"关联模特", "deny":"否决",
                         "undo":"撤销", "review":"核对归属"][action] ?? "整理"
            return label + " · " + (name.isEmpty ? "未命名" : name)
        }
    }

    struct History: Decodable {
        let version: String
        let entries: [Entry]
        let more: Bool
    }

    func history(offset: Int, version: String?, flag: StopFlag) throws -> History {
        try request(["action": "history", "offset": offset], version: version, flag: flag)
    }

    func undo(_ entry: Entry, version: String, flag: StopFlag) throws {
        guard entry.canUndo else { throw PeopleDirectoryError.changed }
        let _: Updated = try request(["action": "undo", "event": entry.id], version: version, flag: flag, writing: true)
    }

    private struct Updated: Decodable {
        let version, group: String
    }

    func change(_ edit: PeopleChange, version: String, flag: StopFlag) throws -> (version: String, group: String) {
        guard let (fields, target) = try edit.command(create: { name in
            try self.check(flag)
            let db = try Ratings(self.library.url)
            let model = try db.saveProfile(ModelProfile(cn: name)).id
            try db.exchangePeople(self.device, frames: [], flag: flag)
            return model
        }) else { throw PeopleDirectoryError.changed }
        let result: Updated = try request(fields, version: version, flag: flag, writing: true)
        guard !result.group.isEmpty, target == nil || target == result.group else { throw PeopleDirectoryError.changed }
        return (result.version, result.group)
    }
}
#endif
