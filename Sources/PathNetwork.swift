#if LUMA2
import Foundation

extension PathMove {
    #if LUMA_TESTING
    static var beforeNetworkRetirement: (() throws -> Void)?
    #endif
    // On SMB neither hard links nor RENAME_EXCL are reliable. Create both
    // destinations exclusively in the write pass, including the recovery copy
    // on the original volume. No source is removed until both groups verify.
    struct NetworkCopies: Codable {
        var id = UUID()
        var members = [BinMember]()
    }

    mutating func stageRecycle(_ leaving: [BinMember], record: URL, flag: StopFlag) throws {
        guard let progress = network, progress.members.count <= leaving.count else { throw fault("回收记录异常") }
        for i in progress.members.count..<leaving.count {
            let member = leaving[i]
            let target = member.location(progress.id)
            let folder = target.deletingLastPathComponent()
            for path in [folder.deletingLastPathComponent(), folder] {
                if mkdir(path.path, 0o700) != 0 && errno != EEXIST { throw fault("无法创建回收站") }
                guard try volumeDevice(path) == member.stamp.device else { throw fault("回收站必须位于原卷") }
            }
            let saved = try copy(member, to: target, record: record, flag: flag)
            network?.members.append(BinMember(original: member.original, stamp: saved.stamp, digest: saved.digest))
            try save(record)
        }
    }

    mutating func publishNetwork(_ recycle: NetworkCopies, record: URL, batch: UUID,
                                 flag: StopFlag, recheck: () throws -> Void) throws {
        try requireLiveLibrary()
        let leaving = reversing ? copies : originals
        let arriving = reversing ? atOrigin : copies
        guard arriving.count == leaving.count, recycle.members.count == leaving.count,
              let first = arriving.first, let source = leaving.first else { throw fault("缺少整组回读证据") }
        try checkMembers(in: first.original.deletingLastPathComponent(), stem: reversing ? shot.stem : input.destinationStem,
                         expected: arriving.map { $0.original.lastPathComponent })
        let entry = (reversing ? reversed : retired) ??
            BinEntry(id: recycle.id, members: recycle.members, retained: arriving, pathBatch: batch)
        guard entry.id == recycle.id, entry.members == recycle.members, entry.retained == arriving,
              entry.pathBatch == batch else { throw fault("回收清单已变更") }
        try entry.validate()
        let directory = BinEntry.directory
        let manifest = entry.manifest(directory)
        let recorded = fm.fileExists(atPath: manifest.path)
        if recorded { try entry.requireManifest(in: directory) }
        try checkMembers(in: source.original.deletingLastPathComponent(), stem: reversing ? input.destinationStem : shot.stem,
                         expected: leaving.map { $0.original.lastPathComponent }, allowMissing: recorded)
        var pending = [(PinnedFile, BinMember)]()
        for i in leaving.indices {
            try flag.checkpoint()
            let from = leaving[i], to = arriving[i], backup = recycle.members[i]
            guard backup.original == from.original, backup.digest == from.digest, to.digest == from.digest else {
                throw fault("回收副本归属不符")
            }
            try to.verify(at: to.original)
            try backup.verify(at: backup.location(entry.id))
            let pinned = try PinnedFile(from.original, allowVideo: shot.isVideo)
            var info = stat()
            if recorded && fstatat(pinned.fd, pinned.name, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT { continue }
            try pinned.verify(from.stamp, from.digest)
            pending.append((pinned, from))
        }
        try recheck()
        #if LUMA_TESTING
        try Self.beforeNetworkRetirement?()
        #endif
        if !recorded {
            if reversing { reversed = entry } else { retired = entry }
            try save(record)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(entry).write(to: manifest, options: .withoutOverwriting)
        }
        try entry.requireManifest(in: directory)
        for (copy, saved) in zip(arriving, recycle.members) {
            try PinnedFile(copy.original, allowVideo: true).check(copy.stamp)
            try PinnedFile(saved.location(entry.id), allowVideo: true).check(saved.stamp)
        }
        // A sidecar editor may have restored mtime during the group checks.
        // Rehash immediately before unlinking each individually pinned member.
        for (pinned, original) in pending {
            try pinned.verify(original.stamp, original.digest)
            try pinned.remove(original.stamp)
        }
        if reversing, let retired {
            // Only the exact old recovery copies are consumed by restoration.
            // The archived group remains recoverable in the new manifest.
            if fm.fileExists(atPath: retired.manifest(directory).path) {
                try retired.requireManifest(in: directory)
                for member in retired.members {
                    let url = member.location(retired.id)
                    var info = stat()
                    if lstat(url.path, &info) != 0 && errno == ENOENT { continue }
                    try member.verify(at: url)
                    try PinnedFile(url, allowVideo: true).remove(member.stamp)
                }
                try retired.finishRestore(in: directory)
            } else { try retired.requireManifest(in: directory.appendingPathComponent("Restored")) }
        }
    }
}
#endif
