#if LUMA2
import Foundation

// A preview and its persisted batch must refer to the same designated
// catalog. Lightroom may update its contents between any two operations.
struct PathCatalog: Codable {
    let url: URL?
    private let stamp: FileStamp?

    init(_ url: URL?) {
        self.url = url
        stamp = url.flatMap { try? FileStamp.read($0) }
    }

    func verify() throws {
        guard url == Lightroom.selectedCatalog() else { throw fault("Lightroom 指定目录已切换，请重新预览") }
        guard let url else { return }
        guard let stamp, let current = try? FileStamp.read(url),
              stamp.device == current.device, stamp.inode == current.inode,
              stamp.birth == current.birth, stamp.birthNanos == current.birthNanos else {
            throw fault("Lightroom 目录不可用或已替换，请重新预览")
        }
    }
}

// All I/O runs on the maintenance queue. The rating journal and the two
// browser inventories have a single owner on the main thread.
final class PathIndex {
    let browser: Browser
    private var reader: ArchiveCatalog?
    private var jobs = [UUID: TransferJob]()
    private var byPath = [String: Set<UUID>]()
    private var updates = [String: Shot]()
    private lazy var shared = try? SharedLibrary(browser.db.url)

    init(_ browser: Browser) {
        self.browser = browser
        for job in TransferJob.history() {
            jobs[job.id] = job
            for group in job.proofs.values {
                for proof in group {
                    byPath[proof.source.path, default: []].insert(job.id)
                    byPath[proof.destination.path, default: []].insert(job.id)
                }
            }
        }
    }

    func check(_ move: PathMove, in plan: PathCatalog?, undo: Bool) throws {
        guard let plan else { throw fault("缺少 Lightroom 目录核对记录，请重新预览") }
        try plan.verify()
        let catalog = plan.url
        let source = move.shot
        guard source.validTransferGroup, move.stamps.count == source.files.count,
              move.targets.allSatisfy({ source.validTransferMember($0.lastPathComponent, stem: move.input.destinationStem) }),
              !isRecyclePath(move.destination.path) else { throw fault("整理清单无效") }
        let destination = move.output
        let cached = try browser.db.owner {
            guard browser.exclusion(source.folder) == browser.exclusion(destination.folder),
                  browser.aiExclusion(source.folder) == browser.aiExclusion(destination.folder) else {
                throw fault("跨越排除规则，保留原位置")
            }
            if browser.hasNAS, source.folder == browser.root || source.folder.hasPrefix(browser.root + "/") {
                guard browser.sharedCheckpoint?.revoked != true else { throw fault("设备已撤销") }
            }
            guard Lightroom.selectedCatalog() == catalog, browser.mac.requestedCatalog == nil || browser.mac.requestedCatalog == catalog else {
                throw fault("Lightroom 指定目录已变化，请重新预览")
            }
            return browser.mac.catalogData[source.id] != nil || browser.mac.catalogData[destination.id] != nil
        }
        if let catalog {
            let from: ArchiveCatalog.Reference?, to: ArchiveCatalog.Reference?
            do {
                let active = try reader ?? ArchiveCatalog(catalog)
                reader = active
                (from, to) = try active.references(from: undo ? destination : source, to: undo ? source : destination)
            } catch { throw fault("Lightroom 目录不可用或正在更新，请稍后核对") }
            guard from != .ambiguous && to != .ambiguous else { throw fault("Lightroom 主照片引用有歧义，请核对目录") }
            guard to == nil else { throw fault("Lightroom 目标位置已有引用，请核对目录") }
            guard from == nil else { throw fault("Lightroom 已登记，当前插件无法更新并回读引用") }
        }
        if cached { throw fault("Lightroom 已有引用记录，请刷新图库后核对") }
    }

    func identify(_ move: PathMove, flag: StopFlag) throws {
        guard !move.shot.isVideo else { return }
        let source = move.reversing ? move.output : move.shot
        let checked = source.browsed(nil).identified(nil, checkGroup: true, flag: flag)
        guard checked.matches(move.reversing ? move.publishedMembers : move.originals) else {
            throw fault("原片身份或配对文件已变化")
        }
        // Promote a provisional browsing rating while the path, stamps and
        // exact frame still match its journal key.
        try browser.db.owner { try browser.db.index([checked], receipts: photoReceipts(browser.transfers.jobs)) }
    }

