#if LUMA2
import Foundation

// Bind the destination to the mounted directory seen during preview. Never
// recreate a missing mount point on the startup volume after a disconnect.
struct PathAnchor: Codable {
    let path: String
    let device: dev_t
    let inode: ino_t

    init(_ folder: URL) throws {
        var parent = folder
        var info = stat()
        while lstat(parent.path, &info) != 0 {
            guard errno == ENOENT, parent.path != "/" else { throw fault("归档目录不可用") }
            parent.deleteLastPathComponent()
        }
        guard parent.path != "/", parent.path != "/Volumes", info.st_mode & S_IFMT == S_IFDIR else {
            throw fault("归档卷未连接")
        }
        path = parent.path
        device = info.st_dev
        inode = info.st_ino
    }

    func prepare(_ folder: URL) throws {
        guard folder.path == path || folder.path.hasPrefix(path + "/"), !isRecyclePath(folder.path),
              safeParentPath(folder.standardizedFileURL.path) == safeParentPath(folder.path) else { throw fault("整理范围发生变化") }
        var fd = open(safeParentPath(path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw fault("请重新连接归档卷") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode else { throw fault("归档卷已变化") }
        for name in folder.path.dropFirst(path.count).split(separator: "/").map(String.init) {
            guard mkdirat(fd, name, 0o755) == 0 || errno == EEXIST else { throw fault("无法创建归档目录") }
            let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw fault("归档目录不可用或为链接") }
            close(fd)
            fd = next
            guard fstat(fd, &info) == 0, info.st_dev == device else { throw fault("归档卷已变化") }
        }
    }
}

struct PathMove: Codable {
    #if LUMA_TESTING
    static var afterLocalRename: (() throws -> Void)?
    #endif
    let input: BatchInput
    let destination: URL
    let anchor: PathAnchor
    let versions: [BrowseVersion.Member]
    var stamps: [FileStamp] { versions.map(\.stamp) }
    private(set) var originals = [BinMember]()
    var rules: PathRules?
    private var resolvedDay: String?
    private var checkedVideoReceipt: TransferReceipt?
    var archiveDay: String {
        if let resolvedDay { return resolvedDay }
        // Checkpoints saved before the explicit date field.
        let folder = rules == nil ? destination : destination.deletingLastPathComponent()
        return (shot.isVideo ? folder.deletingLastPathComponent() : folder).lastPathComponent
    }
    var renameOnly: Bool?
    var renamedVersions: [BrowseVersion.Member]?
    var copying: Bool
    var network: NetworkCopies?
    var restored: [BinMember]?
    var atOrigin: [BinMember] { restored ?? originals }
    var token = UUID()
    var previous: TransferReceipt?
    var preservesReceipt: Bool?
    var reservation: CopyReservation?
    var copies = [BinMember]()
    var retired: BinEntry?
    var reversed: BinEntry?
    var complete = false
    var undone = false
    var reversing = false
    var issue: String?
    var shot: Shot { input.photo }
    var targets: [URL] { shot.files.map { destination.appendingPathComponent(input.destinationName($0), isDirectory: false) } }

    init?(_ item: PathSuggestion, sameVolume: (dev_t, dev_t) -> Bool) {
        guard item.safe, let input = item.group, let destination = item.destination,
              let anchor = item.anchor, item.versions.count == item.files.count else { return nil }
        copying = item.network || !sameVolume(item.versions[0].stamp.device, anchor.device)
        if item.network { network = NetworkCopies() }
        self.rules = item.rules
        resolvedDay = item.resolvedDay
        checkedVideoReceipt = item.checkedVideoReceipt
        self.input = input
        self.destination = destination
        self.anchor = anchor
        versions = item.versions
    }

    mutating func failed(_ error: Error, undo: Bool) {
        try? releaseUnmoved()
        let photo = undo || reversing ? output : shot
        issue = "待核对 · " + photo.path(photo.main) + " · " + error.localizedDescription
    }

