import Foundation
import CryptoKit

#if LUMA2
// Sample v1 is shared with deploy/backup_verify.py. Never use it as a
// transfer digest or as evidence that a backup completed.
func fileSample(_ url: URL, stamp: FileStamp) throws -> Data {
    let fd = open(safeParentPath(url.path), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard fd >= 0 else { throw fault("无法读取 · " + url.lastPathComponent) }
    defer { close(fd) }
    func check() throws {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_nlink == 1, try FileStamp(st) == stamp else { throw fault("文件已变化") }
    }
    try check()
    var hash = SHA256()
    let block: Int64 = 65536
    let short = stamp.size <= 3 * block
    let length = Int(short ? stamp.size : block)
    var bytes = Data(count: length)
    for offset in short ? [Int64(0)] : [0, stamp.size / 2, stamp.size - block] {
        let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, length, offset) }
        guard n == length else { throw fault("抽样读取不完整") }
        hash.update(data: bytes)
    }
    try check()
    return Data(hash.finalize())
}

#endif

#if LUMA2
struct ArchiveSample: Codable, Equatable {
    let stamp: FileStamp
    let changeSeconds: Int
    let changeNanos: Int
    let value: Data

    static func read(_ url: URL, stamp: FileStamp, previous: Self?) throws -> Self {
        let file = try PinnedFile(url)
        func changed() throws -> timespec {
            var info = stat()
            guard fstatat(file.fd, file.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_nlink == 1, try FileStamp(info) == stamp else { throw fault("Mac 文件已变化") }
            return info.st_ctimespec
        }
        let time = try changed()
        if let previous, previous.stamp == stamp, previous.changeSeconds == time.tv_sec,
           previous.changeNanos == time.tv_nsec { return previous }
        let value = try fileSample(url, stamp: stamp)
        let after = try changed()
        guard time.tv_sec == after.tv_sec, time.tv_nsec == after.tv_nsec,
              previous == nil || previous?.value == value else { throw fault("Mac 抽样与历史记录不符") }
        return Self(stamp: stamp, changeSeconds: time.tv_sec, changeNanos: time.tv_nsec, value: value)
    }
}
#endif

struct ArchiveSyncRequired: LocalizedError {
    var errorDescription: String? { "请连接已配对的 NAS 并完成图库和特征同步，再重试清理" }
}

// One serial worker per user confirmation. Never share live observations
// between operations, including between moving to trash and permanent purge.
final class ArchiveVerification {
    let directories = TransferDirectoryChecks()
    #if LUMA2
    let root: String
    private let database: URL
    private lazy var cache: SharedLibrary? = {
        guard let store = try? SharedLibrary(database), (try? store.prepareSamples()) != nil else { return nil }
        return store
    }()
    private let peer: LibraryDevice?
    private let groups: [[URL]]
    private var positions = [String: Int]()
    private var answers = Groups()
    private var batch: Range<Int> = 0..<0
    private var expires = ContinuousClock.now
    private var policy: (FileStamp, ProtectionPage)?
    private var verified: UUID?
    private let volumes: TransferVolumes
    private var legacy = false
    private var smbDevice: Int32?
    private var localSamples = [String: ArchiveSample]()

    init(root: String, database: URL, groups: [[URL]], peer: LibraryDevice?, volumes: TransferVolumes = TransferVolumes()) {
        self.root = root
        self.database = database
        self.groups = groups
        self.peer = peer
        self.volumes = volumes
        for (i, group) in groups.enumerated() {
            for url in group { positions[url.path] = i }
        }
    }

    func indexed(_ entry: BinEntry) -> Bool { verified == entry.id }

    func invalidate() {
        batch = 0..<0
        smbDevice = nil
        answers.removeAll()
        localSamples.removeAll()
        verified = nil
    }

    func checkMount(_ entry: BinEntry, volumes: TransferVolumes, full: Bool = false) throws {
        guard volumes.mount(entry.members[0].location(entry.id).deletingLastPathComponent().path) == .local
        else { throw fault("请连接本机回收卷") }
        if full {
            let folder = entry.retained[0].original.deletingLastPathComponent()
            guard let peer, let mount = volumes.mount(root), case .smb = mount,
                  OriginalMount.matches(mount, service: peer.serviceID, path: root),
                  try volumeDevice(folder) == volumeDevice(dir(root)) else { throw fault("请连接原 NAS 共享后重试") }
        }
    }

