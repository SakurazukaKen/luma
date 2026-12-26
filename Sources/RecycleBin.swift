import Foundation
import Darwin

func safeParentPath(_ path: String) -> String {
    path.hasPrefix("/var/folders/") || path.hasPrefix("/tmp/") ? "/private" + path : path
}

// Pin the containing directory. Neither an ancestor link nor a substituted leaf
// may redirect a cleanup. All operations take one plain file name, never a tree.
final class PinnedFile {
    let url: URL
    let fd: Int32
    let name: String
    init(_ url: URL, allowVideo: Bool = false) throws {
        self.url = url
        name = url.lastPathComponent
        guard url.isFileURL, safeParentPath(url.standardizedFileURL.path) == safeParentPath(url.path), !name.hasPrefix("."),
            !name.contains("/"), !url.path.utf8.contains(0),
            validMember(name, stem: (name as NSString).deletingPathExtension) ||
                (allowVideo && (VideoArchive.formats.contains(ext(name)) || VideoArchive.companions.contains(ext(name)))) else { throw fault("文件名无效") }
        let parent = url.deletingLastPathComponent().path
        let path = safeParentPath(parent)
        fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw fault("无法安全访问目录 · " + url.path) }
    }
    deinit { close(fd) }
    func check(_ stamp: FileStamp) throws {
        var s = stat()
        guard fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0, s.st_nlink == 1,
              try FileStamp(s) == stamp else { throw fault("文件已变化、缺失或为链接 · " + url.path) }
    }
    func verify(_ stamp: FileStamp, _ digest: Data) throws {
        try check(stamp)
        guard try streamHash(url) == digest else { throw fault("文件内容已变化 · " + url.path) }
        try check(stamp)
    }
    func move(_ stamp: FileStamp, to other: PinnedFile) throws {
        try requireLiveLibrary()
        try check(stamp)
        guard renameatx_np(fd, name, other.fd, other.name, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST { throw fault("目标已存在 · " + other.url.path) }
            throw fault("无法移动 · " + String(cString: strerror(code)) + " · " + url.path)
        }
    }
    func remove(_ stamp: FileStamp) throws {
        try requireLiveLibrary()
        try check(stamp)
        guard unlinkat(fd, name, 0) == 0 else { throw fault("无法移除 · " + url.path) }
    }
}

struct BinMember: Codable, Equatable {
    var sharedRevision: Int?
    let original: URL
    let stamp: FileStamp
    let digest: Data
    #if LUMA2
    // Use only immediately before BinEntry.store's full digest verification.
    // Never update a committed receipt or authorize purge from metadata.
    func reboundForArchive(moving: Bool) throws -> Self {
        var info = stat()
        guard lstat(original.path, &info) == 0 else { throw fault("无法读取 " + original.path) }
        // Check the entire source group before hashing either copy. A
        // retained NAS member can be read-only and still be valid.
        if moving && info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0 {
            throw fault("Mac 文件已锁定，整组留在原位 · " + original.path)
        }
        let live = try FileStamp(info)
        guard live.canRehash(from: stamp) else { throw fault("文件身份不符 · " + original.path) }
        return Self(sharedRevision: sharedRevision, original: original, stamp: live, digest: digest)
    }
    #endif

    func location(_ id: UUID) -> URL {
        original.deletingLastPathComponent().appendingPathComponent(".luma-trash/\(id)", isDirectory: true)
            .appendingPathComponent(original.lastPathComponent, isDirectory: false)
    }
    func verify(at url: URL) throws { try PinnedFile(url, allowVideo: true).verify(stamp, digest) }

    // A journal retry still requires a full read. An index-only receipt
    // carries a Linux identity, so bind a live SMB version for that read.
    func forFullReadback() throws -> Self {
        guard stamp.nasChange != nil else { return self }
        let current = try FileStamp.read(original)
        guard current.size == stamp.size else { throw fault("NAS 文件大小已变更") }
        return Self(original: original, stamp: current, digest: digest)
    }
}

