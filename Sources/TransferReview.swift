import Foundation
import SQLite3

// PRAGMA data_version detects commits from other connections, including WAL
// changes. Avoid a full Lightroom scan per photo when nothing has changed.
final class ArchiveCatalog {
    private let url: URL
    private var db: OpaquePointer?
    private var version: Int64?
    private var groups = [String: CatalogGroup]()

    init(_ url: URL) throws {
        self.url = url
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw fault("无法复核 LrC 目录")
        }
    }
    deinit { sqlite3_close(db) }

    private func revision() throws -> Int64 {
        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        var moved: Int32 = 0
        guard sqlite3_file_control(db, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK, moved == 0,
              sqlite3_prepare_v2(db, "PRAGMA data_version", -1, &query, nil) == SQLITE_OK,
              sqlite3_step(query) == SQLITE_ROW else { throw fault("无法复核 LrC 目录") }
        return sqlite3_column_int64(query, 0)
    }

    #if LUMA2
    enum Reference { case registered, ambiguous }
    private var references = [String: Reference]()
    private var referenceVersion: Int64?

    // Ratings only need masters. Moves must also protect file records with
    // no unique master, including a dangling virtual copy or a missing file.
    func references(from source: Shot, to destination: Shot) throws -> (Reference?, Reference?) {
        func key(_ folder: String, _ stem: String) -> String {
            safeParentPath(folder + "/" + stem).lowercased()
        }
        let current = try revision()
        if current != referenceVersion {
            let sql = """
                SELECT r.absolutePath,d.pathFromRoot,f.idx_filename,i.id_local
                FROM AgLibraryFile f LEFT JOIN AgLibraryFolder d ON d.id_local=f.folder
                LEFT JOIN AgLibraryRootFolder r ON r.id_local=d.rootFolder
                LEFT JOIN Adobe_images i ON i.rootFile=f.id_local AND i.masterImage IS NULL
                """
            var q: OpaquePointer?
            defer { sqlite3_finalize(q) }
            guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { throw fault("无法读取 Lightroom 目录") }
            var next = [String: Reference]()
            while true {
                let step = sqlite3_step(q)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let root = sqlite3_column_text(q, 0), let relative = sqlite3_column_text(q, 1),
                      let file = sqlite3_column_text(q, 2) else { throw fault("Lightroom 目录记录不完整") }
                let base = String(cString: root), name = String(cString: file)
                guard base.hasPrefix("/"), !name.isEmpty, !name.contains("/") else { throw fault("Lightroom 路径无效") }
                let folder = dir(base).appendingPathComponent(String(cString: relative), isDirectory: true).standardizedFileURL.path
                let id = key(folder, (name as NSString).deletingPathExtension)
                next[id] = next[id] == nil && sqlite3_column_type(q, 3) == SQLITE_INTEGER ? .registered : .ambiguous
            }
            guard try current == revision() else { throw fault("Lightroom 目录正在更新") }
            references = next
            referenceVersion = current
        }
        return (references[key(source.folder, source.stem)], references[key(destination.folder, destination.stem)])
    }
    #endif

    func check(_ shot: Shot, expected: CatalogGroup?) throws {
        let current = try revision()
        if current != version {
            groups = try LocalIndex.catalogInfo(url)
            guard try current == revision() else { throw fault("LrC 目录正在更新") }
            version = current
        }
        guard groups[shot.id] == expected, expected?.hasStars != true else {
            throw fault("LrC 主照片或评分已变化，请刷新图库")
        }
    }
}

struct TransferReview {
    struct Change {
        let shot: Shot
        let previous: Int
        let stars: Int?
    }
    struct Release {
        let shot: Shot
        let retained: Shot
        let job: UUID
        let group: [Proof]
        let version: Set<UUID>
        let cursor: String?
        let catalog: URL?
        let catalogGroup: CatalogGroup?
        var stars = 0
    }
    var downloads = [Shot]()
    var imports = [Shot]()
    var changes = [Change]()
    var releases = [Release]()
    var ratedReleases = [Release]()
}

