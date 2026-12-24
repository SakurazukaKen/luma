#if LUMA2
import Foundation

// Keep only the current rating heads. The next paired pull is the authority
// after sleep, a lost connection, an undo or a replay.
final class RatedDownloads {
    struct Request {
        let versions: Set<UUID>
        var ready: Date
        var historical: Bool = false
    }

    // LocalIndex only attaches cached evidence when the current file stamps
    // still match. Compare the indexed group, never open an original here.
    static func covers(_ remote: Shot, with local: Shot) -> Bool {
        guard let proof = local.evidence, proof.stamp != nil,
              let members = remote.sharedDigests, members[remote.main] == proof.digest else { return false }
        var input = BatchInput(photo: remote, rating: 0)
        if remote.stem != local.stem { input.outputStem = local.stem }
        return remote.files.allSatisfy { name in
            let mapped = input.destinationName(name)
            guard local.files.contains(mapped), let digest = members[name] else { return false }
            if mapped == local.main { return proof.digest == digest }
            return proof.companions?[mapped]?.digest == digest
        }
    }

    // A legacy receipt can suppress a redundant download. It never grants
    // permission to upload, remove a file, or create a new transfer proof.
    static func previouslyReceived(_ remote: Shot, local: Shot, corrections: PhotoCorrections) -> Bool {
        guard local.browseID != nil, let digest = corrections.sharedDigest(remote),
              corrections.previousIdentity(local) == digest,
              let name = local.photoName, name == remote.photoName,
              let members = remote.sharedDigests, members[name] == digest,
              let frame = corrections.previousCopies.frameVersion(local), frame == remote.frameVersion,
              local.paired == remote.paired, !local.paired || local.jpg == remote.jpg else { return false }
        // BrowseVersion pins the primary and paired JPEG only. No assumption
        // about sidecars absent from that snapshot.
        return remote.files.allSatisfy { $0 == name || (local.paired && $0 == local.jpg) }
    }
    static func available(_ target: URL) -> Int64? {
        var volume = target
        while volume.path != "/" && !fm.fileExists(atPath: volume.path) { volume.deleteLastPathComponent() }
        guard let values = try? volume.resourceValues(forKeys: [.volumeIsLocalKey, .volumeAvailableCapacityKey]),
              values.volumeIsLocal == true, let free = values.volumeAvailableCapacity else { return nil }
        return Int64(free)
    }

    struct InsufficientSpace: Error {
        static func matches(_ error: Error) -> Bool {
            if error is Self { return true }
            let issue = error as NSError
            if issue.domain == NSPOSIXErrorDomain { return issue.code == ENOSPC }
            return issue.domain == NSCocoaErrorDomain && issue.code == NSFileWriteOutOfSpaceError
        }
    }

    static func reserve(_ bytes: Int64, on folder: URL, available: (URL) -> Int64?) throws {
        let minimum = Int64(LibrarySettings().minimumFreeGB) * 1_000_000_000
        guard let free = available(folder), free - minimum >= bytes else { throw InsufficientSpace() }
    }

    var history: (cursor: UUID?, versions: Set<UUID>)?
    // The cursor authorizes work and is deliberately cleared on every pull.
    // Keep the last complete plan visible until its replacement is ready.
    var requests = [String: Request]()
    private(set) var alreadyLocal = Set<String>()
    private var planScope: (root: String, target: String, service: String?)?

    func publish(_ next: [String: Request], state: LibraryCheckpoint, target: String,
                 alreadyLocal: Set<String> = []) {
        planScope = (state.root, target, state.ratingService)
        requests = next
        self.alreadyLocal = alreadyLocal
    }

    func showsPlan(_ state: LibraryCheckpoint?, settings: LibrarySettings, root: String, target: String) -> Bool {
        guard let planScope, let state, state.revoked != true, state.ratingMode == .automatic,
              state.root == root, state.ratingService == planScope.service,
              settings.receiveRated, settings.source == root, settings.destination == target else { return false }
        return planScope.root == root && planScope.target == target
    }
    var spaceRequired: Int?
    var archives = [String: Set<UUID>]()
    var cursor: String?
    var pairing: String?
    var wakeup: DispatchWorkItem?
}

