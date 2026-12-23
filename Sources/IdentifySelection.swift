import Foundation

#if LUMA2
extension RatingSnapshot {
    // Historical digests can constrain a fresh read, never replace it.
    func priorFrame(_ shot: Shot) -> String? {
        guard let version = shot.browseVersion, let proof = cached[shot.id],
              proof.stamp == version.primary.stamp,
              !shot.paired || shot.jpg.flatMap({ proof.companions?[$0]?.stamp }) == version.jpeg?.stamp else {
            return corrections.previousCopies.frameVersion(shot)
        }
        var prior = shot
        prior.evidence = proof
        return prior.frameVersion
    }
}

extension Shot {
    func identifiedForAction(flag: StopFlag? = nil, onSMB: (String) -> Bool = BrowseDirectory.smbVolume,
                             previous: RatingSnapshot? = nil) throws -> Shot {
        guard needsIdentity else { return self }
        var photo = autoreleasepool { identified(nil, checkGroup: true, flag: flag) }
        guard let proof = photo.evidence, photo.frameVersion != nil,
              (proof.companions?.count ?? 0) == files.count - 1,
              let verified = browseVersion?.verified(photo, onSMB: onSMB, flag: flag, priorFrame: previous?.priorFrame(self)) else {
            throw fault(main + " 已变化或暂时不可读，请刷新")
        }
        photo.browseVersion = verified
        return photo
    }
}
#endif

extension Browser {
    // Resolve only the groups an explicit action needs. Selection, filtering
    // and single-photo ratings never enter this path.
    func withIdentified(_ photos: [Shot], perform: @escaping ([Shot]) -> Void = { _ in },
                        unavailable: (() -> Void)? = nil) {
        #if LUMA2
        let missing = photos.filter { $0.browseID != nil }
        guard !missing.isEmpty else { perform(photos); return }
        let selection = current?.cacheID, results = resultGeneration, generation = macGeneration
        let source = root, destination = target, previous = RatingSnapshot(db)
        toast("正在读取所选照片…")
        DispatchQueue.global(qos: .userInitiated).async {
            let checked = Result {
                var verified = [String: Shot]()
                for shot in missing {
                    verified[shot.cacheID] = try shot.identifiedForAction(previous: previous)
                }
                return verified
            }
            DispatchQueue.main.async { [self] in
                guard source == root, destination == target, results == resultGeneration,
                      generation == macGeneration, selection == current?.cacheID,
                      !macLoading, scanning == nil else { unavailable?(); return }
                do {
                    let verified = try checked.get()
                    try db.index(Array(verified.values), receipts: photoReceipts(transfers.jobs))
                    func resolved(_ shot: Shot) -> Shot { verified[shot.cacheID] ?? shot }
                    library = library.map(resolved)
                    mac.photos = mac.photos.map(resolved)
                    byDate = Dictionary(grouping: library, by: \.date)
                    macDays = Dictionary(grouping: mac.photos, by: \.date)
                    list = list.map(resolved)
                    for i in history.indices {
                        let entry = history[i]
                        // Another copy can share this edit without promoting
                        // it. Follow the journal actually moved by index().
                        let photo = verified[entry.shot.cacheID]
                        let promoted = db.identities.corrections.confirmed[entry.edit.photo]
                        guard photo != nil || promoted != nil else { continue }
                        let edit = promoted.map { entry.edit.assigned(to: $0) } ?? entry.edit
                        history[i] = UndoEntry(photo ?? entry.shot, edit, batch: entry.batch)
                        history[i].expected = entry.expected
                    }
                    recount()
                    updateInspector()
                    needsDisplay = true
                    perform(photos.map(resolved))
                } catch {
                    unavailable?()
                    toast(error.localizedDescription)
                }
            }
        }
        #else
        perform(photos)
        #endif
    }
}

#if LUMA2
extension Browser {
    // Visit only the exact versions a user edited. A receipt-only local
    // copy grants no directory access. It must still be in the active
    // read-only projection and pass the same full verification as a selection.
    func verifiedRatingEdits(flag: StopFlag, includePrevious: Bool) throws -> [Shot] {
        let (pending, path, previous, local) = db.owner {
            (db.identities.pendingLocal, root, RatingSnapshot(db), mac)
        }
        guard !pending.isEmpty else { return [] }
        let settings = LibrarySettings()
        let corrections = previous.corrections
        let copies = corrections.previousCopies
        let allowed = Set(([path] + settings.localRoots).filter { !$0.isEmpty && $0 != "/" }.map(BrowseDirectory.pinnedPath))
        var limited = [String: Shot]()
        if includePrevious, settings.source == path, copies.source == path,
           let target = settings.previousTarget(), target == copies.target {
            for shot in local.photos where local.previousOnly.contains(shot.id) { limited[shot.id] = shot }
        }
        var identified = [Shot]()
        for (key, files) in pending {
            try flag.checkpoint()
            guard let folder = files.first, !folder.split(separator: "/").contains(".."),
                  let group = assemble([[""] + files.dropFirst()], root: folder).first,
                  group.files == Array(files.dropFirst()),
                  group.files.allSatisfy({ validMember($0, stem: group.stem) }) else { continue }
            let shot: Shot
            if allowed.excludingFolder(BrowseDirectory.pinnedPath(folder)) != nil {
                shot = group.browsed(nil)
            } else if let existing = limited[group.id], existing.files == group.files,
                      existing.folder == folder, copies.digest(existing) != nil {
                shot = existing
            } else { continue }
            guard shot.browseID == key || corrections.ratingKey(shot, pending: pending) == key,
                  let photo = try? shot.identifiedForAction(flag: flag, previous: previous),
                  corrections.sharedDigest(photo) != nil else { continue }
            if let frame = copies.frameVersion(shot), photo.frameVersion != frame { continue }
            identified.append(photo)
        }
        try flag.checkpoint()
        return identified
    }

    func prepareSharedEdits(_ remote: Set<String>, flag: StopFlag, includePrevious: Bool = false) throws {
        guard !remote.isEmpty else { return }
        let scope = db.owner { (root, macGeneration, [root] + LibrarySettings().localRoots) }
        let edits = try verifiedRatingEdits(flag: flag, includePrevious: includePrevious)
        try db.owner {
            guard scope.0 == root, scope.1 == macGeneration,
                  [root] + LibrarySettings().localRoots == scope.2, !flag.value else { throw CancellationError() }
            try promoteRatingEdits(edits, matching: remote)
        }
    }

    func promoteRatingEdits(_ edits: [Shot], matching remote: Set<String>) throws {
        let matched = edits.filter {
            guard let digest = db.identities.corrections.sharedDigest($0) else { return false }
            return remote.contains(digest)
        }
        guard !matched.isEmpty else { return }
        try db.index(matched, receipts: photoReceipts(transfers.jobs))
        if scanning == nil {
            recount()
            if filter.usesRating || filter == .ratingConflict || photoSearch.usesRating {
                rebuild(current?.id, at: index, preserveView: true)
            }
        }
    }
}
#endif