private extension TransferJob {
    // The release manifest always points from the Mac to the retained NAS
    // group. Never recycle an edit whose bytes differ from the NAS copy.
    func downloadedGroup(_ shot: Shot) throws -> [Proof] {
        let group = try verifiedMembers(shot)
        guard route == .download, group.count == shot.files.count,
              group.allSatisfy({ $0.sourceDigest == nil }) else { throw fault("本机有独立修图文件") }
        return group.map { Proof(source: $0.destination, destination: $0.source,
                                 original: $0.copy, copy: $0.original, digest: $0.digest) }
    }
}

extension Browser {
    // Review both libraries, independent of the current filter or selected day.
    func transferReview() -> TransferReview {
        var review = TransferReview()
        guard !singlePhoto else { return review }
        let managed = mac.managedPhotos
        let local = Dictionary(uniqueKeysWithValues: managed.map { ($0.id, $0) })
        let remote = Dictionary(uniqueKeysWithValues: library.map { ($0.id, $0) })
        let present = Set(mac.photos.compactMap { $0.evidence == nil ? nil : db.identity($0) })
        var downloads = Set<String>()
        for shot in library where exclusion(shot.folder) == nil && db.value(shot) > 0 {
            let id = db.identity(shot)
            if !present.contains(id), downloads.insert(id).inserted { review.downloads.append(shot) }
        }
        for shot in managed where exclusion(shot.folder) == nil && db.value(shot) > 0 {
            if mac.catalogData[shot.id]?.main(shot) == nil { review.imports.append(shot) }
        }

        var seen = Set<String>()
        for job in transfers.jobs where job.route != .card {
            let backup = job.route == .backup
            guard (backup ? job.destination : job.source) == root,
                  (backup ? job.source : job.destination) == target.path else { continue }
            for item in job.items {
                let original = item.photo
                guard let group = try? job.verifiedMembers(original),
                      let primary = group.first(where: { $0.source.lastPathComponent == original.photoName }),
                      let shot = (backup ? local : remote)[original.id],
                      let digest = shot.evidence?.digest, digest == primary.digest.base64EncodedString(),
                      exclusion(shot.folder) == nil, seen.insert(shot.id).inserted else { continue }
                let stars = db.knownStars(shot)
                if stars != item.rating {
                    review.changes.append(.init(shot: shot, previous: item.rating, stars: stars))
                }
                let folder = primary.destination.deletingLastPathComponent().path
                #if LUMA2
                if !backup, let stars, stars > 0, let state = sharedCheckpoint, state.ratingsReconciled == true,
                   let versions = db.identities.version[digest], !versions.isEmpty,
                   let copy = local[primary.destinationID], exclusion(folder) == nil,
                   folder.hasPrefix(target.path + "/"), mac.catalogData[copy.id]?.hasStars != true,
                   let reverse = try? job.downloadedGroup(shot),
                   shot.matches(reverse.map(\.savedCopy)),
                   Set(copy.files.map(copy.path)) == Set(reverse.map { $0.source.path }),
                   db.identities.corrections.sharedDigest(shot) == digest {
                    review.ratedReleases.append(.init(shot: copy, retained: shot, job: job.id, group: reverse,
                        version: versions, cursor: state.cursor, catalog: mac.catalog,
                        catalogGroup: mac.catalogData[copy.id], stars: stars))
                }
                #endif
                guard backup, stars == 0, item.rating == 0, job.catalog == mac.catalog,
                      shot.files == original.files, mac.catalogData[shot.id]?.hasStars != true,
                      shot.folder == target.path || shot.folder.hasPrefix(target.path + "/"),
                      exclusion(folder) == nil,
                      let copy = remote[primary.destinationID],
                      shot.matches(group.map(\.localSource)), copy.matches(group.map(\.savedCopy)),
                      db.identities.corrections.sharedDigest(shot) == digest,
                      db.identities.corrections.sharedDigest(copy) == digest else { continue }
                review.releases.append(.init(shot: shot, retained: copy, job: job.id, group: group,
                                             version: db.identities.version[digest] ?? [],
                                             cursor: sharedCheckpoint?.cursor, catalog: job.catalog,
                                             catalogGroup: mac.catalogData[shot.id]))
            }
        }
        return review
    }
}

