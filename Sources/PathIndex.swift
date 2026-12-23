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
    private lazy var analysis = try? SemanticIndex(directory: browser.db.directory)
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
            if let rule = move.rules, !undo, browser.pathRules(source.folder) == rule {
                try browser.preserveRules(rule, at: move.destination)
            }
            guard browser.pathRules(source.folder) == browser.pathRules(destination.folder) else {
                let ai = browser.aiExclusion(source.folder) ?? browser.aiExclusion(destination.folder)
                let kept = browser.exclusion(source.folder) ?? browser.exclusion(destination.folder)
                let reason = [ai.map { "AI 排除目录 " + $0 }, kept.map { "保留本机副本目录 " + $0 }]
                    .compactMap { $0 }.joined(separator: "、")
                throw fault(reason + " 与另一端保护设置不同，请重新扫描")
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
        guard !move.shot.isVideo, move.renameOnly != true else { return }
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
        let after = move.reversing ? move.atOrigin : move.publishedMembers
        let old = move.reversing ? move.output : move.shot
        var new = move.reversing ? move.shot : move.output
        if !new.isVideo {
            if move.renameOnly == true {
                let sourceVersions = move.reversing ? move.renamedVersions ?? [] : move.versions
                guard sourceVersions.count == before.count else { throw fault("缺少原路径版本") }
                let versions = Dictionary(uniqueKeysWithValues: zip(before.map { $0.original.lastPathComponent }, sourceVersions))
                let prior = browser.db.owner { browser.db.identities.cached[old.id] }
                let priorShot = old.browsed(prior, onSMB: { _ in false }, member: { versions[$0] })
                new = new.browsed(nil)
                if let proof = priorShot.evidence {
                    new.evidence = try move.rebased(proof, before: before, after: after, source: old)
                }
                if let from = priorShot.browseVersion?.key, let to = new.browseVersion?.key {
                    try browser.db.owner {
                        try browser.db.identities.renameLocalSelection(from, to: to, files: [new.folder] + new.files)
                    }
                }
            } else {
                new = new.browsed(nil).identified(nil, checkGroup: true)
                guard new.matches(after) else { throw fault("复核整理后的照片身份失败") }
            }
            if let frame = new.frameVersion { try analysis?.renameOrigin(from: old.id, to: new.id, frame: frame) }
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
            if job.relocate(old: old, new: new, sameInode: move.renameOnly == true, members: Array(zip(before, after))) {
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
    func rebased(_ proof: PhotoEvidence, before: [BinMember], after: [BinMember], source: Shot) throws -> PhotoEvidence {
        var primary: PhotoEvidence?
        var others = [String: PhotoEvidence]()
        for (prior, next) in zip(before, after) {
            let name = prior.original.lastPathComponent
            let main = name == source.photoName
            var info = stat()
            guard let p = main ? proof : proof.companions?[name], p.stamp == prior.stamp,
                  lstat(next.original.path, &info) == 0, let v = BrowseVersion.Member(info), v.stamp == prior.stamp else {
                throw fault("移动后的文件身份已变化")
            }
            let updated = PhotoEvidence(digest: p.digest, stamp: p.stamp, changeSeconds: v.seconds,
                                        changeNanos: v.nanos, capture: p.capture, jpegFrame: p.jpegFrame,
                                        discrepancy: p.discrepancy, sharedSize: p.sharedSize)
            if main { primary = updated } else { others[next.original.lastPathComponent] = updated }
        }
        guard var result = primary else { throw fault("缺少主照片") }
        if !others.isEmpty { result.companions = others }
        return result
    }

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
    mutating func relocate(old: Shot, new: Shot, sameInode: Bool, members: [(BinMember, BinMember)]) -> Bool {
        func moved(_ member: BinMember) -> BinMember {
            if sameInode, let pair = members.first(where: { $0.0.original == member.original && $0.0.stamp == member.stamp }) {
                return BinMember(original: pair.1.original, stamp: member.stamp, digest: member.digest)
            }
            return members.first { $0.0 == member }?.1 ?? member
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
