#if LUMA2
import Foundation

extension PathMove {
    struct CopyReservation: Codable {
        let target: URL
        let device: dev_t
        let inode: ino_t
        let birth: Int
        let nanos: Int

        init(_ target: URL, _ held: stat) {
            self.target = target
            device = held.st_dev
            inode = held.st_ino
            birth = held.st_birthtimespec.tv_sec
            nanos = held.st_birthtimespec.tv_nsec
        }

        // Recovery reopens only the reserved inode, for append only. Verify
        // the source version and every byte already present before writing.
        func resume(_ pinned: PinnedFile, from member: BinMember, flag: StopFlag) throws -> FileStamp {
            try requireLiveLibrary()
            guard target == pinned.url else { throw fault("中断写入的目标已变化") }
            let fd = openat(pinned.fd, pinned.name, O_RDWR | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw fault("无法复核中断写入的目标") }
            let out = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? out.close() }
            func checked() throws -> stat {
                var held = stat(), path = stat()
                guard fstat(fd, &held) == 0, held.st_mode & S_IFMT == S_IFREG, held.st_nlink == 1,
                      held.st_dev == device, held.st_ino == inode,
                      held.st_birthtimespec.tv_sec == birth, held.st_birthtimespec.tv_nsec == nanos,
                      fstatat(pinned.fd, pinned.name, &path, AT_SYMLINK_NOFOLLOW) == 0,
                      path.st_dev == device, path.st_ino == inode, held.st_size <= member.stamp.size
                else { throw fault("中断写入的目标身份或大小不符") }
                return held
            }
            let prefix = try checked()
            try member.verify(at: member.original)
            let source = try FileHandle(forReadingFrom: member.original)
            defer { try? source.close() }
            var count: Int64 = 0
            while count < member.stamp.size {
                try flag.checkpoint()
                let stop = count < prefix.st_size ? prefix.st_size : member.stamp.size
                try autoreleasepool {
                    let size = Int(min(2 * 1024 * 1024, stop - count))
                    guard let block = try source.read(upToCount: size), !block.isEmpty else { throw fault("来源文件不完整") }
                    if count < prefix.st_size {
                        guard try out.read(upToCount: block.count) == block else { throw fault("中断写入的文件前缀已变化") }
                    } else {
                        let now = try checked()
                        guard now.st_size == count, count != prefix.st_size ||
                            (now.st_mtimespec.tv_sec == prefix.st_mtimespec.tv_sec &&
                             now.st_mtimespec.tv_nsec == prefix.st_mtimespec.tv_nsec) else { throw fault("续写目标已变化") }
                        try out.write(contentsOf: block)
                    }
                    count += Int64(block.count)
                }
            }
            if count > prefix.st_size {
                try out.synchronize()
                var times = [timeval(), timeval(tv_sec: member.stamp.seconds, tv_usec: Int32(member.stamp.nanos / 1000))]
                gettimeofday(&times[0], nil)
                guard futimes(fd, &times) == 0 else { throw fault("无法保留文件时间") }
            }
            let stamp = try FileStamp(checked())
            guard stamp.size == member.stamp.size, try FileStamp.read(member.original) == member.stamp else {
                throw fault("续写时文件已变化")
            }
            try pinned.verify(stamp, member.digest)
            return stamp
        }
    }

    func save(_ record: URL) throws {
        try JSONEncoder().encode(self).write(to: record, options: .atomic)
    }

    var aiExcluded: Bool { shot.isVideo || shot.inheritedAIExclusion == true || previous?.aiExcluded == true }
    var sourceMarker: URL { dir(shot.folder).appendingPathComponent(TransferReceipt.name(shot.stem)) }
    var targetMarker: URL { destination.appendingPathComponent(TransferReceipt.name(input.destinationStem)) }
    private var destinationReceipt: TransferReceipt? {
        // An inode-preserving move supplies no new content proof. Older
        // checkpoints must still recognize the receipt they already issued.
        if renameOnly == true && (previous == nil || preservesReceipt == true) { return previous }
        let day = shot.isVideo ? archiveDay : nil
        var receipt = TransferReceipt(files: targets.map(\.lastPathComponent), complete: true, attempt: token,
                                      aiExcluded: aiExcluded, videoDay: day)
        for (url, member) in zip(targets, originals) { receipt.sha256[url.lastPathComponent] = member.digest }
        return receipt
    }

    // Publication restored the original receipt (possibly no receipt) and
    // then removed the pending marker. A crash between those operations or
    // before the final checkpoint must not claim the old receipt as a new one.
    func finishRestoredUndo() throws -> Bool {
        guard reversing, try TransferReceipt.read(sourceMarker) == previous else { return false }
        let pending = try TransferReceipt.read(targetMarker)
        if let pending {
            guard !pending.complete, pending.attempt == token, pending.files == targets.map(\.lastPathComponent)
            else { return false }
        }
        guard originals.count == shot.files.count else { throw fault("缺少原件核验记录") }
        try checkMembers(in: dir(shot.folder), stem: shot.stem, expected: shot.files, source: true)
        guard atOrigin.count == originals.count else { throw fault("原件恢复不完整") }
        for member in atOrigin { try verifyRename(member, at: member.original, expected: nil) }
        for url in targets {
            let pinned = try PinnedFile(url, allowVideo: shot.isVideo)
            var info = stat()
            guard fstatat(pinned.fd, pinned.name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                throw fault("撤销后归档位置已变化")
            }
        }
        if copying {
            guard let reversed, reversed.members == (network?.members ?? copies), reversed.retained == atOrigin,
                  try JSONDecoder().decode(BinEntry.self, from: Data(contentsOf: reversed.manifest(BinEntry.directory))) == reversed
            else { throw fault("撤销回收记录已变化") }
            for member in reversed.members { try member.verify(at: member.location(reversed.id)) }
        }
        if pending != nil { try removeMarker(targetMarker) }
        return true
    }

    // Both Mac readers and NAS job_input reject pending transfer receipts.
    // A retry may only take over the same attempt, never another writer's.
    func begin() throws {
        try anchor.prepare(destination)
        let from = reversing ? targetMarker : sourceMarker
        let to = reversing ? sourceMarker : targetMarker
        let old = reversing ? destinationReceipt : previous
        let existing = try TransferReceipt.read(from)
        let other = try TransferReceipt.read(to)
        if let reservation, fm.fileExists(atPath: reservation.target.path) {
            guard existing?.attempt == token, existing?.complete == false, existing?.files == (reversing ? targets.map(\.lastPathComponent) : shot.files),
                  other?.attempt == token, other?.complete == false, other?.files == (reversing ? shot.files : targets.map(\.lastPathComponent))
            else { throw fault("中断写入的回执已变化") }
        }
        guard other == nil || other?.attempt == token else { throw fault("目标已有其他传输记录") }
        if let existing, existing.attempt != token || existing.complete {
            guard existing.complete, existing == old else { throw fault("原传输回执已变化") }
        } else if existing == nil, old != nil, other?.attempt != token {
            throw fault("原传输回执已丢失")
        }
        func reserve(_ url: URL, _ files: [String], _ existing: TransferReceipt?) throws {
            if existing?.attempt == token && existing?.complete == false { return }
            let pending = TransferReceipt(files: files, attempt: token)
            try JSONEncoder().encode(pending).write(to: url, options: existing == nil ? .withoutOverwriting : .atomic)
        }
        try reserve(to, reversing ? shot.files : targets.map(\.lastPathComponent), other)
        try reserve(from, reversing ? targets.map(\.lastPathComponent) : shot.files, existing)
    }

    // An unsupported exclusive rename (notably SMB) must not leave a
    // complete, untouched source invisible. Never unlock a split group.
    func releaseUnmoved() throws {
        guard !originals.isEmpty else { return }
        let from = reversing ? targetMarker : sourceMarker
        let to = reversing ? sourceMarker : targetMarker
        let leaving = reversing ? publishedMembers : originals
        let arriving = reversing ? originals.map(\.original) : targets
        for url in arriving {
            var info = stat()
            guard lstat(url.path, &info) != 0, errno == ENOENT else { return }
        }
        for member in leaving { try PinnedFile(member.original, allowVideo: shot.isVideo).check(member.stamp) }
        if let pending = try TransferReceipt.read(from), pending.attempt == token, !pending.complete {
            if let prior = reversing ? destinationReceipt : previous {
                try JSONEncoder().encode(prior).write(to: from, options: .atomic)
            } else { try removeMarker(from) }
        }
        if let pending = try TransferReceipt.read(to), pending.attempt == token, !pending.complete {
            try removeMarker(to)
        }
    }

    func publish() throws {
        let from = reversing ? targetMarker : sourceMarker
        let to = reversing ? sourceMarker : targetMarker
        for url in [from, to] {
            guard let receipt = try TransferReceipt.read(url), !receipt.complete, receipt.attempt == token else {
                throw fault("整理回执已变化")
            }
        }
        let receipt = reversing ? previous : destinationReceipt
        if let receipt {
            try JSONEncoder().encode(receipt).write(to: to, options: .atomic)
        } else { try removeMarker(to) }
        try removeMarker(from)
        #if LUMA_TESTING
        if reversing && CommandLine.arguments.dropFirst().first == "--path-undo-interruption" { _exit(91) }
        #endif
    }

    private func removeMarker(_ marker: URL) throws {
        let stamp = try FileStamp.read(marker)
        guard try TransferReceipt.read(marker)?.attempt == token,
              try FileStamp.read(marker) == stamp, unlink(marker.path) == 0 else { throw fault("无法更新整理回执") }
    }

    mutating func copy(_ member: BinMember, to url: URL, record: URL, flag: StopFlag) throws -> BinMember {
        try PinnedFile(member.original, allowVideo: shot.isVideo).check(member.stamp)
        var stamp: FileStamp?
        let pinned = try PinnedFile(url, allowVideo: shot.isVideo)
        let digest: Data
        if let reservation, fm.fileExists(atPath: url.path) {
            stamp = try reservation.resume(pinned, from: member, flag: flag)
            digest = member.digest
        } else {
            digest = try streamHash(member.original, to: url, pinned: pinned, reserved: { held in
                reservation = CopyReservation(url, held)
                try save(record)
            }, created: { stamp = $0 }, traffic: { _, _ in
                #if LUMA_TESTING
                if CommandLine.arguments.dropFirst().first == "--path-prefix-interruption" { _exit(91) }
                #endif
                try flag.checkpoint()
            })
        }
        guard let stamp, digest == member.digest else { throw fault("复制时源文件已变化") }
        #if LUMA_TESTING
        if CommandLine.arguments.dropFirst().first == "--path-copy-interruption" { _exit(91) }
        #endif
        reservation = nil
        return BinMember(original: url, stamp: stamp, digest: digest)
    }

    mutating func writeCopies(_ record: URL, flag: StopFlag) throws {
        let leaving = reversing ? copies : originals
        let arriving = reversing ? originals.map(\.original) : targets
        let written = reversing ? restored?.count ?? 0 : copies.count
        guard leaving.count == arriving.count, written <= arriving.count else { throw fault("整理清单不完整") }
        for i in written..<leaving.count {
            let copied = try copy(leaving[i], to: arriving[i], record: record, flag: flag)
            if reversing { restored?.append(copied) }
            else { copies.append(copied) }
            try save(record)
        }
        if network != nil { try stageRecycle(leaving, record: record, flag: flag) }
    }

    mutating func readback(_ record: URL, batch: UUID, flag: StopFlag, recheck: () throws -> Void) throws {
        guard copies.count == originals.count else { throw fault("缺少整组回读证据") }
        if let network {
            try publishNetwork(network, record: record, batch: batch, flag: flag, recheck: recheck)
            return
        }
        if reversed == nil {
            try checkMembers(in: destination, stem: input.destinationStem, expected: targets.map(\.lastPathComponent))
            for member in copies {
                try flag.checkpoint()
                try member.verify(at: member.original)
            }
        }
        try recheck()
        if reversing {
            guard let retired else { throw fault("缺少原卷回收记录") }
            if fm.fileExists(atPath: retired.manifest(BinEntry.directory).path) { try retired.restore() }
            for member in originals { try member.verify(at: member.original) }
            if reversed == nil {
                reversed = BinEntry(members: copies, retained: originals, pathBatch: batch)
                try save(record)
            }
            try reversed?.storeForMove()
        } else {
            if retired == nil {
                try checkMembers(in: dir(shot.folder), stem: shot.stem, expected: shot.files, source: true)
                retired = BinEntry(members: originals, retained: copies, pathBatch: batch)
                try save(record)
            }
            try retired?.storeForMove()
        }
    }
}

private extension BinEntry {
    // A crash may interrupt BinEntry.store after it has saved the manifest
    // and moved a prefix. Validate the manifest and both copies before retry.
    func storeForMove() throws {
        let url = manifest(Self.directory)
        guard fm.fileExists(atPath: url.path) else { return try store() }
        guard try JSONDecoder().decode(Self.self, from: Data(contentsOf: url)) == self else { throw fault("回收记录已变化") }
        for member in retained { try member.verify(at: member.original) }
        var pending = [BinMember]()
        for member in members {
            if fm.fileExists(atPath: member.location(id).path) {
                try member.verify(at: member.location(id))
            } else {
                try member.verify(at: member.original)
                pending.append(member)
            }
        }
        for member in pending {
            let target = member.location(id)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PinnedFile(member.original, allowVideo: true).move(member.stamp, to: PinnedFile(target, allowVideo: true))
        }
    }
}
#endif
