#if LUMA2
import Foundation

extension PathMove {
    func save(_ record: URL) throws {
        try JSONEncoder().encode(self).write(to: record, options: .atomic)
    }

    var aiExcluded: Bool { shot.isVideo || shot.inheritedAIExclusion == true || previous?.aiExcluded == true }
    var sourceMarker: URL { dir(shot.folder).appendingPathComponent(TransferReceipt.name(shot.stem)) }
    var targetMarker: URL { destination.appendingPathComponent(TransferReceipt.name(input.destinationStem)) }
    private var destinationReceipt: TransferReceipt {
        let day = shot.isVideo ? destination.deletingLastPathComponent().lastPathComponent : nil
        var receipt = TransferReceipt(files: targets.map(\.lastPathComponent), complete: true, attempt: token,
                                      aiExcluded: aiExcluded, videoDay: day)
        for (url, member) in zip(targets, originals) { receipt.sha256[url.lastPathComponent] = member.digest }
        return receipt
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
        guard other == nil || other?.attempt == token else { throw fault("目标已有其他传输记录") }
        if let existing, existing.attempt != token || existing.complete {
            guard let old, existing.complete, existing.files == old.files, existing.sha256 == old.sha256,
                  existing.aiExcluded == old.aiExcluded, existing.attempt == old.attempt else { throw fault("原传输回执已变化") }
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
    }

    private func removeMarker(_ marker: URL) throws {
        let stamp = try FileStamp.read(marker)
        guard try TransferReceipt.read(marker)?.attempt == token,
              try FileStamp.read(marker) == stamp, unlink(marker.path) == 0 else { throw fault("无法更新整理回执") }
    }

    mutating func writeCopies(_ record: URL, flag: StopFlag) throws {
        for i in copies.count..<originals.count {
            let member = originals[i]
            try PinnedFile(member.original, allowVideo: shot.isVideo).check(member.stamp)
            let url = targets[i]
            var stamp: FileStamp?
            let pinned = try PinnedFile(url, allowVideo: shot.isVideo)
            let digest = try streamHash(member.original, to: url, pinned: pinned, created: { stamp = $0 }, traffic: { _, _ in try flag.checkpoint() })
            guard let stamp, digest == member.digest else { throw fault("复制时源文件已变化") }
            copies.append(BinMember(original: url, stamp: stamp, digest: digest))
            try save(record)
        }
    }

    mutating func readback(_ record: URL, batch: UUID, flag: StopFlag) throws {
        guard copies.count == originals.count else { throw fault("缺少整组回读证据") }
        if reversed == nil {
            try checkMembers(in: destination, stem: input.destinationStem, expected: targets.map(\.lastPathComponent))
            for member in copies {
                try flag.checkpoint()
                try member.verify(at: member.original)
            }
        }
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
