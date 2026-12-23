#if LUMA2
import Foundation

struct MacRatingReport {
    var sent = 0
    var unmatched = 0
    var conflicts = 0

    var summary: String {
        let time = Date().formatted(date: .omitted, time: .shortened)
        var text = "\(time) 已核对 · 送达 \(sent) 条"
        if unmatched > 0 { text += " · 待匹配 \(unmatched) 组" }
        if conflicts > 0 { text += " · 冲突 \(conflicts) 组" }
        return text
    }
}

extension Browser {
    // Snapshot only the current grant. Never infer permission to read an old
    // destination from a transfer path or to read a single photo's siblings.
    func previousRatings() -> [String: Int] {
        let settings = LibrarySettings()
        guard let target = settings.previousTarget() else { return [:] }
        let copies = db.owner { db.identities.corrections.previousCopies }
        guard copies.source == settings.source, copies.target == target else { return [:] }
        return copies.agreedStars
    }

    // Active browse journals can predate loading their day or the receipts.
    // Even an unverified local clear vetoes an initial historical import.
    func preparePreviousRatings(_ known: Set<String>, flag: StopFlag) throws {
        guard !known.isEmpty else { return }
        let previous = previousRatings()
        guard !previous.isEmpty else { return }
        let snapshot = db.owner { RatingSnapshot(db) }
        let copies = snapshot.corrections.previousCopies
        let candidates = previous.filter { known.contains($0.key) && snapshot.current[$0.key] == nil }
        guard !candidates.isEmpty, let source = copies.source, let target = copies.target else { return }
        // The previous version can still be running. A newer clear, a
        // revoked link or a changed receipt invalidates the loaded value.
        let fresh = PreviousCopies.receipts(directory: db.directory, root: source, target: target).agreedStars
        let initial = candidates.filter { fresh[$0.key] == $0.value }
        // Yield the main queue between small commits. Recheck for user
        // edits inside each commit, including clears entered mid-import.
        let keys = initial.keys.sorted()
        for start in stride(from: 0, to: keys.count, by: 64) {
            try flag.checkpoint()
            let batch = keys[start...].prefix(64)
            try db.owner {
                let ids: PhotoIdentities = db.identities
                guard root == source, ids.corrections.previousCopies.target == target,
                      !singlePhoto, !flag.value else { throw CancellationError() }
                var blocked = Set(ids.corrections.detached.keys.map(\.digest))
                for (key, files) in ids.pendingLocal {
                    if key.hasPrefix("local:receipt:") { blocked.insert(String(key.dropFirst("local:receipt:".count))) }
                    if let folder = files.first, let shot = assemble([[""] + files.dropFirst()], root: folder).first,
                       let photo = copies.digest(shot, historical: true) { blocked.insert(photo) }
                }
                let allowed = batch.filter { !blocked.contains($0) && ids.version[$0] == nil }
                if !allowed.isEmpty {
                    let scores = Dictionary(uniqueKeysWithValues: allowed.map { ($0, initial[$0]!) })
                    try ids.prepareSharing(Set(allowed), legacy: db.legacy.positiveStars, previous: scores)
                }
            }
        }
    }

    // All network and original reads run on the worker. Only projecting
    // committed events and capturing immutable state enter the editor queue.
    func exchangeStars(_ device: LibraryDevice, protection: ProtectionPage, flag: StopFlag,
                       validate: @escaping () throws -> Void = {}) throws -> MacRatingReport {
        let settings = LibrarySettings()
        let path = settings.source
        let excluded = db.owner { holds.ratingHolds }
        try db.owner {
            guard !holds.holds(.ratings) else { throw CancellationError() }
            guard !singlePhoto, !path.isEmpty, path == root else { throw CancellationError() }
            try db.index([], receipts: photoReceipts(transfers.jobs))
            try db.identities.prepareSharing([], legacy: [:])
            if let prior = try db.identities.ratingService(), prior != device.serviceID { throw DeviceFailure.identity }
            try db.identities.selectRatingService(device.serviceID)
        }
        var matched = Set<String>(), refresh = false, report = MacRatingReport()
        defer {
            db.owner {
                if refresh, root == path, scanning == nil { rebuild(current?.id, at: index, preserveView: true) }
            }
        }
        try db.exchange(device, flag: flag, accepts: { matched.contains($0) && !excluded.contains($0) }, protection: protection,
                        beforeSending: validate, stream: .stars, afterPull: { [self] in
            try validate()
            let edits = try verifiedRatingEdits(flag: flag, includePrevious: true)
            let previous = previousRatings()
            let snapshot = db.owner { RatingSnapshot(db) }
            var candidates = Set(previous.keys.filter { snapshot.current[$0] == nil })
            candidates.formUnion(edits.compactMap(snapshot.corrections.sharedDigest))
            let journal = try SyncJournal(db.url)
            var pending = Set<String>()
            while !flag.value {
                let batch = try journal.pendingRatings(where: { _ in true }, flag: flag, stream: .stars)
                if batch.isEmpty { break }
                pending.formUnion(batch.map { $0.0.photo })
            }
            let roots = Set(([path] + settings.localRoots).filter { !$0.isEmpty && $0 != "/" }.map(BrowseDirectory.pinnedPath))
            if !pending.isEmpty {
                let shared = db.owner { library }
                for shot in shared where shot.sharedDigests != nil {
                    if let digest = snapshot.corrections.sharedDigest(shot), pending.contains(digest) { candidates.insert(digest) }
                }
                for (location, proof) in snapshot.cached where pending.contains(proof.digest) {
                    guard roots.excludingFolder(BrowseDirectory.pinnedPath(location)) != nil,
                          snapshot.corrections.detached[PhotoCopy(path: location, digest: proof.digest)] == nil else { continue }
                    candidates.insert(proof.digest)
                }
                // A new rating of an unrated old copy can already have been
                // verified just before a disconnect. Its receipt still proves
                // scope on restart. Never turn the legacy zero into an edit.
                let copies = snapshot.corrections.previousCopies
                if copies.source == path, let target = settings.previousTarget(), copies.target == target {
                    let linked = db.owner { mac.knownSourceIdentities }
                    candidates.formUnion(pending.intersection(linked))
                }
            }
            candidates.subtract(snapshot.corrections.detached.keys.map(\.digest))
            let sorted = candidates.sorted()
            for start in stride(from: 0, to: sorted.count, by: 256) {
                try flag.checkpoint()
                try validate()
                let request = Array(sorted[start...].prefix(256))
                let response = try device.call("ratings.match", ["photos": request, "protection": protection.stamp])
                if response["state"] as? String == "changed" { throw RatingExchangeInterrupted.protection }
                if response["state"] as? String == "offline" { throw fault("NAS 暂不可用，评分已保留") }
                guard response["state"] as? String == "ok", let known = response["known"] as? [String],
                      known == request.filter(Set(known).contains) else { throw DeviceFailure.incompatible }
                matched.formUnion(known)
            }
            try validate()
            report.unmatched = candidates.count - matched.count
            try db.owner { try promoteRatingEdits(edits, matching: matched) }
            try preparePreviousRatings(matched, flag: flag)
        }) { [self] page, cursor in
            guard root == path, !singlePhoto, !flag.value else { throw CancellationError() }
            refresh = try receiveSharedRatings(page, after: cursor, stream: .stars) || refresh
            report.sent += page.receipts.filter { $0.status == "accepted" }.count
        }
        try flag.checkpoint()
        let states = db.owner { db.identities.current }
        report.conflicts = matched.union(previousRatings().keys).filter { states[$0]?.conflict != nil }.count
        return report
    }
}
#endif
