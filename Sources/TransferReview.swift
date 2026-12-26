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
        // A checked pair may predate transfer history. Its live SMB stamps
        // are read on the worker after confirmation, never on the UI thread.
        let job: UUID?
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

#if LUMA2
extension TransferReview.Release {
    static func pairedNames(_ local: Shot, _ remote: Shot) -> [(String, String)]? {
        guard let evidence = local.evidence, let hashes = remote.sharedDigests,
              local.validTransferGroup, remote.validTransferGroup, !local.isVideo, !remote.isVideo,
              local.files.count == remote.files.count, hashes.count == remote.files.count,
              evidence.digest == remote.evidence?.digest else { return nil }
        var result = [(String, String)]()
        var available = Set(remote.files)
        for name in local.files {
            let item = name == local.photoName ? evidence : evidence.companions?[name]
            guard let item, item.stamp != nil, Data(base64Encoded: item.digest)?.count == 32,
                  let match = available.first(where: { ext($0) == ext(name) && hashes[$0] == item.digest })
            else { return nil }
            available.remove(match)
            result.append((name, match))
        }
        return result
    }

    func indexedProofs(stampForCopy: (URL) throws -> FileStamp = FileStamp.read) throws -> [Proof] {
        guard job == nil, stars == 0, cursor != nil, let names = Self.pairedNames(shot, retained) else {
            throw fault("两端照片组已变化，请刷新后重新勾选")
        }
        return try names.map { name, remote in
            let evidence = name == shot.photoName ? shot.evidence : shot.evidence?.companions?[name]
            guard let evidence, let stamp = evidence.stamp, let digest = Data(base64Encoded: evidence.digest) else {
                throw fault("缺少本机核验记录")
            }
            let destination = file(retained.path(remote))
            return try Proof(source: file(shot.path(name)), destination: destination,
                             original: stamp, copy: stampForCopy(destination), digest: digest)
        }
    }
}
#endif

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

struct ArchiveProgress {
    var moved = 0
    var skipped = [String]()
    var waiting = false
    var committed: BinEntry?
    var processed: Int { moved + skipped.count }
    func summary(_ total: Int) -> String {
        "已处理 \(processed)/\(total) 组 · 已回收 \(moved) · 跳过 \(skipped.count)"
    }
}

private struct ArchiveStop: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

#if LUMA2
// The sidebar's availability bit is asynchronous. Bind once to the actual
// approved mount, and check its device again across each local rename.
private final class ArchiveVolume {
    let root: String
    let service: String
    let mount: (String) -> OriginalMount?
    private var bound: Int32?
    private var mounting = false
    private let lock = NSLock()

    init(root: String, service: String, volumes: TransferVolumes) {
        self.root = root
        self.service = service
        mount = volumes.mount
    }

    func validate() throws -> Int32 {
        guard let device = try? volumeDevice(dir(root)) else { throw DeviceFailure.connection }
        if bound != device {
            guard let actual = mount(root) else { throw DeviceFailure.connection }
            guard OriginalMount.matches(actual, service: service, path: root) else {
                if case let .smb(host, _, nil) = actual, host.contains("._smb._tcp.local") {
                    throw DeviceFailure.connection
                }
                throw ArchiveStop("挂载位置与配对的 NAS 不符，已停止回收")
            }
            guard (try? volumeDevice(dir(root))) == device else { throw DeviceFailure.connection }
            bound = device
        }
        return device
    }

    func disconnected(_ error: Error) -> Bool {
        let failure = error as NSError
        let underlying = (failure.userInfo[NSUnderlyingErrorKey] as? NSError) ?? failure
        if underlying.domain == NSPOSIXErrorDomain,
           [ENOTCONN, ETIMEDOUT, ENETDOWN, ENETUNREACH, ECONNRESET, EHOSTUNREACH].contains(Int32(underlying.code)) {
            return true
        }
        guard let device = try? volumeDevice(dir(root)) else { return true }
        return bound != nil && bound != device
    }

    func reconnect(_ flag: StopFlag) {
        bound = nil
        guard lock.withLock({ if mounting { return false }; mounting = true; return true }) else { return }
        Browser.mountConfiguredShare(root, cancelled: { flag.value }) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.mounting = false }
        }
    }
}
#endif