    mutating func prepare(_ flag: StopFlag) throws {
        try requireLiveLibrary()
        guard shot.validTransferGroup, stamps.count == shot.files.count,
              targets.allSatisfy({ shot.validTransferMember($0.lastPathComponent, stem: input.destinationStem) }),
              Set(targets).count == shot.files.count, !targets.contains(where: { $0.deletingLastPathComponent().path == shot.folder })
        else { throw fault("整理清单无效") }
        guard originals.isEmpty else { return }
        guard stamps.allSatisfy({ $0.device == stamps[0].device }) else { throw fault("来源分属不同卷") }
        try checkMembers(in: dir(shot.folder), stem: shot.stem, expected: shot.files, source: true)
        previous = try TransferReceipt.read(sourceMarker)
        if checkedVideoReceipt != nil && previous != checkedVideoReceipt {
            throw fault("视频归档回执已变化，请重新扫描")
        }
        // Preview checked every video member once. Bind that result to the
        // exact versions below instead of reading the footage again.
        renameOnly = !copying && (shot.sharedDigests == nil || checkedVideoReceipt != nil)
        if renameOnly == true, shot.isVideo, previous != checkedVideoReceipt {
            throw fault("未核对的视频回执，请重新扫描")
        }
        if renameOnly == true, !shot.isVideo, let previous {
            guard Set(previous.files) == Set(targets.map(\.lastPathComponent)) else {
                throw fault("归档需要更名，旧回执不能证明新文件名，请先核对")
            }
            preservesReceipt = true
        }
        let group = try zip(shot.files, versions).map { name, version -> BinMember in
            let stamp = version.stamp
            let url = file(shot.path(name))
            let pinned = try PinnedFile(url, allowVideo: shot.isVideo)
            var info = stat()
            guard fstatat(pinned.fd, pinned.name, &info, AT_SYMLINK_NOFOLLOW) == 0, BrowseVersion.Member(info) == version else {
                throw fault("预览后文件已变化 · " + url.path)
            }
            try pinned.check(stamp)
            if renameOnly == true {
                // No transfer proof is created for an unregistered file.
                return BinMember(original: url, stamp: stamp, digest: previous?.sha256[name] ?? Data())
            }
            let digest = try streamHash(url, traffic: { _, _ in try flag.checkpoint() })
            try pinned.check(stamp)
            try shot.validateShared(name, digest: digest)
            return BinMember(original: url, stamp: stamp, digest: digest)
        }
        if !shot.isVideo, let shared = shot.sharedDigests, Set(shared.keys) != Set(shot.files) {
            throw fault("共享照片组成员已变化")
        }
        try anchor.prepare(destination)
        try checkMembers(in: destination, stem: input.destinationStem, expected: targets.map(\.lastPathComponent), allowMissing: true)
        for url in targets {
            var info = stat()
            guard lstat(url.path, &info) != 0, errno == ENOENT else { throw fault("目标已占用 · " + url.path) }
        }
        guard try TransferReceipt.read(targetMarker) == nil else { throw fault("目标已有传输记录") }
        if let previous {
            guard previous.complete, Set(previous.files) == Set(shot.files),
                  group.allSatisfy({ !$0.digest.isEmpty && previous.sha256[$0.original.lastPathComponent] == $0.digest }) else {
                throw fault("原传输回执与文件不符")
            }
        }
        originals = group
    }

    func checkUndo() throws {
        try checkMembers(in: destination, stem: input.destinationStem, expected: targets.map(\.lastPathComponent))
        try checkMembers(in: dir(shot.folder), stem: shot.stem, expected: shot.files, allowMissing: true)
        for (i, member) in publishedMembers.enumerated() {
            try verifyRename(member, at: member.original, expected: renamedVersions?[i])
        }
        for member in originals {
            var info = stat()
            guard lstat(member.original.path, &info) != 0, errno == ENOENT else { throw fault("原位置已占用") }
        }
        if let retired {
            guard retired.members.count == originals.count else { throw fault("原卷回收记录不完整") }
            for member in retired.members { try member.verify(at: member.location(retired.id)) }
        }
    }