extension Browser {
    func receiveRatedOriginals(uploads: [String: Shot]? = nil) {
        let upload = uploads.flatMap { readyUpload($0) }
        if let upload, upload.historical != true {
            enqueue(upload)
        } else if let download = readyDownload() {
            if let id = download.items.first?.photo.evidence?.digest {
                // A failed group cannot spin on loadMac() or starve the next group.
                transfers.rated.requests[id]?.ready = transfers.clock().addingTimeInterval(30)
            }
            enqueue(download)
        } else if let upload {
            enqueue(upload)
        }
    }

    func readyDownload(preparing cursor: String? = nil) -> TransferJob? {
        let queue = transfers.rated
        let settings = LibrarySettings()
        guard !holds.holds(.ratings), settings.receiveRated, settings.source == root, settings.destination == target.path,
              let state = sharedCheckpoint, state.cursor == (cursor ?? queue.cursor),
              state.root == root, state.ratingsReconciled == true, state.ratingMode == .automatic,
              state.revoked != true, !singlePhoto, !macLoading, scanning == nil,
              (pairedSync == nil || cursor != nil), pairedRetry == nil, !pendingRatingCheck,
              copying == nil, !transfers.busy, !transfers.waiting.contains(where: canStart) else { return nil }
        let now = transfers.clock()
        var earliest: Date?
        var next = [String: RatedDownloads.Request]()
        var alreadyLocal = Set<String>()
        var candidate: BatchInput?
        var historical = true
        // A completed receipt covers the exact shared group at the time of
        // transfer. A later NAS companion or a replaced local primary must
        // go back through transfer planning and readback.
        let copies = Dictionary(uniqueKeysWithValues: mac.managedPhotos.map { ($0.id, $0) })
        let pendingSizes = copyCheck == nil ? Set<Int64>() : Set(copies.values.compactMap {
            $0.browseID == nil ? nil : $0.transferSize
        })
        var complete = [String: [String: String]]()
        var interrupted = [String: TransferJob]()
        // A manual batch may already have delivered some (but not all)
        // groups. Judge each verified group independently of its trigger.
        for job in transfers.jobs where job.route == .download && job.source == root && job.destination == target.path {
            if job.automatic == true, let id = job.items.first?.photo.evidence?.digest,
               interrupted[id] == nil, !job.complete { interrupted[id] = job }
            for item in job.items {
                let shot = item.photo
                guard let id = shot.evidence?.digest, complete[id] == nil,
                      let proof = job.photoProof(for: shot), let copy = copies[proof.destinationID],
                      copy.browseVersion?.primary.stamp == proof.copy,
                      let group = job.proofs[shot.id],
                      group.allSatisfy({ copy.files.contains($0.destination.lastPathComponent) }) else { continue }
                complete[id] = shot.sharedDigests
            }
        }
        let ratings = RatingSnapshot(db)
        let exclusions = effectiveExclusions
        for shot in library {
            guard let id = ratings.corrections.sharedDigest(shot), shot.sharedDigests != nil,
                  let versions = db.identities.version[id], let stars = ratings.knownStars(shot), stars > 0,
                  queue.archives[id] != versions, complete[id] != shot.sharedDigests, next[id] == nil,
                  !exclusions.excludesAutomatic(shot, into: settings.destination) else { continue }
            if let local = combined.local.copies(id).lazy.compactMap({ copies[$0.id] }).first(where: {
                (ratings.corrections.sharedDigest($0) == id && RatedDownloads.covers(shot, with: $0)) ||
                RatedDownloads.previouslyReceived(shot, local: $0, corrections: ratings.corrections)
            }) {
                // A location link is not a transfer or a deletion receipt.
                alreadyLocal.insert(id)
                if db.locations[shot.id] != local.id && exclusion(local.folder) == nil {
                    do { try db.link(shot.id, local.id) }
                    catch { transfers.status = "本地原片关联失败 · " + error.localizedDescription }
                }
                continue
            }
            let request = queue.requests[id].flatMap { $0.versions == versions ? $0 : nil }
                ?? RatedDownloads.Request(versions: versions, ready:
                    versions.compactMap { transfers.ratingDeadlines[$0] }.max() ?? now.addingTimeInterval(10),
                    historical: queue.history.map { versions.isSubset(of: $0.versions) } ?? false)
            next[id] = request
            if let previous = interrupted[id], previous.ratingVersions == versions,
               (previous.retryCount ?? 0) >= 3 || previous.finished ||
                holds.holds(previous.taskQueue, id: previous.groupKey(shot.id)) { continue }
            if holds.holds(request.historical ? .historical : .download, id: "download:" + id) { continue }
            if request.ready > now {
                earliest = min(earliest ?? request.ready, request.ready)
            } else if !pendingSizes.isEmpty && (shot.transferSize.map(pendingSizes.contains) ?? true) {
                // Let the current local identity scan finish before reading
                // those same files again in a transfer.
                earliest = min(earliest ?? .distantFuture, now.addingTimeInterval(2))
            } else if candidate == nil || (historical && !request.historical) {
                historical = request.historical
                candidate = BatchInput(photo: shot, rating: stars)
            }
        }
        transfers.ratingDeadlines = transfers.ratingDeadlines.filter { $0.value > now }
        queue.publish(next, state: state, target: settings.destination, alreadyLocal: alreadyLocal)
        queue.spaceRequired = nil
        queue.wakeup?.cancel()
        if let earliest {
            let work = DispatchWorkItem { [weak self] in self?.pollPairedLibrary() }
            queue.wakeup = work
            DispatchQueue.main.asyncAfter(deadline: .now() + earliest.timeIntervalSince(now), execute: work)
        }
        guard online, let candidate, let id = candidate.photo.evidence?.digest, let request = next[id] else { return nil }
        guard (transfers.volumes.available(target) ?? 0) >= Int64(settings.minimumFreeGB) * 1_000_000_000 else {
            PreviewBudget.refresh()
            queue.spaceRequired = settings.minimumFreeGB
            transfers.status = "自动接收已暂停 · 本机可用空间不足 " + String(settings.minimumFreeGB) + " GB"
            return nil
        }
        var job = TransferJob(route: .download, source: root, destination: target.path, items: [candidate])
        job.automatic = true
        job.historical = request.historical
        job.ratingVersions = request.versions
        if let retry = interrupted[id] {
            job.id = retry.id
            if retry.ratingVersions == request.versions { job.retryCount = retry.retryCount }
        }
        return job
    }