extension Browser {
    // Each choice commits independently. The manifest is written before moving
    // and a retry may start only after the previous move has fully rolled back.
    func release(_ choices: [TransferReview.Release], device: LibraryDevice?, catalog: URL?,
                 in directory: URL = BinEntry.directory, flag: StopFlag = StopFlag(),
                 progress: (ArchiveProgress) -> Void = { _ in }) throws -> Int {
        guard !choices.isEmpty, choices.allSatisfy({ $0.catalog == catalog }) else {
            throw fault("请核对 LrC 目录和归档范围")
        }
        let ratings = try catalog.map(ArchiveCatalog.init)
        let shared = try SharedLibrary(db.url)
        var report = ArchiveProgress()
        #if LUMA2
        let slot = DispatchQueue.main.sync { self.transfers.archiveSlot }
        var parked = false
        func park() {
            guard let slot, !parked else { return }
            NASWorkload.shared.endTransfer()
            DispatchQueue.main.sync { slot.park(self) }
            parked = true
        }
        func reclaim() {
            guard let slot, parked else { return }
            let signal = DispatchSemaphore(value: 0)
            DispatchQueue.main.sync { slot.requestSlot(self, signal: signal) }
            signal.wait()
            NASWorkload.shared.startTransfer()
            parked = false
        }
        guard device != nil else { throw ArchiveSyncRequired() }
        let volume = device.map { peer in
            DispatchQueue.main.sync { ArchiveVolume(root: self.root, service: peer.serviceID, volumes: self.transfers.volumes) }
        }
        // Shared protection is replaced atomically. It can contain years of
        // deletion history. Recheck its identity every time, decode only changes.
        var lastPolicy: (FileStamp, SharedProtection)?
        func archivePolicy() throws -> SharedProtection? {
            guard let stamp = try? FileStamp.read(shared.policyURL) else { return nil }
            if let lastPolicy, lastPolicy.0 == stamp { return lastPolicy.1 }
            guard let policy = try shared.protection(), try FileStamp.read(shared.policyURL) == stamp else { return nil }
            lastPolicy = (stamp, policy)
            return policy
        }
        let verification = volume.map { mount in
            ArchiveVerification(root: mount.root, database: db.url, groups: choices.map { choice in
                choice.retained.files.map { file(choice.retained.path($0)) }
            }, peer: device)
        }
        #endif

        func move(_ choice: TransferReview.Release) throws -> BinEntry {
            let s = choice.shot
            let rated = choice.stars > 0
            #if LUMA2
            let primary = file(choice.retained.path(choice.retained.main))
            // Don't read another full RAW/JPEG pair on each timeout while
            // the SMB mount is alive but the device service is still down.
            if report.waiting, let device { _ = try device.call("status", [:]) }
            if report.waiting {
                reclaim()
                try flag.checkpoint()
                report.waiting = false
                progress(report)
            }
            guard let verification else { throw ArchiveSyncRequired() }
            try verification.requireIndex(primary)
            let group = try choice.job == nil ? choice.indexedProofs(stampForCopy: verification.serverStamp) : choice.group
            #else
            let group = choice.group
            #endif
            guard let digest = choice.retained.evidence?.digest, let first = group.first else { throw fault("缺少核验记录") }
            let folder = first.destination.deletingLastPathComponent().path
            guard try dir(s.folder).resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
                throw fault("只能回收 Mac 本地文件")
            }
            #if LUMA2
            let members = try group.map { try $0.localSource.reboundForArchive(moving: true) }
            let stableLocal = zip(group, members).allSatisfy { $0.original == $1.stamp }
            let mounted = try stableLocal ? nil : volume?.validate()
            let retained: [BinMember]
            if stableLocal {
                retained = group.map(\.savedCopy)
            } else if choice.job == nil {
                retained = try group.map { try $0.savedCopy.forFullReadback() }
            } else {
                retained = try group.map { try $0.savedCopy.reboundForArchive(moving: false) }
            }
            #else
            let members = group.map(\.localSource), retained = group.map(\.savedCopy)
            #endif
            var entry = BinEntry(members: members, retained: retained)
            if rated { entry.archivedRating = .init(digest: digest, version: choice.version) }
            #if LUMA2
            // Rebound local files still require full readback as well as
            // agreement with the current paired feature database.
            let quick = stableLocal ? verification : nil
            if !stableLocal {
                guard try verification.verify(entry, trash: false) else { throw ArchiveSyncRequired() }
            }
            #else
            let quick: ArchiveVerification? = nil
            #endif
            func check() throws {
                let indexed = quick?.indexed(entry) == true
                guard !flag.value else { throw ArchiveStop("已停止回收") }
                let state = try shared.checkpoint()
                if rated || device != nil || choice.cursor != nil || state != nil {
                    guard let device, let state, state.complete, state.ratingsReconciled == true, state.ratingMode != .off,
                          choice.cursor != nil, folder.hasPrefix(state.root + "/") else {
                        throw ArchiveStop("共享评分尚未核对，请先同步")
                    }
                    let location = String(folder.dropFirst(state.root.count + 1)) + "/" + first.destinationStem.lowercased()
                    #if LUMA2
                    guard state.ratingService == device.serviceID, state.protected == true,
                          let policy = try archivePolicy(), policy.service == device.serviceID,
                          policy.root == state.root, !policy.pending, policy.page != nil, policy.quarantineToken == nil, policy.revokedPairing == nil else {
                        throw ArchiveStop("配对或共享保护未通过核对，已停止回收")
                    }
                    guard state.root == volume?.root else { throw ArchiveStop("当前共享图库与确认时不一致") }
                    if state.cursor != choice.cursor {
                        guard state.folders(state.excluded).excludingFolder(folder) == nil else {
                            throw fault("NAS 目录已排除")
                        }
                        let snapshot = try shared.snapshot(root: state.root, locations: [location])
                        guard snapshot?.state.cursor == state.cursor, let current = snapshot?.photos.first,
                              current.id == choice.retained.id, current.matches(group.map(\.savedCopy)) else {
                            throw fault("新索引未确认当前 NAS 照片组")
                        }
                    }
                    #else
                    guard state.cursor == choice.cursor else { throw ArchiveStop("请先同步共享图库") }
                    #endif
                    let request: [String: Any] = [
                        "cursor": state.cursor, "photo": digest, "location": location.precomposedStringWithCanonicalMapping,
                        "versions": choice.version.map(\.uuidString).sorted(), "expectedStars": choice.stars
                    ]
                    let result = try device.call("ratings.check", request)
                    guard result["current"] as? Bool == true else {
                        throw fault("NAS 未确认本组的评分版本或索引")
                    }
                }
                try DispatchQueue.main.sync {
                    guard self.mac.catalog == catalog, !self.root.isEmpty, folder.hasPrefix(self.root + "/"),
                          !s.folder.hasPrefix(self.root + "/"), s.folder != self.root,
                          s.folder == self.target.path || s.folder.hasPrefix(self.target.path + "/") else {
                        throw ArchiveStop("当前图库、Mac 接收目录或 LrC 目录与确认时不一致")
                    }
                    #if LUMA2
                    if let state {
                        guard let visible = self.sharedCheckpoint, visible.root == state.root,
                              visible.ratingService == state.ratingService, visible.revoked != true,
                              visible.ratingMode != .off else { throw ArchiveStop("当前图库的共享授权不可用") }
                    } else if self.sharedCheckpoint != nil { throw ArchiveStop("请重新核对当前共享图库") }
                    #else
                    guard !self.macLoading, self.scanning == nil, !self.catalogSync.running,
                          self.sharedCheckpoint?.cursor == choice.cursor, self.sharedSync == nil else {
                        throw ArchiveStop("请等待图库刷新后重试")
                    }
                    #endif
                    guard !self.mac.previousOnly.contains(s.id) else { throw fault(LocalIndex.readOnlyNotice) }
                    guard self.exclusion(s.folder) == nil, self.exclusion(folder) == nil else {
                        throw fault("所在目录已排除")
                    }
                    try self.db.identities.confirmRating(digest, stars: choice.stars, version: choice.version, shared: state != nil)
                    let job = self.transfers.jobs.first(where: { $0.id == choice.job })
                    let corrections = self.db.identities.corrections
                    guard corrections.sharedDigest(choice.retained) == digest,
                          (self.db.identities.version[digest] ?? []) == choice.version else {
                        throw fault("本组身份或评分版本与确认时不一致")
                    }
                    #if LUMA2
                    if let key = s.browseID, self.db.identities.pendingLocal[key] != nil {
                        throw fault("本组有待同步的本机评分")
                    }
                    #endif
                    guard self.mac.catalogData[s.id]?.hasStars != true else { throw fault("LrC 已评分") }
                    if rated {
                        guard let job, job.source == self.root, job.destination == self.target.path,
                              try job.downloadedGroup(choice.retained) == choice.group,
                              choice.retained.matches(choice.group.map(\.savedCopy)),
                              Set(s.files.map(s.path)) == Set(choice.group.map { $0.source.path }),
                              corrections.detached[PhotoCopy(path: s.id, digest: digest)] == nil,
                              self.db.knownStars(choice.retained) == choice.stars else { throw fault("下载记录或评分不符") }
                    } else {
                        guard corrections.sharedDigest(s) == digest, self.db.unrated(s) else {
                            throw fault("本机照片身份不符或已有评分")
                        }
                        if let job {
                            guard job.route == .backup, job.source == self.target.path, job.destination == self.root,
                                  try job.verifiedMembers(s) == choice.group else { throw fault("上传回执不符") }
                        } else {
                            #if LUMA2
                            guard choice.job == nil, let state, state.root == self.root,
                                  self.db.knownStars(choice.retained) == 0,
                                  s.matches(group.map(\.localSource)), choice.retained.matches(group.map(\.savedCopy))
                            else { throw fault("双副本成员或未评分状态未通过核对") }
                            #else
                            throw fault("缺少上传回执")
                            #endif
                        }
                    }
                }
                #if LUMA2
                try verification.requireCurrent(entry, trash: false)
                guard try indexed || volume?.validate() == mounted else { throw DeviceFailure.connection }
                #endif
                if !indexed {
                    for member in retained { try PinnedFile(member.original).check(member.stamp) }
                }
                try ratings?.check(s, expected: choice.catalogGroup)
                guard !flag.value else { throw ArchiveStop("已停止回收") }
            }
            do { try entry.store(in: directory, verification: quick, beforeMove: check, afterMove: check) }
            catch {
                if fm.fileExists(atPath: entry.manifest(directory).path) {
                    throw ArchiveStop("回滚未完成，请在回收站核对 " + s.main)
                }
                throw error
            }
            return entry
        }