extension Shot {
    // Snapshot evidence can describe a remote copy without proving it is still
    // mounted. Destructive operations must also verify the physical BinMember.
    func matches(_ members: [BinMember]) -> Bool {
        guard let evidence, members.count == files.count,
              Set(members.map { $0.original.path }) == Set(files.map(path)) else { return false }
        return members.allSatisfy { member in
            let name = member.original.lastPathComponent
            let digest = member.digest.base64EncodedString()
            if let sharedDigests { return sharedDigests[name] == digest }
            let proof = name == photoName ? evidence : evidence.companions?[name]
            return proof?.stamp == member.stamp && proof?.digest == digest
        }
    }
}

struct BinEntry: Codable, Equatable {
    var id = UUID()
    var date = Date()
    let members: [BinMember]
    let retained: [BinMember]
    var purgedAt: Date?
    var pathBatch: UUID?
    struct ArchivedRating: Codable, Equatable {
        let digest: String
        let version: Set<UUID>
    }
    var archivedRating: ArchivedRating?
    var origin: String {
        pathBatch != nil ? "路径整理" : retained.isEmpty ? "删除照片" : "已回收 Mac 副本 · 归档时已核验 NAS"
    }
    var title: String {
        origin + "   " + (members.first?.original.lastPathComponent ?? "")
            + "   ·   \(members.count) 个文件"
    }
    static func deletion(_ photos: [Shot], expected: [String: BinMember]) throws -> Self {
        var members = [BinMember]()
        for shot in photos {
            let group = try shot.files.map { name -> BinMember in
                let url = file(shot.path(name))
                if let known = expected[url.path] { return known }
                let proof = name == shot.photoName ? shot.evidence : shot.evidence?.companions?[name]
                guard let value = shot.sharedDigests?[name] ?? proof?.digest,
                      let digest = Data(base64Encoded: value) else { throw fault("缺少照片核验证据，请刷新图库") }
                return try BinMember(original: url, stamp: FileStamp.read(url), digest: digest)
            }
            guard shot.matches(group) else { throw fault("照片组内容已变化，请刷新图库") }
            members += group.map { member in
                var copy = member
                copy.sharedRevision = shot.sharedRevision
                return copy
            }
        }
        return Self(members: members, retained: [])
    }
    func eligible(at now: Date) -> Bool {
        guard let deadline = Calendar.current.date(byAdding: .month, value: 1, to: date) else { return false }
        return now > deadline
    }
    var expired: Bool { eligible(at: Date()) }
    // Only a Mac-only archive has matching retained NAS members. A path
    // reorganisation can also retain files, but is never an early purge.
    func canReviewEarly(nasRoot: String) -> Bool {
        #if LUMA2
        guard nasRoot.hasPrefix("/"), nasRoot != "/", pathBatch == nil,
              !members.isEmpty, members.count == retained.count,
              Set(retained.map { $0.original.path }).count == retained.count else { return false }
        return zip(members, retained).allSatisfy { local, copy in
            local.original.deletingLastPathComponent() == members[0].original.deletingLastPathComponent() &&
            copy.original.deletingLastPathComponent() == retained[0].original.deletingLastPathComponent() &&
            !local.original.path.hasPrefix(nasRoot + "/") && copy.original.path.hasPrefix(nasRoot + "/") &&
            !isRecyclePath(copy.original.path) && local.digest == copy.digest &&
            local.original.pathExtension.lowercased() == copy.original.pathExtension.lowercased()
        }
        #else
        return false
        #endif
    }
    static var directory: URL { support.appendingPathComponent("Recycle") }
    static func history(in directory: URL = directory) -> [Self] {
        ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []).compactMap { url -> Self? in
            guard url.pathExtension == "json", let record = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url)),
                  url.lastPathComponent == record.id.uuidString + ".json" else { return nil }
            return record
        }.sorted { $0.date > $1.date }
    }
    func manifest(_ folder: URL) -> URL { folder.appendingPathComponent(id.uuidString + ".json") }
    func validate() throws {
        guard !members.isEmpty, Set(members.map { $0.original.path }).count == members.count,
              members.allSatisfy({ !isRecyclePath($0.original.path) && $0.digest.count == 32 }) else { throw fault("回收记录异常") }
    }
    func requireManifest(in directory: URL) throws {
        try validate()
        let url = manifest(directory)
        _ = try FileStamp.read(url)
        let saved = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard self == saved else { throw fault("回收记录已变更，请重新打开回收站") }
    }
    func store(in directory: URL = directory, verification: ArchiveVerification? = nil, beforeMove: () throws -> Void = {},
               afterMove: () throws -> Void = {}) throws {
        try requireLiveLibrary()
        try validate()
        #if LUMA2
        let fast = try verification?.verify(self, trash: false) == true
        #else
        let fast = false
        #endif
        if !fast {
            for member in members { try member.verify(at: member.original) }
            for member in retained { try member.forFullReadback().verify(at: member.original) }
        }
        try beforeMove()
        let groups = Dictionary(grouping: fast ? members : members + retained) { $0.original.deletingLastPathComponent() }
        for (folder, group) in groups {
            try checkMembers(in: folder, stem: group[0].original.deletingPathExtension().lastPathComponent,
                             expected: group.map { $0.original.lastPathComponent },
                             listing: verification?.directories.listing(folder.path))
        }
        #if LUMA2
        try verification?.requireCurrent(self, trash: false)
        #endif
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: manifest(directory), options: .withoutOverwriting)
        var done = [BinMember]()
        do {
            for member in members {
                let dest = member.location(id)
                let folder = dest.deletingLastPathComponent()
                for path in [folder.deletingLastPathComponent(), folder] {
                    if mkdir(path.path, 0o700) != 0 && errno != EEXIST { throw fault("无法创建回收站") }
                    guard try volumeDevice(path) == member.stamp.device else { throw fault("回收站必须位于原卷") }
                }
                try PinnedFile(member.original, allowVideo: true).move(member.stamp, to: PinnedFile(dest, allowVideo: true))
                done.append(member)
            }
            try afterMove()
            verification?.directories.changed(members[0].original.deletingLastPathComponent().path)
        } catch {
            var rollback = true
            for member in done.reversed() {
                do { try PinnedFile(member.location(id), allowVideo: true).move(member.stamp, to: PinnedFile(member.original, allowVideo: true)) }
                catch { rollback = false }
            }
            if rollback { unlink(manifest(directory).path) }
            throw error
        }
    }

    func restore(in directory: URL = directory) throws {
        try requireLiveLibrary()
        try requireManifest(in: directory)
        var pending = [BinMember]()
        for member in members {
            let src = member.location(id)
            if fm.fileExists(atPath: src.path) {
                try member.verify(at: src)
                var st = stat()
                guard lstat(member.original.path, &st) != 0 && errno == ENOENT else { throw fault("原位置已占用 · " + member.original.path) }
                pending.append(member)
            } else { try member.verify(at: member.original) }
        }
        for member in pending {
            try PinnedFile(member.location(id), allowVideo: true).move(member.stamp, to: PinnedFile(member.original, allowVideo: true))
        }
        for member in members { try member.verify(at: member.original) }
        try finishRestore(in: directory)
    }

    func finishRestore(in directory: URL) throws {
        try requireManifest(in: directory)
        // A terminal receipt prevents an offline pre-restore manifest from winning later.
        let restored = directory.appendingPathComponent("Restored")
        try fm.createDirectory(at: restored, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: manifest(restored), options: .atomic)
        try finish(directory)
    }

    func purge(allowLastCopy: Bool, in directory: URL = directory, clock: () -> Date = Date.init,
               nasRoot: String = "", volumes: TransferVolumes = TransferVolumes(),
               verification: ArchiveVerification? = nil) throws {
        try requireLiveLibrary()
        try requireManifest(in: directory)
        let early = !eligible(at: clock())
        guard (!early || canReviewEarly(nasRoot: nasRoot)), !retained.isEmpty || allowLastCopy else {
            throw fault("保留期未满或未确认最后一份副本")
        }
        #if LUMA2
        let archive = verification?.root == nasRoot && canReviewEarly(nasRoot: nasRoot) ? verification : nil
        // Expiry and a different currently configured root must never
        // turn a Mac archive into an unguarded full-read cleanup.
        if pathBatch == nil && !retained.isEmpty && archive == nil { throw ArchiveSyncRequired() }
        #endif
        let deleted = directory.appendingPathComponent("Deleted")
        let journal = directory.appendingPathComponent(id.uuidString + ".purge")
        if let saved = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: manifest(deleted))),
           saved.purgedAt != nil, saved.members == members, saved.id == id {
            try finish(directory)
            unlink(journal.path)
            return
        }
        struct Progress: Codable {
            let entry: BinEntry
            let index: Int
            var completed: Date?
        }
        let prior: Progress?
        if fm.fileExists(atPath: journal.path) {
            let value = try JSONDecoder().decode(Progress.self, from: Data(contentsOf: journal))
            guard value.entry == self, members.indices.contains(value.index) else { throw fault("清理进度异常") }
            prior = value
        } else { prior = nil }
        #if LUMA2
        try archive?.checkMount(self, volumes: volumes, full: prior != nil)
        let fast = prior == nil && archive != nil
        #else
        let fast = false
        #endif
        var next = 0
        for (i, member) in members.enumerated() {
            let file = try PinnedFile(member.location(id), allowVideo: true)
            if let prior, i <= prior.index {
                var st = stat()
                guard fstat(file.fd, &st) == 0, st.st_dev == member.stamp.device else { throw fault("回收卷已改变") }
                if fstatat(file.fd, file.name, &st, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT {
                    next = i + 1
                    continue
                }
                guard i == prior.index else { throw fault("已清理位置被占用") }
            }
            if fast { try file.check(member.stamp) }
            else { try file.verify(member.stamp, member.digest) }
        }
        if next < members.count {
            let live = fast ? retained : try retained.map { try $0.forFullReadback() }
            if !fast { for member in live { try member.verify(at: member.original) } }
            if !fast && early {
                let folder = retained[0].original.deletingLastPathComponent()
                let stem = retained[0].original.deletingPathExtension().lastPathComponent
                try checkMembers(in: folder, stem: stem, expected: retained.map { $0.original.lastPathComponent },
                                 listing: verification?.directories.listing(folder.path))
                let marker = folder.appendingPathComponent(TransferReceipt.name(stem))
                guard try TransferReceipt.read(marker)?.complete != false else { throw fault("NAS 副本尚未完成校验") }
                for member in live { try PinnedFile(member.original).check(member.stamp) }
            }
        }
        try requireManifest(in: directory)
        try fm.createDirectory(at: deleted, withIntermediateDirectories: true)
        // Only this confirmed operation can unlink. A retry may account for a
        // missing member only through the last individually journaled intent.
        var record = self
        // If power failed exactly between unlink and recording completion,
        // count from the first verified absence, never from a pending intent.
        record.purgedAt = prior?.completed ?? clock()
        #if LUMA2
        if next < members.count { try archive?.requireCurrent(self, trash: true, alreadyRemoved: next) }
        #endif
        for i in next..<members.count {
            var progress = Progress(entry: self, index: i)
            try JSONEncoder().encode(progress).write(to: journal, options: .atomic)
            try PinnedFile(members[i].location(id), allowVideo: true).remove(members[i].stamp)
            if i == members.count - 1 {
                record.purgedAt = clock()
                progress.completed = record.purgedAt
                try JSONEncoder().encode(progress).write(to: journal, options: .atomic)
            }
        }
        try JSONEncoder().encode(record).write(to: manifest(deleted), options: .atomic)
        try finish(directory)
        unlink(journal.path)
    }
    private func finish(_ directory: URL) throws {
        for member in members { rmdir(member.location(id).deletingLastPathComponent().path) }
        guard unlink(manifest(directory).path) == 0 else { throw fault("无法更新回收记录") }
    }
}