    func verifyRename(_ member: BinMember, at url: URL, expected: BrowseVersion.Member?) throws {
        let file = try PinnedFile(url, allowVideo: shot.isVideo)
        if renameOnly != true { try file.verify(member.stamp, member.digest); return }
        try file.check(member.stamp)
        if let expected {
            var info = stat()
            guard fstatat(file.fd, file.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  BrowseVersion.Member(info) == expected else { throw fault("文件已被修改 · " + url.path) }
        }
    }

    // For an interrupted rename, accept exactly one location per member,
    // with the original inode and bytes. Preflight the *entire* group before
    // undoing any member, even if the changed member is the last sidecar.
    func move(undo: Bool, recheck: () throws -> Void) throws {
        try anchor.prepare(destination)
        guard originals.count == stamps.count else { throw fault("缺少整理核验记录") }
        try checkMembers(in: destination, stem: input.destinationStem, expected: targets.map(\.lastPathComponent), allowMissing: true)
        try checkMembers(in: dir(shot.folder), stem: shot.stem, expected: shot.files, allowMissing: true)
        var pending = [(PinnedFile, PinnedFile, FileStamp)]()
        for (i, (member, target)) in zip(originals, targets).enumerated() {
            let from = try PinnedFile(undo ? target : member.original, allowVideo: shot.isVideo)
            let to = try PinnedFile(undo ? member.original : target, allowVideo: shot.isVideo)
            var info = stat()
            if fstatat(from.fd, from.name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                try verifyRename(member, at: from.url, expected: undo ? renamedVersions?[i] : versions[i])
                guard fstatat(to.fd, to.name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                    throw fault("目标已占用 · " + to.url.path)
                }
                pending.append((from, to, member.stamp))
            } else {
                guard errno == ENOENT else { throw fault("文件暂不可读") }
                try verifyRename(member, at: to.url, expected: nil)
            }
        }
        try recheck()
        for (from, to, stamp) in pending { try from.move(stamp, to: to) }
        for (member, target) in zip(originals, targets) {
            try verifyRename(member, at: undo ? member.original : target, expected: nil)
        }
        try checkMembers(in: undo ? dir(shot.folder) : destination, stem: undo ? shot.stem : input.destinationStem,
                         expected: undo ? shot.files : targets.map(\.lastPathComponent))
    }
}

struct PathBatch: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    let catalog: PathCatalog?
    var moves: [PathMove]
    var canUndo: Bool { moves.contains { $0.complete && !$0.undone } }
    var canResume: Bool { moves.contains { !$0.complete || $0.reversing } }
    var summary: String {
        let done = moves.filter(\.complete).count
        let undone = moves.filter(\.undone).count
        let issues = moves.filter { $0.issue != nil }.count
        return "\(date.formatted()) · 已整理 \(done)/\(moves.count) 组 · 已撤销 \(undone) · 待核对 \(issues)"
    }

    // The immutable selection is written once. Each group has a separate
    // atomic checkpoint so a large batch never rewrites all preceding proofs.
    private func checkpoint(_ folder: URL, _ i: Int) -> URL {
        folder.appendingPathComponent(id.uuidString + "/\(i).json")
    }