        #if LUMA2
        NASWorkload.shared.startTransfer()
        defer { reclaim(); NASWorkload.shared.endTransfer() }
        #endif
        for choice in choices {
            var delay = 1
            while true {
                #if LUMA2
                if flag.isPaused { verification?.invalidate(); park() }
                #endif
                try flag.checkpoint()
                #if LUMA2
                if !report.waiting { reclaim() }
                #endif
                do {
                    report.committed = try move(choice)
                    report.moved += 1
                } catch let stop as ArchiveStop { throw stop }
                catch let sync as ArchiveSyncRequired { throw sync }
                catch {
                    #if LUMA2
                    if let failure = error as? DeviceFailure, failure != .connection { throw failure }
                    if let volume, (error as? DeviceFailure) == .connection || volume.disconnected(error) {
                        verification?.invalidate()
                        report.waiting = true
                        progress(report)
                        park()
                        volume.reconnect(flag)
                        for _ in 0..<(delay * 10) {
                            try flag.checkpoint()
                            Thread.sleep(forTimeInterval: 0.1)
                        }
                        delay = min(30, delay * 2)
                        continue
                    }
                    #endif
                    if (error as? CocoaError)?.code == .fileWriteOutOfSpace { throw ArchiveStop("空间不足，无法保存回收记录") }
                    report.skipped.append(choice.shot.main + " · " + error.localizedDescription)
                }
                report.waiting = false
                progress(report)
                report.committed = nil
                break
            }
        }
        return report.moved
    }
}
