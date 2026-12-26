#if LUMA2
import Foundation

private struct PairedDevice: LibraryDevice {
    let peer: MacRatingDevice
    let validate: () throws -> Void
    var serviceID: String { peer.serviceID }
    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        try validate()
        let result = try peer.call(operation, payload)
        try validate()
        return result
    }
}

extension Browser {
    @objc func resumePairedLibrary() {
        pairedRetry?.cancel()
        pairedRetry = nil
        pairedFailures = 0
        pollPairedLibrary()
        resumeTransfers()
    }

    private func retryPairedLibrary() {
        let retry = DispatchWorkItem { [weak self] in
            self?.pairedRetry = nil
            self?.pollPairedLibrary()
        }
        pairedRetry = retry
        let delay = min(30, 1 << min(5, pairedFailures))
        pairedFailures += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delay), execute: retry)
    }

    // Only an invalidation travels over the long poll. Read all actual
    // changes via the protected sync path, including after a wake or re-pair.
    private func watchRatings(_ device: MacRatingDevice, root path: String, people: Bool, sets: Bool) {
        guard !watchingRatings, !singlePhoto, root == path, sharedCheckpoint?.revoked != true,
              sharedCheckpoint?.ratingMode != .off, let library = db.identities.ratingLibrary else { return }
        let peer = ratingPeer, url = db.url
        let paused = holds.holds(.ratings), manual = !holds.holds(.manual)
        guard !paused || manual else { return }
        let stream: RatingStream = paused ? .marks : manual ? .all : .stars
        let cursor = try? db.identities.ratingCursor(stream: stream)
        let setsCursor = try? db.photoSetCursor(photoSetLibraryID)
        watchingRatings = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let changed: Bool?
            do {
                guard try peer()?.pairingID == device.pairingID else { throw CancellationError() }
                var request = ["library": library.uuidString.lowercased()]
                request["cursor"] = cursor?.uuidString
                if stream != .all { request["scope"] = stream.rawValue }
                if manual && sets { request["sets"] = setsCursor?.uuidString ?? "" }
                if manual && people { request["people"] = try SyncJournal(url).peopleCheckpoint().cursor ?? "" }
                changed = try device.call("ratings.watch", request)["changed"] as? Bool
            } catch DeviceFailure.unauthorized { changed = true }
            catch { changed = nil }
            DispatchQueue.main.async {
                guard let self else { return }
                self.watchingRatings = false
                guard self.root == path, let changed else { return }
                if changed || self.holds.holds(.ratings) != paused || self.holds.holds(.manual) == manual {
                    if self.checkingProtection { self.pendingRatingCheck = true }
                    else { self.pollPairedLibrary() }
                } else {
                    self.watchRatings(device, root: path, people: people, sets: sets)
                }
            }
        }
    }

    private func checkOriginals() {
        guard !checkingMount, sharedCheckpoint != nil, sharedCheckpoint?.revoked != true else { return }
        checkingMount = true
        let path = root, mount = transfers.volumes.mount, service = sharedCheckpoint?.ratingService
        // A stale SMB mount can block access(2) for longer than a sync cycle.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let actual = mount(path)
            DispatchQueue.main.async {
                guard let self else { return }
                self.checkingMount = false
                let readable = OriginalMount.matches(actual, service: service, path: path)
                guard self.root == path, self.sharedCheckpoint != nil, self.sharedCheckpoint?.revoked != true, self.online != readable else { return }
                self.online = readable
                self.status = readable ? "来源已连接" : "原片离线"
                if !self.searching { self.updateAvailability() }
                self.needsDisplay = true
                if readable { self.resumeTransfers(); self.receiveRatedOriginals() }
            }
        }
    }

    // Keep the current browser usable while the paired service catches up.
    // Original availability is checked separately by the file reader.
    func pollPairedLibrary(forPeople: Bool = false) {
        guard !singlePhoto, !root.isEmpty, LibrarySettings().source == root, !macLoading,
              !checkingProtection, sharedSync == nil, resultSync == nil, scanning == nil,
              ratingExchange == nil, !clearingAnalysis, !clearingPoseCache else { return }
        let path = root, peer = ratingPeer, grant = macRatingGrant, flag = StopFlag()
        let started = RatingChange.now
        let priority = !folderPath.isEmpty ? priorityFolder(under: root) : current?.folder ??
            prefs.string(forKey: lastKey).map { ($0 as NSString).deletingLastPathComponent }
        let mount = transfers.volumes.mount
        checkOriginals()
        guard pairedRetry == nil else { return }
        let eventsOnly = copying != nil
        // A manual upload owns a fixed list of source files and verifies its
        // own destinations. It does not use the shared inventory cursor.
        let peopleUpload = forPeople && eventsOnly && !transfers.busy && transfers.jobs.contains {
            $0.id == transfers.active && $0.route == .backup && $0.automatic != true && $0.destination == path
        }
        let uploadID = transfers.active
        if !eventsOnly { transfers.rated.cursor = nil }
        checkingProtection = true
        resultProgress = ""
        pairedSync = flag
        DispatchQueue.global(qos: .utility).async { [self] in
            var message = "", retry = false, denied = false
            var paired: MacRatingDevice?
            var watch = false, watchPeople = false, watchSets = false
            var reconciled: String?
            var archives = [String: Set<UUID>]()
            var early = Set<String>()
            var uploads = [String: Shot]()
            defer {
                DispatchQueue.main.async { [self] in
                    checkingProtection = false
                    pairedSync = nil
                    let refresh = sharedSync === flag
                    if refresh {
                        // load() publishes the new checkpoint and its copies asynchronously.
                        publishingPeopleInventory = root == path && !singlePhoto
                        sharedSync = nil
                    }
                    guard root == path else { return }
                    if denied {
                        transfers.rated.requests.removeAll()
                        online = false
                        stopSemanticAnalysis()
                        peopleAccessChanged()
                    }
                    if !eventsOnly && !retry && !denied && !flag.value {
                        if transfers.rated.pairing != paired?.pairingID {
                            transfers.rated.requests.removeAll()
                        }
                        transfers.rated.cursor = reconciled
                        transfers.rated.pairing = paired?.pairingID
                        transfers.rated.archives = archives
                    }
                    if refresh || denied { load(checkShared: false) }
                    else {
                        // Search and the full manager may both be waiting for a
                        // rating-only poll to release the inventory reader.
                        resumePeopleAfterSync()
                    }
                    if retry { retryPairedLibrary() }
                    else { pairedFailures = 0 }
                    if !message.isEmpty || refresh || sharedRatingMessage.contains("待重试") { sharedRatingMessage = message }
                    nextTask()
                    if pendingRatingCheck && !denied && !retry {
                        pendingRatingCheck = false
                        pollPairedLibrary()
                    } else if let paired, !denied && !retry {
                        if watch || watchPeople || watchSets { watchRatings(paired, root: path, people: watchPeople, sets: watchSets) }
                        if !eventsOnly && !flag.value && (watch || !early.isEmpty) {
                            transfers.earlyFrames = early
                            receiveRatedOriginals(uploads: uploads)
                        }
                    }
                }
            }
            do {
                guard let device = try peer() else { return }
                let shared = try SharedLibrary(db.url)
                let saved = try shared.protection(), state = try shared.checkpoint()
                guard saved?.revokedPairing != device.pairingID else {
                    message = "设备已撤销，请重新配对"
                    return
                }
                paired = device
                guard saved == nil || saved?.service == device.serviceID && saved?.root == path,
                      state == nil || state?.root == path &&
                        (state?.ratingService == nil || state?.ratingService == device.serviceID) else {
                    throw DeviceFailure.identity
                }
                // A grant from the earlier stars-only client identifies this
                // exact database, source and device even when SMB is absent.
                let known = saved?.service == device.serviceID || state?.ratingService == device.serviceID ||
                    grant?.pairing == device.pairingID
                let key = OriginalMount.key(device.serviceID, path: path)
                // A service may change its original root without changing its
                // certificate. Refresh that declaration on every paired pull.
                let expected = try OriginalMount.verified(device, path: path)
                if !known {
                    let actual = mount(path)
                    guard let expected, actual?.matchesPin(expected.identifier) == true else {
                        if actual != .local { message = "无法核对共享图库根目录，自动关联已暂停" }
                        return
                    }
                }
                if device.smbHost != nil || prefs.string(forKey: key) != nil {
                    let pin = expected?.identifier ?? "unverified"
                    if prefs.string(forKey: key) != pin {
                        prefs.set(pin, forKey: key)
                        db.owner {
                            guard root == path else { return }
                            online = false
                            checkOriginals()
                        }
                    }
                }
                if !db.owner({ pairedBackupChecked }) {
                    try shared.prepare(automatic: true)
                    db.owner { pairedBackupChecked = true }
                }
                let connection = PairedDevice(peer: device) { [self] in
                    guard !flag.value, try peer()?.pairingID == device.pairingID,
                          db.owner({ root == path && !singlePhoto && pairedSync === flag && scanning == nil &&
                              resultSync == nil && (sharedSync == nil || sharedSync === flag) &&
                              (eventsOnly || copying == nil) && (!peopleUpload || (transfers.active == uploadID && !transfers.busy)) &&
                              !clearingAnalysis && !clearingPoseCache })
                    else { throw CancellationError() }
                }
                let mode: SharedRatingMode = (state?.ratingMode ?? grant?.mode) == .off ? .off : .automatic
                let folderAI = FolderAIRules(root: path, service: device.serviceID)
                var published: String?
                if !eventsOnly, let state, let saved, !folderAI.pending.isEmpty {
                    do { published = try folderAI.publishNext(connection, state: state, saved: saved) }
                    catch DeviceFailure.forbidden { published = "unsupported" }
                    catch DeviceFailure.incompatible { published = "unsupported" }
                }
                var unchanged = false, supportsThumbnails = false
                if !eventsOnly || peopleUpload, let state, state.complete, state.ratingMode == mode,
                   mode == .off || state.ratingsReconciled == true,
                   let saved, !saved.pending, let page = saved.page,
                   !saved.hasLocalChanges(directory: db.directory),
                   db.owner({ sharedCheckpoint?.cursor == state.cursor }) {
                    var check = page.stamp
                    check["checkInventory"] = state.cursor
                    if db.owner({ peopleSearch?.source == .nas || peopleFilter?.source == .nas }) {
                        check["checkPeople"] = true
                    }
                    let response = try connection.call("protection.check", check)
                    supportsThumbnails = response["thumbnails"] as? Int == 1
                    unchanged = response["current"] as? Bool == true && response["inventoryCurrent"] as? Bool == true
                    if unchanged, let version = response["peopleVersion"] as? String, (1...256).contains(version.utf8.count) {
                        db.owner { if pairedSync === flag { remoteFacesChanged(version) } }
                    }
                }
                if eventsOnly && !peopleUpload {
                    // The transfer owns its inventory cursor through publication.
                    // An inventory addition can wait, but never send events using
                    // a stale protection page or advance that cursor here.
                    guard let state, state.complete, state.ratingService == device.serviceID,
                          let saved, !saved.pending, let page = saved.page,
                          !saved.hasLocalChanges(directory: db.directory),
                          db.owner({ sharedCheckpoint?.cursor == state.cursor }),
                          try connection.call("protection.check", page.stamp)["current"] as? Bool == true
                    else { return }
                    unchanged = true
                }
                if !unchanged {
                    try db.owner {
                        guard root == path, !singlePhoto, sharedSync == nil, resultSync == nil,
                              scanning == nil, copying == nil || (peopleUpload && transfers.active == uploadID && !transfers.busy)
                        else { throw CancellationError() }
                        sharedSync = flag
                        stopBackgroundAnalysis()
                    }
                    var nextUpdate = Date.distantPast
                    while true {
                        let page = try shared.receive(connection, root: path, flag: flag, firstRatingMode: mode,
                                                      priorityFolder: priority)
                        if page.complete { break }
                        try flag.checkpoint()
                        // Make the first screen searchable while later pages
                        // are in flight. Batch subsequent tree rebuilds.
                        if state?.lastSync == nil, Date() >= nextUpdate,
                           let partial = try shared.snapshot(root: path) {
                            let photos = RecycledCopies(directory: db.directory).visible(partial.photos)
                            let groups = Dictionary(grouping: photos, by: \.date)
                            db.owner {
                                guard root == path, sharedSync === flag, !flag.value else { return }
                                showSharedInventory(partial.state, photos: photos, groups: groups)
                            }
                            nextUpdate = Date().addingTimeInterval(3)
                        }
                    }
                }
                guard let snapshot = try shared.snapshot(root: path), let policy = try shared.protection(),
                      !policy.pending, let page = policy.page else { throw SharedResultFailure.changed }
                if !eventsOnly && !folderAI.pending.isEmpty {
                    db.owner {
                        guard root == path, !flag.value else { return }
                        let before = folderAI.pending
                        folderAI.acknowledge(page.folders)
                        if before != folderAI.pending {
                            acknowledgeFolderRules(before.subtracting(folderAI.pending))
                            toast(folderAI.pending.isEmpty ? "AI 排除已同步到 NAS" : "正在同步其余 AI 排除")
                            if !folderAI.pending.isEmpty { pendingRatingCheck = true }
                        } else if published == "changed" { message = "共享规则已变化，等待同步" }
                        else if published == "parent" { toast("NAS 上级目录已排除，子目录规则待同步") }
                        else if published != nil { toast("AI 排除待同步，请检查 NAS 服务版本") }
                    }
                }
                let deferred = try syncRatings(connection, snapshot: snapshot, flag: flag, mode: mode,
                                               protection: page, incremental: unchanged)
                if !deferred.isEmpty { message = deferred.joined(separator: " · ") }
                let ratingPaused = db.owner { holds.holds(.ratings) }
                watch = mode == .automatic && !ratingPaused
                watchSets = mode == .automatic && !deferred.contains { $0.hasPrefix("套图") }
                watchPeople = mode == .automatic && db.owner { !holds.holds(.manual) } && !deferred.contains { $0.hasPrefix("人物标注") }
                // Even when an upload takes precedence over exchanging new
                // features, the last complete mirror can already be organized.
                defer {
                    if watchPeople, !denied, !flag.value {
                        db.owner { schedulePreparedSets(snapshot, policy: policy, peer: device, eventsOnly: eventsOnly) }
                    }
                }
                try flag.checkpoint()
                if eventsOnly {
                    if peopleUpload && !unchanged && !ratingPaused {
                        try shared.finishRatings(cursor: snapshot.state.cursor, mode: mode)
                    }
                    if watchPeople {
                        try exchangeFaces(shared, device: connection, snapshot: snapshot, policy: policy,
                                          flag: flag, editsOnly: true)
                    }
                    return
                }
                if !unchanged && !ratingPaused { try shared.finishRatings(cursor: snapshot.state.cursor, mode: mode) }
                if watch {
                    reconciled = snapshot.state.cursor
                    // A Web selection may predate this Mac without being an
                    // imported rating. Freeze the first connection boundary
                    // across relaunches, even while reception is turned off.
                    let key = "ratedSince." + hashName(db.url.path + "\0" + device.serviceID)
                    let (cursor, offset, prior) = try db.owner {
                        (try db.identities.ratingCursor(stream: holds.holds(.manual) ? .stars : .all), db.identities.clockOffset ?? 0, transfers.rated.history)
                    }
                    let start = (prefs.object(forKey: key) as? Int64) ?? (started + offset)
                    if prefs.object(forKey: key) == nil { prefs.set(start, forKey: key) }
                    if prior == nil || prior?.cursor != cursor {
                        let versions = try SyncJournal(db.url).historicalRatings(before: start, flag: flag)
                        db.owner { transfers.rated.history = (cursor, versions) }
                    }
                    for archive in RecycledCopies(directory: db.directory).records.compactMap(\.archivedRating) {
                        archives[archive.digest] = archive.version
                    }
                }
                let status = try connection.call("protection.check", ["token": page.token, "early": true])
                guard status["current"] as? Bool == true else { throw SharedResultFailure.changed }
                early = Set(status["early"] as? [String] ?? [])
                db.owner { transfers.earlyFrames = early }
                if watch || !early.isEmpty {
                    let photos = Set(snapshot.photos.compactMap { $0.evidence?.digest })
                    uploads = try localRatingPhotos(excluding: photos, flag: flag, early: early)
                    if !watch { uploads = uploads.filter { early.contains($0.value.frameVersion ?? "") } }
                    // Check the actual next eligible transfer after ratings and
                    // manual edits. A failed index exchange must not strand it.
                    // The defer above still rechecks live state before starting.
                    let urgent = db.owner { () -> Bool in
                        guard root == path, online, !pendingRatingCheck, !flag.value,
                              !transfers.busy, !transfers.waiting.contains(where: canStart) else { return false }
                        if !uploads.isEmpty, let task = readyUpload(uploads, policy: policy.access(local: localAIExcluded)),
                           task.historical != true { return true }
                        let now = transfers.clock()
                        if transfers.ratingDeadlines.values.contains(where: { $0 <= now }) ||
                            transfers.rated.requests.values.contains(where: { !$0.historical && $0.ready <= now }) {
                            transfers.rated.archives = archives
                            return readyDownload(preparing: snapshot.state.cursor)?.historical == false
                        }
                        return false
                    }
                    if urgent { return }
                }
                if mode == .automatic && db.owner({ !holds.holds(.manual) }) {
                    do {
                        guard watchPeople else { throw SharedResultFailure.changed }
                        try exchangeFaces(shared, device: connection, snapshot: snapshot, policy: policy, flag: flag)
                    } catch DeviceFailure.unauthorized { throw DeviceFailure.unauthorized }
                    catch is CancellationError { throw CancellationError() }
                    catch { message += (message.isEmpty ? "" : " · ") + "人脸待同步 · " + error.localizedDescription }
                }
                let selection = SharedResultSelection(gemma: true, meshes: snapshot.state.resultSelection?.meshes == true)
                do {
                    try exchangeResults(shared, device: connection, snapshot: snapshot, selection: selection,
                                        flag: flag, following: true, verifyLegacy: false)
                } catch DeviceFailure.unauthorized { throw DeviceFailure.unauthorized }
                catch is CancellationError { throw CancellationError() }
                catch SharedResultFailure.changed { throw SharedResultFailure.changed }
                catch { message += (message.isEmpty ? "" : " · ") + "语义索引待重试 · " + error.localizedDescription }
                if supportsThumbnails || snapshot.state.thumbnails == true {
                    db.owner {
                        guard root == path, pairedSync === flag, !flag.value, !holds.holds(.thumbnail) else { return }
                        offlineThumbnails.resume(self, snapshot: snapshot, token: page.token, peer: device)
                    }
                }
            } catch DeviceFailure.unauthorized {
                denied = true
                if let paired {
                    try? SharedLibrary(db.url).quarantine(root: path, device: paired, revokedPairing: paired.pairingID)
                }
                message = "设备已撤销，请重新配对"
            } catch is CancellationError {
                return
            } catch {
                retry = !flag.value
                message = "待重试 · " + error.localizedDescription
            }
        }
    }
}
#endif