extension Browser {
    // Called from the transfer worker only, after confirmation. File reads never
    // hold the UI queue. Reject a stale selection even if a rating went 0 → 5 → 0.
    func release(_ choices: [TransferReview.Release], device: LibraryDevice?, catalog: URL?,
                 in directory: URL = BinEntry.directory) throws -> Int {
        guard !choices.isEmpty, choices.allSatisfy({ $0.catalog == catalog }) else {
            throw fault("请核对 LrC 目录和归档范围")
        }
        let ratings = try catalog.map(ArchiveCatalog.init)
        let shared = try SharedLibrary(db.url)
        var count = 0
        for choice in choices {
            let s = choice.shot
            let rated = choice.stars > 0
            guard let digest = choice.retained.evidence?.digest, let first = choice.group.first else { throw fault("缺少核验记录") }
            let folder = first.destination.deletingLastPathComponent().path
            guard try dir(s.folder).resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
                throw fault("只能回收 Mac 本地文件")
            }
            func check() throws {
                let state = try shared.checkpoint()
                if rated || device != nil || choice.cursor != nil || state != nil {
                    guard let device, let state, state.complete, state.ratingsReconciled == true, state.ratingMode != .off,
                          state.cursor == choice.cursor, folder.hasPrefix(state.root + "/") else {
                        throw fault("共享评分尚未核对，请先同步")
                    }
                    let location = String(folder.dropFirst(state.root.count + 1)) + "/" + first.destinationStem.lowercased()
                    let result = try device.call("ratings.check", [
                        "cursor": state.cursor, "photo": digest, "location": location,
                        "versions": choice.version.map(\.uuidString).sorted(), "expectedStars": choice.stars
                    ])
                    guard result["current"] as? Bool == true else {
                        throw fault("共享评分或 NAS 索引已变化，请先同步")
                    }
                }
                guard try DispatchQueue.main.sync(execute: {
                    try self.db.identities.confirmRating(digest, stars: choice.stars, version: choice.version, shared: state != nil)
                    guard let job = self.transfers.jobs.first(where: { $0.id == choice.job }) else { return false }
                    let corrections = self.db.identities.corrections
                    if rated {
                        guard job.source == self.root, job.destination == self.target.path,
                              try job.downloadedGroup(choice.retained) == choice.group,
                              choice.retained.matches(choice.group.map(\.savedCopy)),
                              Set(s.files.map(s.path)) == Set(choice.group.map { $0.source.path }),
                              corrections.detached[PhotoCopy(path: s.id, digest: digest)] == nil,
                              self.db.knownStars(choice.retained) == choice.stars else { return false }
                        #if LUMA2
                        if let key = s.browseID, self.db.identities.pendingLocal[key] != nil { return false }
                        #endif
                    } else {
                        guard job.route == .backup, job.source == self.target.path, job.destination == self.root,
                              try job.verifiedMembers(s) == choice.group, corrections.sharedDigest(s) == digest,
                              self.db.unrated(s) else { return false }
                    }
                    return !self.macLoading && !self.mac.previousOnly.contains(s.id) &&
                        self.scanning == nil && self.mac.catalog == catalog &&
                        !self.catalogSync.running && self.sharedCheckpoint?.cursor == choice.cursor &&
                        self.sharedSync == nil && !self.root.isEmpty && folder.hasPrefix(self.root + "/") &&
                        !s.folder.hasPrefix(self.root + "/") && s.folder != self.root &&
                        (s.folder == self.target.path || s.folder.hasPrefix(self.target.path + "/")) &&
                        self.exclusion(s.folder) == nil && self.exclusion(folder) == nil &&
                        corrections.sharedDigest(choice.retained) == digest && (self.db.identities.version[digest] ?? []) == choice.version
                }) else { throw fault("评分、图库或排除范围已改变，请重新核对") }
                for proof in choice.group { try PinnedFile(proof.destination).check(proof.copy) }
                try ratings?.check(s, expected: choice.catalogGroup)
            }
            var entry = BinEntry(members: choice.group.map(\.localSource), retained: choice.group.map(\.savedCopy))
            if rated { entry.archivedRating = .init(digest: digest, version: choice.version) }
            // Recheck on both sides of the group rename. A concurrent edit or
            // lost connection during the move takes the same rollback path as
            // a failed rename. A failed rollback keeps the recovery manifest.
            try entry.store(in: directory, beforeMove: check, afterMove: check)
            count += 1
        }
        return count
    }
}