    // Run after readback, before the first final rename. A Web clear can
    // arrive while the transfer worker is holding the writer lock.
    func confirmRatedDownload(_ task: TransferJob, item: BatchInput, folder: URL, available: (URL) -> Int64?) throws {
        guard let id = item.photo.evidence?.digest, let version = task.ratingVersions,
              let (cursor, pairing, peer) = db.owner({ () -> (String, String, () throws -> MacRatingDevice?)? in
                  guard let cursor = transfers.rated.cursor, let pairing = transfers.rated.pairing,
                        sharedCheckpoint?.cursor == cursor else { return nil }
                  return (cursor, pairing, ratingPeer)
              }), let device = try peer(), device.pairingID == pairing else { throw CancellationError() }
        let result = try device.call("ratings.check", [
            "cursor": cursor, "location": String(item.photo.id.dropFirst(task.source.count + 1)),
            "photo": id, "versions": version.map(\.uuidString).sorted(), "expectedStars": item.rating
        ])
        guard result["current"] as? Bool == true else { throw fault("评分或图库已变化，等待重新核对") }
        let settings = LibrarySettings()
        guard settings.receiveRated, settings.source == task.source, settings.destination == task.destination else {
            throw fault("自动接收已关闭或目录改变")
        }
        try RatedDownloads.reserve(0, on: folder, available: available)
        try db.owner {
            guard root == task.source, sharedCheckpoint?.cursor == cursor, !singlePhoto,
                  sharedRatingMode == .automatic, sharedCheckpoint?.revoked != true,
                  exclusion(item.photo.folder) == nil, exclusion(folder.path) == nil,
                  db.knownStars(item.photo) == item.rating,
                  db.identities.corrections.sharedDigest(item.photo) == id else { throw CancellationError() }
            try db.identities.confirmRating(id, stars: item.rating, version: version, shared: true)
        }
    }
}
#endif
