#if LUMA2
import Foundation

extension Set where Element == String {
    // The local scanner canonicalizes /tmp and /var/folders, while settings
    // and receipts may retain the original macOS spelling.
    func excludesAutomaticFolder(_ path: String) -> Bool {
        if excludingFolder(path) != nil { return true }
        let pinned = safeParentPath(path)
        if pinned != path { return excludingFolder(pinned) != nil }
        if path.hasPrefix("/private/tmp/") || path.hasPrefix("/private/var/folders/") {
            return excludingFolder(String(path.dropFirst("/private".count))) != nil
        }
        return false
    }

    // Automatic transfers must respect both ends. Planning only uses known
    // metadata. The worker checks the resolved directory again before writing.
    func excludesAutomatic(_ shot: Shot, into base: String, catalogDate: String? = nil) -> Bool {
        guard !isEmpty else { return false }
        if excludesAutomaticFolder(shot.folder) || excludesAutomaticFolder(base) { return true }
        guard let day = shot.indexedCaptureDay ?? catalogDate.flatMap(canonicalDate) else { return false }
        return excludesAutomaticFolder(base + "/" + String(day.prefix(4)) + "/" + day)
    }

    func excludesAutomatic(_ job: TransferJob) -> Bool {
        job.automatic == true && job.items.contains {
            excludesAutomatic($0.photo, into: job.destination, catalogDate: $0.catalogDate)
        }
    }
}

extension Browser {
    func stopExcludedAutomaticTransfer() {
        guard let active = transfers.active,
              let current = transfers.jobs.first(where: { $0.id == active }),
              effectiveExclusions.excludesAutomatic(current) else { return }
        copying?.stop()
    }

    // Only user-managed roots participate. A prior-version receipt,
    // catalog path or detached identity never authorizes a new upload.
    func localRatingPhotos(excluding remote: Set<String>, flag: StopFlag, early: Set<String> = []) throws -> [String: Shot] {
        let (local, snapshot, exclusions, destination) = db.owner { (mac, RatingSnapshot(db), effectiveExclusions, root) }
        let roots = Set(LibrarySettings().localRoots.filter { !$0.isEmpty && $0 != "/" }.map(BrowseDirectory.pinnedPath))
        var result = [String: Shot]()
        for var shot in local.managedPhotos {
            try flag.checkpoint()
            guard let proof = snapshot.cached[shot.id], !remote.contains(proof.digest),
                  result[proof.digest] == nil,
                  roots.excludingFolder(BrowseDirectory.pinnedPath(shot.folder)) != nil,
                  shot.browseVersion?.primary.matches(proof) == true || shot.evidence == proof else { continue }
            shot.evidence = proof
            guard !exclusions.excludesAutomatic(shot, into: destination, catalogDate: local.catalogData[shot.id]?.main(shot)?.date),
                  let digest = snapshot.corrections.sharedDigest(shot),
                  snapshot.current[digest] != nil || early.contains(shot.frameVersion ?? "") else { continue }
            result[digest] = shot
        }
        return result
    }

    func ratedOriginalsEdited(_ edits: [RatingChange]) {
        let manager = transfers
        let deadline = manager.clock().addingTimeInterval(10)
        // A verified browse edit is later promoted with the same operation
        // ID. Neither promotion nor a receipt restarts its ten-second wait.
        for edit in edits where edit.field == nil && manager.ratingDeadlines[edit.id] == nil {
            manager.ratingDeadlines[edit.id] = deadline
        }
        if let id = manager.active, let job = manager.jobs.first(where: { $0.id == id }),
           job.automatic == true, let item = job.items.first,
           db.knownStars(item.photo) == 0, !isEarlyUpload(item.photo) { copying?.stop() }
    }

    func isEarlyUpload(_ photo: Shot, policy: AnalysisAccess? = nil) -> Bool {
        guard let frame = photo.frameVersion, transfers.earlyFrames.contains(frame),
              let access = policy ?? (try? currentAnalysisAccess()) else { return false }
        return access.allows(photo)
    }

    func canUpload(_ item: BatchInput, destination: String, policy: AnalysisAccess? = nil) -> Bool {
        guard !singlePhoto, root == destination,
              !effectiveExclusions.excludesAutomatic(item.photo, into: destination, catalogDate: item.catalogDate),
              sharedCheckpoint?.revoked != true, let digest = db.identities.corrections.sharedDigest(item.photo)
        else { return false }
        if isEarlyUpload(item.photo, policy: policy) { return true }
        guard sharedRatingMode == .automatic, !holds.holds(.ratings),
              let versions = transfers.uploadHeads[digest]?.versions, db.identities.version[digest] == versions,
              let rating = db.knownStars(item.photo), (1...5).contains(rating) else { return false }
        return true
    }