    static func history(in folder: URL) -> [PathBatch] {
        let urls = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> PathBatch? in
            guard url.pathExtension == "json", var batch = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url)),
                  url.lastPathComponent == batch.id.uuidString + ".json" else { return nil }
            for index in batch.moves.indices {
                let progress = batch.checkpoint(folder, index)
                if fm.fileExists(atPath: progress.path) {
                    guard let move = try? JSONDecoder().decode(PathMove.self, from: Data(contentsOf: progress)),
                          move.shot.id == batch.moves[index].shot.id, move.targets == batch.moves[index].targets,
                          move.versions == batch.moves[index].versions else { return nil }
                    batch.moves[index] = move
                }
            }
            return batch
        }.sorted { $0.date > $1.date }
    }

    mutating func run(in folder: URL, undo: Bool, limit: Int64, index: PathIndex, flag: StopFlag, isSMB: (String) -> Bool = BrowseDirectory.smbVolume, report: (PathProgress) -> Void = { _ in }) throws {
        try requireLiveLibrary()
        try fm.createDirectory(at: folder.appendingPathComponent(id.uuidString), withIntermediateDirectories: true)
        let plan = folder.appendingPathComponent(id.uuidString + ".json")
        if fm.fileExists(atPath: plan.path) {
            guard let latest = Self.history(in: folder).first(where: { $0.id == id }) else { throw fault("整理记录不可读") }
            self = latest
        } else { try JSONEncoder().encode(self).write(to: plan, options: .withoutOverwriting) }
        // Old checkpoints may already have prepared copies. Reject the entire
        // batch before any receipt writes, cleanup, recovery or undo.
        let folders = Set(moves.flatMap { [$0.shot.folder, $0.destination.path, $0.anchor.path] })
        guard !folders.contains(where: isSMB) else { throw fault(PathScope.smbNotice) }
        var status = PathProgress(self, undo: undo)
        defer { report(status) }
        var lastReport = Date.distantPast
        func send(_ phase: String) {
            guard Date().timeIntervalSince(lastReport) >= 0.2 else { return }
            status.phase = phase
            report(status)
            lastReport = Date()
        }
        var start = 0
        while start < moves.count {
            var end = start
            var bytes: Int64 = 0
            while end < moves.count {
                let size = moves[end].stamps.reduce(Int64(0)) { $0 + $1.size }
                if end > start, bytes + size > limit { break }
                bytes += size
                end += 1
            }
            var ready = [Int]()
            for i in start..<end {
                try flag.checkpoint()
                let reverse = undo || moves[i].reversing
                guard reverse ? (moves[i].complete && !moves[i].undone) : !moves[i].complete else { continue }
                let record = checkpoint(folder, i)
                let before = moves[i]
                defer {
                    status.update(from: before, to: moves[i])
                    send(undo ? "正在撤销" : "正在整理")
                }
                do {
                    moves[i].issue = nil
                    try index.check(moves[i], in: catalog, undo: reverse)
                    let initial = reverse ? !moves[i].reversing : moves[i].originals.isEmpty
                    if reverse {
                        if initial {
                            try moves[i].checkUndo()
                            if moves[i].network != nil {
                                moves[i].network = PathMove.NetworkCopies()
                                moves[i].restored = []
                            }
                        }
                        else if try moves[i].finishRestoredUndo() {
                            try index.check(moves[i], in: catalog, undo: true)
                            try index.record(moves[i])
                            moves[i].undone = true
                            moves[i].reversing = false
                            moves[i].issue = nil
                            try moves[i].save(record)
                            continue
                        }
                        moves[i].reversing = true
                    } else { try moves[i].prepare(flag) }
                    if initial { try index.identify(moves[i], flag: flag) }
                    try moves[i].save(record)
                    try moves[i].begin()
                    if moves[i].copying && (!reverse || moves[i].network != nil) {
                        try moves[i].writeCopies(record, flag: flag)
                    }
                    ready.append(i)
                } catch {
                    moves[i].failed(error, undo: undo)
                    try moves[i].save(record)
                }
            }
            for i in ready {
                try flag.checkpoint()
                let record = checkpoint(folder, i)
                let before = moves[i]
                defer {
                    status.update(from: before, to: moves[i])
                    send(undo ? "正在撤销" : "正在整理")
                }
                do {
                    let reverse = moves[i].reversing
                    let item = moves[i], plan = catalog
                    func recheck() throws { try index.check(item, in: plan, undo: reverse) }
                    try recheck()
                    if item.copying { try moves[i].readback(record, batch: id, flag: flag, recheck: recheck) }
                    else {
                        try item.move(undo: reverse, recheck: recheck)
                        #if LUMA_TESTING
                        try PathMove.afterLocalRename?()
                        #endif
                        if item.renameOnly == true && !reverse {
                            moves[i].renamedVersions = try item.targets.map { url in
                                var info = stat()
                                guard lstat(url.path, &info) == 0, let version = BrowseVersion.Member(info) else {
                                    throw fault("移动后的文件已变化")
                                }
                                return version
                            }
                        }
                    }
                    // A catalog edit during file verification must not acquire
                    // a successful receipt, or trigger a blind reverse rename.
                    try recheck()
                    try index.record(moves[i])
                    try moves[i].publish()
                    moves[i].complete = true
                    moves[i].undone = reverse
                    moves[i].reversing = false
                    moves[i].issue = nil
                } catch {
                    moves[i].failed(error, undo: undo)
                }
                try moves[i].save(record)
            }
            start = end
        }
    }
}
#endif