    func record(_ move: PathMove) throws {
        let before = move.reversing ? move.publishedMembers : move.originals
        let after = move.reversing ? move.originals : move.publishedMembers
        let old = move.reversing ? move.output : move.shot
        var new = move.reversing ? move.shot : move.output
        if !new.isVideo {
            new = new.browsed(nil).identified(nil, checkGroup: true)
            guard new.matches(after) else { throw fault("复核整理后的照片身份失败") }
            new.inheritedAIExclusion = move.aiExcluded
            if move.shot.sharedDigests != nil {
                guard let shared else { throw fault("无法打开离线图库") }
                new.sharedRevision = nil
                new.sharedDigests = Dictionary(uniqueKeysWithValues: after.map { ($0.original.lastPathComponent, $0.digest.base64EncodedString()) })
                try shared.relocate(old.id, to: new, verified: before)
            }
            try browser.db.owner {
                let db = browser.db
                try db.index([new], receipts: photoReceipts(browser.transfers.jobs))
                try db.identities.moveCorrections(from: old, to: new)
                for (remote, local) in db.locations where remote == old.id || local == old.id {
                    try db.link(remote == old.id ? new.id : remote, local == old.id ? new.id : local)
                }
            }
            updates[old.id] = new
        }
        let affected = Set(before.flatMap { byPath[$0.original.path] ?? [] })
        for id in affected {
            guard var job = jobs[id] else { continue }
            if job.relocate(old: old, new: new, members: Array(zip(before, after))) {
                try job.save()
                jobs[id] = job
            }
        }
    }

    func finish() {
        let keep = browser.current?.id
        browser.transfers.refresh()
        guard !updates.isEmpty else { return }
        func replace(_ shots: inout [Shot]) {
            let existing = Set(shots.map(\.id))
            shots = shots.compactMap { shot in
                guard let moved = updates[shot.id] else { return shot }
                return existing.contains(moved.id) ? nil : moved
            }
        }
        replace(&browser.library)
        replace(&browser.mac.photos)
        for (old, new) in updates {
            if let bytes = browser.mac.bytes.removeValue(forKey: old) { browser.mac.bytes[new.id] = bytes }
        }
        browser.mac.sortPhotos()
        browser.macDays = Dictionary(grouping: browser.mac.photos, by: \.date)
        browser.macDates = browser.macDays.keys.sorted(by: >)
        browser.byDate = Dictionary(grouping: browser.library, by: \.date)
        browser.dates = browser.byDate.keys.sorted(by: >)
        browser.db.present = Set(browser.mac.photos.map(\.id))
        browser.recount()
        browser.refreshBackupStates()
        browser.rebuild(keep.flatMap { updates[$0]?.id ?? $0 }, at: browser.index, preserveView: true)
    }
}

extension PathMove {
    var output: Shot {
        let names = targets.map(\.lastPathComponent)
        if shot.isVideo {
            return Shot(folder: destination.path, stem: input.destinationStem, files: names, raw: nil, jpg: nil,
                        id: "video:" + targets[0].path, format: shot.format, date: "")
        }
        var new = assemble([[""] + names], root: destination.path)[0]
        new.date = String(destination.lastPathComponent.dropFirst(2)).replacingOccurrences(of: "-", with: "")
        return new
    }

    var publishedMembers: [BinMember] {
        if copying { return copies }
        return zip(targets, originals).map { BinMember(original: $0.0, stamp: $0.1.stamp, digest: $0.1.digest) }
    }
}

private extension TransferJob {
    // Rebind only exact verified copies. A different inode at the historical
    // path must never acquire old import, download or card-cleanup authority.
    mutating func relocate(old: Shot, new: Shot, members: [(BinMember, BinMember)]) -> Bool {
        func moved(_ member: BinMember) -> BinMember {
            members.first { $0.0 == member }?.1 ?? member
        }
        var changed = false
        for i in items.indices {
            let shot = items[i].photo
            guard let group = try? verifiedMembers(shot) else { continue }
            let mapped = group.map { proof in
                let src = moved(proof.localSource), dst = moved(proof.savedCopy)
                return Proof(source: src.original, destination: dst.original, original: src.stamp, copy: dst.stamp,
                             digest: proof.digest, sourceDigest: proof.sourceDigest)
            }
            guard mapped != group, !mapped.contains(where: { $0.source == $0.destination }) else { continue }
            if shot.id == old.id, new.id != old.id, proofs[new.id] != nil { continue }
            let source = shot.id == old.id ? new : shot
            var updated = self
            updated.items[i] = BatchInput(photo: source, rating: items[i].rating, catalogDate: items[i].catalogDate,
                                          bytes: items[i].bytes, video: items[i].video)
            updated.proofs[shot.id] = nil
            updated.proofs[source.id] = mapped
            var movedProofs = updated.pathProofs ?? [:]
            movedProofs[shot.id] = nil
            movedProofs[source.id] = mapped.first { $0.source.lastPathComponent == source.transferName }
            updated.pathProofs = movedProofs
            if updated.reused.remove(shot.id) != nil { updated.reused.insert(source.id) }
            if updated.localCopies?.removeValue(forKey: shot.id) != nil { updated.localCopies?[source.id] = mapped.first?.destinationID }
            guard (try? updated.verifiedMembers(source)) != nil else { continue }
            self = updated
            changed = true
        }
        return changed
    }
}
#endif