    // Called only after a protected paired exchange, including on wake and
    // reconnect. The wakeup asks for another merge before touching originals.
    func readyUpload(_ photos: [String: Shot], policy: AnalysisAccess? = nil) -> TransferJob? {
        let manager = transfers
        manager.uploadWakeup?.cancel()
        let now = manager.clock()
        let exclusions = effectiveExclusions
        for var job in manager.jobs where job.automatic == true && job.resumePending == true &&
                manager.active != job.id && (job.route == .backup ? job.destination : job.source) == root {
            guard let item = job.items.first, exclusions.excludesAutomatic(job) ||
                (db.knownStars(item.photo) == 0 && !isEarlyUpload(item.photo, policy: policy)) else { continue }
            job.resumePending = false
            job.ratingWithdrawn = true
            do {
                try job.save()
                manager.jobs = manager.jobs.map { $0.id == job.id ? job : $0 }
                manager.waiting.removeAll { $0.id == job.id }
                manager.retries[job.id] = nil
            } catch { manager.status = "取消同步待重试 · " + error.localizedDescription }
        }
        var next = [String: (versions: Set<UUID>, ready: Date)]()
        var earliest: Date?
        var candidates = [(BatchInput, Int)]()
        for (photo, shot) in photos {
            guard !exclusions.excludesAutomatic(shot, into: root, catalogDate: mac.catalogData[shot.id]?.main(shot)?.date) else { continue }
            if isEarlyUpload(shot, policy: policy) {
                candidates.append((BatchInput(photo: shot, rating: db.knownStars(shot) ?? 0,
                                              catalogDate: mac.catalogData[shot.id]?.main(shot)?.date), 0))
                continue
            }
            guard let versions = db.identities.version[photo], let stars = db.knownStars(shot),
                  (1...5).contains(stars) else { continue }
            let prior = manager.uploadHeads[photo].flatMap { $0.versions == versions ? $0.ready : nil }
            let ready = prior ?? versions.compactMap { manager.ratingDeadlines[$0] }.max() ?? now.addingTimeInterval(10)
            next[photo] = (versions, ready)
            if ready > now {
                earliest = min(earliest ?? ready, ready)
                continue
            }
            let historical = (try? db.identities.ratingOrigins(photo).allSatisfy { $0.initial }) ?? true
            candidates.append((BatchInput(photo: shot, rating: stars, catalogDate: mac.catalogData[shot.id]?.main(shot)?.date),
                               historical ? 2 : 1))
        }
        // Download planning still needs elapsed local deadlines after a
        // long transfer. Only prune here if that planner is disabled.
        if !LibrarySettings().receiveRated {
            manager.ratingDeadlines = manager.ratingDeadlines.filter { $0.value > now }
        }
        manager.uploadHeads = next
        if let earliest {
            let work = DispatchWorkItem { [weak self] in self?.pollPairedLibrary() }
            manager.uploadWakeup = work
            DispatchQueue.main.asyncAfter(deadline: .now() + earliest.timeIntervalSince(now), execute: work)
        }
        guard !candidates.isEmpty, !manager.busy, !manager.waiting.contains(where: canStart), copying == nil,
              !singlePhoto, online, LibrarySettings().source == root, sharedCheckpoint?.revoked != true else { return nil }
        var previous = [String: TransferJob]()
        for job in manager.jobs where job.route == .backup && job.destination == root {
            for item in job.items {
                guard let digest = item.photo.evidence?.digest, previous[digest] == nil,
                      job.photoProof(for: item.photo) != nil || job.resumePending == true || job.automatic == true else { continue }
                previous[digest] = job
            }
        }
        for (item, priority) in candidates.sorted(by: { $0.1 < $1.1 }) {
            guard canUpload(item, destination: root, policy: policy), let id = item.photo.evidence?.digest else { continue }
            if holds.holds(.upload, id: "upload:" + id) { continue }
            if var job = previous[id] {
                guard job.automatic == true, job.resumePending == true || job.ratingWithdrawn == true,
                      (job.retryCount ?? 0) < 3, !holds.holds(.upload, id: job.groupKey(item.photo.id)), job.source == target.path,
                      job.items.first?.photo.id == item.photo.id, job.items.first?.photo.files == item.photo.files,
                      job.items.first?.photo.frameVersion == item.photo.frameVersion else { continue }
                job.items = [item]
                job.ratingWithdrawn = nil
                job.historical = priority == 2
                return job
            }
            return TransferJob(route: .backup, source: target.path, destination: root, items: [item],
                               automatic: true, historical: priority == 2)
        }
        return nil
    }
}
#endif