    private func location(_ url: URL) -> String {
        let folder = url.deletingLastPathComponent().path
        let prefix = folder == root ? "" : String(folder.dropFirst(root.count + 1)) + "/"
        return (prefix + url.deletingPathExtension().lastPathComponent.lowercased()).precomposedStringWithCanonicalMapping
    }

    // Foundation's standardizedFileURL may resolve a remote URL on disk.
    // Validate the relative components lexically, including for absent mounts.
    private func valid(_ url: URL) -> Bool {
        guard url.isFileURL, url.path.hasPrefix(root + "/"), !isRecyclePath(url.path) else { return false }
        return url.path.dropFirst(root.count + 1).split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && !$0.utf8.contains(0) }
    }

    private typealias Groups = [String: [String: [String: Any]]]

    private func lookup(_ peer: LibraryDevice, _ keys: [String], fill: Bool) throws -> Groups {
        let reply = try peer.call("archive.cached", ["locations": keys])
        guard reply["state"] as? String == "ok", let hits = reply["groups"] as? Groups,
              let missing = reply["missing"] as? [String], Set(missing).isSubset(of: Set(keys)),
              Set(missing).isDisjoint(with: hits.keys) else { throw fault("NAS 缓存查询失败") }
        // Unindexed, excluded, incomplete or offline groups are never misses.
        // Only explicitly missing features may trigger disk sampling.
        if fill && !missing.isEmpty {
            for start in stride(from: 0, to: missing.count, by: 16) {
                let chunk = Array(missing[start..<min(start + 16, missing.count)])
                _ = try peer.call("archive.samples", ["locations": chunk])
            }
            return try lookup(peer, keys, fill: false)
        }
        return hits
    }

    // The paired NAS checks its latest inventory revision and the Mac's
    // completed cursor. A mount, an old checkpoint or cached samples alone
    // never authorize cleanup. Reuse only within a short, bounded batch.
    private func fetch(_ url: URL) throws {
        guard let index = positions[url.path], valid(url) else { throw fault("无法确认 NAS 照片组路径") }
        if batch.contains(index), ContinuousClock.now < expires { return }
        invalidate()
        guard let peer, let cache, let state = try cache.checkpoint(), state.complete,
              state.root == root, state.ratingService == peer.serviceID, state.revoked != true,
              state.protected == true, !state.cursor.isEmpty else { throw ArchiveSyncRequired() }
        let stamp = try FileStamp.read(cache.policyURL)
        if policy?.0 != stamp {
            guard let saved = try cache.protection(), saved.root == root, saved.service == peer.serviceID,
                  !saved.pending, saved.revokedPairing == nil, saved.quarantineToken == nil,
                  let page = saved.page, try FileStamp.read(cache.policyURL) == stamp else {
                throw ArchiveSyncRequired()
            }
            policy = (stamp, page)
        }
        guard var request = policy?.1.stamp else { throw ArchiveSyncRequired() }
        request["checkInventory"] = state.cursor
        var range = index..<min(index + (legacy ? 16 : 128), groups.count)
        let keys = groups[range].compactMap { group -> String? in
            guard let first = group.first, group.allSatisfy(valid) else { return nil }
            return location(first)
        }
        guard !keys.isEmpty else { throw fault("无法确认 NAS 照片组路径") }
        // Legacy NAS servers can provide the persisted samples but not
        // file versions. Bind the latter through the original SMB mount.
        // A negative answer is never an excuse to try a different path.
        var hits = Groups()
        if !legacy {
            do { hits = try lookup(peer, keys, fill: true) }
            catch DeviceFailure.forbidden { legacy = true }
            catch DeviceFailure.incompatible { legacy = true }
        }
        if legacy {
            range = index..<min(index + 16, groups.count)
            guard let actual = volumes.mount(root), case .smb = actual,
                  OriginalMount.matches(actual, service: peer.serviceID, path: root)
            else { throw DeviceFailure.connection }
            smbDevice = try volumeDevice(dir(root))
            let reply = try peer.call("archive.samples", ["locations": Array(keys.prefix(range.count))])
            guard reply["state"] as? String == "ok", let groups = reply["groups"] as? Groups
            else { throw ArchiveSyncRequired() }
            hits = groups
        }
        let current = try peer.call("protection.check", request)
        guard current["current"] as? Bool == true, current["inventoryCurrent"] as? Bool == true,
              try cache.checkpoint()?.cursor == state.cursor, try FileStamp.read(cache.policyURL) == stamp
        else { throw ArchiveSyncRequired() }
        let digests = Set(hits.values.flatMap { $0.values.compactMap { $0["sha256"] as? String } })
        localSamples = try cache.samples(for: digests)
        answers = hits
        batch = range
        expires = ContinuousClock.now.advanced(by: .seconds(1))
    }