extension Proof {
    var localSource: BinMember { BinMember(original: source, stamp: original, digest: sourceDigest ?? digest) }
    var savedCopy: BinMember { BinMember(original: destination, stamp: copy, digest: digest) }
}

extension TransferJob {
    func verifiedMembers(_ s: Shot) throws -> [Proof] {
        guard let group = proofs[s.id], let first = group.first, let name = s.transferName, s.validTransferGroup,
              s.files.contains(name), failures[s.id] == nil else { throw fault("无法确认整组副本 · " + s.main) }
        let folder = first.destination.deletingLastPathComponent().path
        let localCopy = route == .download && reused.contains(s.id) && localCopies?[s.id] == first.destinationID
        guard let primary = group.first(where: { $0.source.lastPathComponent == name }),
              localCopy || pathProofs?[s.id] == primary || primary.destinationStem == s.stem ||
              primary.destinationStem == BatchInput.disambiguate(s.stem, digest: primary.digest) else {
            throw fault("目标组名待核对")
        }
        let target = BatchInput(photo: s, rating: 0, outputStem: primary.destinationStem == s.stem ? nil : primary.destinationStem)
        var expected = Set(s.files.map(s.path))
        // A rated download can create one XMP without a corresponding source file.
        if route == .download, group.count == s.files.count + 1, !s.files.contains(where: { ext($0) == "xmp" }) {
            expected.insert(s.path(s.stem + ".xmp"))
        }
        guard group.count == expected.count, Set(group.map { $0.source.path }) == expected,
              (localCopy || pathProofs?[s.id] == primary || folder.hasPrefix(destination + "/")), !isRecyclePath(folder), group.allSatisfy({
                  let name = $0.source.lastPathComponent
                  return s.validTransferMember(name, stem: s.stem) && $0.destination.path == folder + "/" + target.destinationName(name) &&
                      $0.digest.count == 32 && ($0.sourceDigest == nil ||
                          (route == .download && ["xmp", "acr"].contains(ext(name)) && $0.sourceDigest?.count == 32))
              }) else { throw fault("无法确认整组副本 · " + s.main) }
        return group
    }
    func removeCardSources(volumes: TransferVolumes = TransferVolumes(), records: URL? = nil) throws {
        try requireLiveLibrary()
        guard complete, route == .card, !cleared, source.hasSuffix("/DCIM") else { throw fault("导入未全部完成或已经清卡") }
        let record = records?.appendingPathComponent(url.lastPathComponent) ?? url
        _ = try FileStamp.read(record)
        let saved = try JSONDecoder().decode(Self.self, from: Data(contentsOf: record))
        guard saved.id == id, saved.complete, !saved.cleared, saved.route == route, saved.source == source,
              saved.cardID == cardID, saved.destination == destination, saved.proofs == proofs,
              saved.items.map({ $0.photo.id }) == items.map({ $0.photo.id }),
              Set(items.map { $0.photo.id }) == Set(proofs.keys), cardID?.hasPrefix("mount-") == false
        else { throw fault("无法复核原始导入清单或卡身份，保留卡内文件") }
        try checkCard(source, cardID, volumes)
        var destinations = Set<String>()
        let device = try volumeDevice(dir(source))
        for item in items {
            let s = item.photo
            guard s.folder == source || s.folder.hasPrefix(source + "/"),
                  dir(s.folder).standardizedFileURL.path == s.folder else { throw fault("文件超出存储卡范围") }
            for proof in try verifiedMembers(s) {
                #if LUMA2
                guard volumes.mount(proof.destination.deletingLastPathComponent().path) == .local else {
                    throw fault("请先确认导入到 Mac 的本机副本")
                }
                #endif
                guard proof.original.device == device, destinations.insert(proof.destination.path).inserted,
                      try volumes.outsideCard(device, proof.destination) else { throw fault("卡外副本无效") }
                try PinnedFile(proof.source, allowVideo: s.isVideo).verify(proof.original, proof.digest)
                try PinnedFile(proof.destination, allowVideo: s.isVideo).verify(proof.copy, proof.digest)
            }
        }
        try checkCard(source, cardID, volumes)
        // Finish the whole preflight before removing even the first group.
        for item in items {
            let shot = item.photo
            let group = try verifiedMembers(shot)
            try checkMembers(in: dir(shot.folder), stem: shot.stem, expected: shot.files, source: true)
            try checkMembers(in: group[0].destination.deletingLastPathComponent(), stem: group[0].destinationStem,
                             expected: group.map { $0.destination.lastPathComponent })
        }
        for item in items where !item.photo.isVideo {
            for proof in try verifiedMembers(item.photo) {
                try PinnedFile(proof.destination).check(proof.copy)
                try PinnedFile(proof.source).remove(proof.original)
            }
        }
    }
}
