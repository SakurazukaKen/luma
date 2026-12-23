#if LUMA2
import Foundation
import SQLite3

// Read exactly the old path links with their committed stars. Never open an
// old database with Ratings (it upgrades schemas), or let SQLite update the
// live WAL's shared memory. A concurrent save invalidates this snapshot.
private struct PreviousLibrary {
    let directory: URL
    struct Link { let local: String; let stars: Int }
    private enum SnapshotVersion: Equatable {
        case file(BrowseVersion.Member)
        case emptyWAL(dev_t, ino_t, Int, Int)
    }

    func links() throws -> [String: Link] {
        let base = directory.appendingPathComponent("ratings.sqlite")
        let wal = directory.appendingPathComponent("ratings.sqlite-wal")
        let temporary = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        func version(_ url: URL) throws -> SnapshotVersion? {
            var info = stat()
            if lstat(url.path, &info) != 0, errno == ENOENT { return nil }
            guard info.st_mode & S_IFMT == S_IFREG else { throw fault("旧评分库不可读") }
            // A checkpoint can leave an empty journal. Track even an empty
            // file's identity and ctime separately from an absent journal.
            if url == wal && info.st_size == 0 {
                return .emptyWAL(info.st_dev, info.st_ino, info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec)
            }
            guard let member = BrowseVersion.Member(info) else { throw fault("旧评分库不可读") }
            return .file(member)
        }
        guard let original = try version(base) else { return [:] }
        let pending = try version(wal)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temporary) }
        let database = temporary.appendingPathComponent(base.lastPathComponent)
        try fm.copyItem(at: base, to: database)
        let journal = temporary.appendingPathComponent(wal.lastPathComponent)
        if pending != nil {
            try fm.copyItem(at: wal, to: journal)
        } else {
            // System SQLite can require a WAL even for a fully checkpointed
            // read-only database. Supply it only in this private snapshot.
            try Data().write(to: journal, options: .withoutOverwriting)
        }
        guard try version(base) == original, try version(wal) == pending else { return [:] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        // Foundation can spell the temporary directory with /var/folders or /tmp.
        let path = BrowseDirectory.pinnedPath(database.path)
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK
        else { return [:] }
        let sql = """
            SELECT l.remote,l.local,r.stars FROM locations l LEFT JOIN rating r ON r.id=l.remote
            """
        var query: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(query) }
        var links = [String: Link]()
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return links }
            guard step == SQLITE_ROW else { return [:] }
            guard let remote = sqlite3_column_text(query, 0), let local = sqlite3_column_text(query, 1) else { continue }
            let stars = sqlite3_column_type(query, 2) == SQLITE_INTEGER ? Int(sqlite3_column_int64(query, 2)) : 0
            links[String(cString: remote)] = Link(local: String(cString: local), stars: stars)
        }
    }

    struct Pair {
        struct Member {
            let name: String
            let local: FileStamp
            let remote: FileStamp
            let digest: Data

            init(_ proof: Proof, download: Bool) {
                name = proof.source.lastPathComponent
                local = download ? proof.copy : proof.original
                remote = download ? proof.original : proof.copy
                digest = proof.digest
            }
        }
        let local: Shot
        let sourceFolder: String
        let group: [Member]
        let digest: String
        let frame: String
        let link: Link

        // Downloads can leave a publication marker, including a generated
        // XMP. Read only this pinned sibling and require the exact group.
        private func published(in fd: Int32) -> Bool {
            let marker = openat(fd, TransferReceipt.name(local.stem), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard marker >= 0 else { return errno == ENOENT }
            let file = FileHandle(fileDescriptor: marker, closeOnDealloc: true)
            var info = stat()
            guard fstat(marker, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_size > 0, info.st_size < 1024 * 1024,
                  let data = try? file.read(upToCount: Int(info.st_size)),
                  let receipt = try? JSONDecoder().decode(TransferReceipt.self, from: data),
                  receipt.complete, receipt.files.sorted() == local.files, receipt.sha256.count == group.count
            else { return false }
            return group.allSatisfy { receipt.sha256[$0.name] == $0.digest }
        }

        // Open only members named in the verified group. Never inventory
        // siblings or let a substituted directory redirect this read.
        func localPhoto() -> Shot? {
            let fd = open(BrowseDirectory.pinnedPath(local.folder), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat(), volume = statfs()
            guard fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0, published(in: fd)
            else { return nil }
            var members = [String: BrowseVersion.Member]()
            for proof in group {
                guard fstatat(fd, proof.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      let member = BrowseVersion.Member(info), member.stamp == proof.local else { return nil }
                members[proof.name] = member
            }
            return local.browsed(nil) { members[$0] }
        }
    }

    func pairs(root: String, target: String) -> [String: Pair] {
        guard let links = try? links(), !links.isEmpty else { return [:] }
        let folder = directory.appendingPathComponent("Transfers", isDirectory: true)
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return [:] }
        var pairs = [String: Pair](), frames = [String: String](), ambiguous = Set<String>()
        for name in names where name.hasSuffix(".json") {
            autoreleasepool {
                let url = folder.appendingPathComponent(name, isDirectory: false)
                guard let stamp = try? FileStamp.read(url), stamp.size <= 256 * 1024 * 1024,
                      let data = try? Data(contentsOf: url),
                      let job = try? JSONDecoder().decode(TransferJob.self, from: data),
                      (job.route == .backup && job.source == target && job.destination == root) ||
                      (job.route == .download && job.source == root && job.destination == target),
                      job.complete, Set(job.items.map { $0.photo.id }) == Set(job.proofs.keys) else { return }
                let download = job.route == .download
                for item in job.items {
                    let shot = item.photo
                    guard shot.folder == job.source || shot.folder.hasPrefix(job.source + "/"), !isRecyclePath(shot.folder),
                          !shot.folder.utf8.contains(0),
                          !shot.folder.split(separator: "/").contains(where: { $0.hasPrefix(".") }),
                          let original = assemble([[""] + shot.files], root: shot.folder).first,
                          original.id == shot.id, original.photoName == shot.photoName, original.files == shot.files,
                          let group = job.proofs[shot.id], let name = original.photoName,
                          let proof = group.first(where: { $0.source.lastPathComponent == name }),
                          group.allSatisfy({ $0.source.isFileURL && $0.destination.isFileURL }) else { continue }
                    let destination = proof.destination.deletingLastPathComponent().path
                    guard !destination.utf8.contains(0),
                          !destination.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { continue }
                    let folder = download ? original.folder : destination
                    let remote = folder + "/" + original.stem.lowercased()
                    let members = group.map { Pair.Member($0, download: download) }
                    guard let local = download ? assemble([[""] + members.map(\.name)], root: destination).first : original,
                          local.photoName == name, local.files.count == members.count else { continue }
                    let digest = proof.digest.base64EncodedString()
                    let jpeg = original.paired ? members.first { $0.name == original.jpg } : nil
                    let frame = jpeg.map { digest + "." + $0.digest.base64EncodedString() } ?? digest
                    // locations is keyed by remote path, so the last link can
                    // hide an earlier transfer of a different RAW or paired JPG.
                    for path in [remote, local.id] {
                        if let other = frames.updateValue(frame, forKey: path), other != frame { ambiguous.insert(path) }
                    }
                    guard let link = links[remote], link.local == local.id else { continue }
                    let relative = String(folder.dropFirst(root.count + 1))
                    pairs[remote] = Pair(local: local, sourceFolder: relative, group: members, digest: digest, frame: frame, link: link)
                }
            }
        }
        return pairs.filter { !ambiguous.contains($0.key) && !ambiguous.contains($0.value.local.id) }
    }
}

// These versions describe a historical selection, not current transfer
// evidence. The live browser still supplies its own member stamps.
struct PreviousCopies {
    private(set) var source: String?
    private(set) var target: String?

    init(root: String? = nil, target: String? = nil) {
        self.source = root
        self.target = target
    }

    private struct Version {
        let digest: String
        let frame: String
        let name: String
        let primary: FileStamp
        let jpeg: String?
        let companion: FileStamp?
    }
    private var versions = [String: Version]()
    private var links = [String: String]()
    private var sourceFolders = [String: String]()
    private var foldersByDay = [String: Set<String>]()
    private(set) var stars = [String: [String: Int]]()
    private(set) var journals = [String: String]()
    var isEmpty: Bool { versions.isEmpty }

    // Only read the receipt metadata. The originals may be offline, moved or
    // replaced. The NAS must independently match the primary digest.
    static func receipts(directory: URL, root: String, target: String) -> Self {
        let previous = PreviousLibrary(directory: directory.deletingLastPathComponent().appendingPathComponent("Luma"))
        var result = Self(root: root, target: target)
        for (remote, pair) in previous.pairs(root: root, target: target) {
            result.include(pair, remote: remote)
        }
        return result
    }

    var agreedStars: [String: Int] {
        stars.compactMapValues { values in
            guard let first = values.values.first, values.values.allSatisfy({ $0 == first }) else { return nil }
            return first
        }
    }

    // A missing or changed counterpart still vetoes a partial deletion.
    // Never add it to the deletion set or supply historical proofs for it.
    func missingCopy(in ids: Set<String>) -> Bool {
        let paths = Set(ids.map(BrowseDirectory.pinnedPath))
        return links.contains { paths.contains($0.key) != paths.contains($0.value) }
    }

    // Follow the first dated folder below the NAS root, just like SourceFolder.
    // Keep the actual Mac path for exclusions, version checks and read-only access.
    fileprivate mutating func assignDay(to photo: inout Shot, from folder: String) {
        let sourceDay = folder.split(separator: "/").lazy.compactMap { SourceDate(String($0)) }.first
        guard let sourceDay else {
            let local = photo.folder.split(separator: "/").reversed().lazy.compactMap { SourceDate(String($0)) }.first
            photo.date = local?.cullingDay ?? "其他"
            return
        }
        photo.date = sourceDay.cullingDay
        sourceFolders[photo.id] = folder
        foldersByDay[photo.date, default: []].insert(folder)
    }

    func inSourceFolder(_ shot: Shot, _ path: String) -> Bool {
        sourceFolders[shot.id] == path
    }

    // A day normally maps to one folder. Reuse the whole day unless the
    // receipts actually place some of these copies outside this selection.
    func folderFilter(on day: String, in path: String, descendants: Bool = false) -> ((Shot) -> Bool)? {
        guard let folders = foldersByDay[day] else { return nil }
        let outside = folders.filter { $0 != path && !(descendants && $0.hasPrefix(path + "/")) }
        guard !outside.isEmpty else { return nil }
        return { [sourceFolders] shot in sourceFolders[shot.id].map(outside.contains) != true }
    }

    // Retain the actual browse journal if the user rated this version before
    // the receipts arrived. Its undo chain must keep using that same key.
    mutating func bind(_ key: String, to identity: String) { journals[identity] = key }
    func journal(_ identity: String) -> String { journals[identity] ?? "local:receipt:" + identity }

    fileprivate mutating func include(_ pair: PreviousLibrary.Pair, remote: String) {
        let shot = pair.local
        links[BrowseDirectory.pinnedPath(remote)] = BrowseDirectory.pinnedPath(shot.id)
        guard let name = shot.photoName, let proof = pair.group.first(where: { $0.name == name }) else { return }
        let jpeg = shot.paired ? shot.jpg : nil
        let companion = pair.group.first { $0.name == jpeg }
        versions[shot.id] = Version(digest: pair.digest, frame: pair.frame, name: name, primary: proof.local,
                                    jpeg: jpeg, companion: companion?.local)
        versions[remote] = Version(digest: pair.digest, frame: pair.frame, name: name, primary: proof.remote,
                                   jpeg: jpeg, companion: companion?.remote)
        if (1...5).contains(pair.link.stars) { stars[pair.digest, default: [:]][remote] = pair.link.stars }
    }

    func frameVersion(_ shot: Shot) -> String? {
        guard digest(shot) != nil else { return nil }
        return versions[shot.id]?.frame
    }

    // An old receipt can veto a different frame, never prove the live file.
    fileprivate func receiptFrame(for id: String) -> String? { versions[id]?.frame }

    func digest(_ shot: Shot, historical: Bool = false) -> String? {
        guard let version = versions[shot.id], version.name == shot.photoName,
              version.jpeg == (shot.paired ? shot.jpg : nil) else { return nil }
        if let browse = shot.browseVersion {
            guard browse.primary.stamp == version.primary, browse.jpeg?.stamp == version.companion else { return nil }
        } else if !historical { return nil }
        guard shot.evidence == nil || shot.evidence?.digest == version.digest else { return nil }
        return version.digest
    }
}

extension Ratings {
    func expectedReadOnlyFrame(_ shot: Shot) throws -> String? {
        guard let receipt = identities.corrections.previousCopies.receiptFrame(for: shot.id) else {
            return shot.frameVersion
        }
        if let frame = shot.frameVersion, frame != receipt { throw fault("本机原片已变化，请刷新") }
        return receipt
    }
}

extension LocalIndex {
    mutating func includePreviousCopies(directory: URL, root: String, target: String) -> PreviousCopies {
        let previous = PreviousLibrary(directory: directory.deletingLastPathComponent().appendingPathComponent("Luma"))
        let scanned = Set(photos.map(\.id))
        var result = PreviousCopies(root: root, target: target)
        for (remote, pair) in previous.pairs(root: root, target: target) {
            result.include(pair, remote: remote)
            knownSourceIdentities.insert(pair.digest)
            guard !scanned.contains(pair.local.id), !previousOnly.contains(pair.local.id),
                  var local = pair.localPhoto() else { continue }
            result.assignDay(to: &local, from: pair.sourceFolder)
            previousOnly.insert(local.id)
            photos.append(local)
        }
        if !previousOnly.isEmpty { sortPhotos() }
        return result
    }
}
#endif