    func requireIndex(_ url: URL) throws {
        try fetch(url)
        guard answers[location(url)] != nil else {
            throw fault("NAS 离线或索引未确认整组照片 · " + url.lastPathComponent)
        }
    }

    func serverStamp(_ url: URL) throws -> FileStamp {
        if let smbDevice {
            let live = try FileStamp.read(url)
            guard live.device == smbDevice else { throw fault("NAS 共享已变化") }
            return live
        }
        let path = String(url.path.dropFirst(root.count + 1))
        guard let version = answers[location(url)]?[path]?["version"] as? [String] else {
            throw fault("NAS 缺少文件版本")
        }
        return try FileStamp(nas: version)
    }

    func verify(_ entry: BinEntry, trash: Bool, alreadyRemoved: Int = 0) throws -> Bool {
        verified = nil
        guard entry.canReviewEarly(nasRoot: root), let first = entry.retained.first,
              entry.members.allSatisfy({ !VideoArchive.formats.contains(ext($0.original.path)) })
        else { return false }
        try requireIndex(first.original)
        guard let cache, let remote = answers[location(first.original)], remote.count == entry.retained.count
        else { throw fault("NAS 未确认整组照片 · " + first.original.lastPathComponent) }
        if smbDevice != nil {
            let folder = first.original.deletingLastPathComponent()
            let stem = first.original.deletingPathExtension().lastPathComponent
            try checkMembers(in: folder, stem: stem, expected: entry.retained.map { $0.original.lastPathComponent },
                             listing: directories.listing(folder.path))
            let marker = folder.appendingPathComponent(TransferReceipt.name(stem))
            guard try TransferReceipt.read(marker)?.complete != false else { throw fault("NAS 副本尚未完成") }
        }
        var updates = [String: ArchiveSample]()
        for (i, pair) in zip(entry.members, entry.retained).enumerated() {
            let (local, copy) = pair
            let digest = local.digest.base64EncodedString()
            let path = String(copy.original.path.dropFirst(root.count + 1))
            let version = try serverStamp(copy.original)
            guard version.size == copy.stamp.size, local.stamp.size == version.size,
                  smbDevice != nil || copy.stamp.nasChange == nil || copy.stamp == version,
                  let member = remote[path], member["sha256"] as? String == digest,
                  member["size"] as? Int64 == version.size,
                  let encoded = member["sample"] as? String,
                  let other = Data(base64Encoded: encoded), other.count == 32
            else { throw fault("NAS 文件与核验记录不符") }
            if smbDevice != nil {
                guard try fileSample(copy.original, stamp: version) == other else { throw fault("SMB 副本特征不符") }
                try PinnedFile(copy.original).check(version)
            }
            // A journal may attest an already absent file. There is nothing
            // left to delete at this index. Remaining files still need proof.
            if i < alreadyRemoved { continue }
            let previous = localSamples[digest]
            let sample: ArchiveSample
            if let previous, previous.stamp == local.stamp {
                sample = previous
            } else {
                sample = try ArchiveSample.read(trash ? local.location(entry.id) : local.original,
                                                stamp: local.stamp, previous: previous)
            }
            guard sample.value == other, local.stamp.size > 3 * 65536 || sample.value == local.digest
            else { throw fault("两端抽样不符 · " + copy.original.lastPathComponent) }
            if previous != sample { updates[digest] = sample }
        }
        // Commit newly collected features before authorizing this group.
        // A cache hit neither writes SQLite nor opens an original.
        if !updates.isEmpty {
            try cache.saveSamples(updates)
            localSamples.merge(updates) { _, new in new }
        }
        verified = entry.id
        return true
    }

    func requireCurrent(_ entry: BinEntry, trash: Bool, alreadyRemoved: Int = 0) throws {
        if !indexed(entry) || ContinuousClock.now >= expires {
            guard try verify(entry, trash: trash, alreadyRemoved: alreadyRemoved),
                  ContinuousClock.now < expires else { throw ArchiveSyncRequired() }
        }
    }
    #else
    func indexed(_ entry: BinEntry) -> Bool { false }
    #endif
}
