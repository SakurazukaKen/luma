import Foundation

// A disposable suggestion for a single set of inputs. Only frame digests
// and opaque grouping decisions are exchanged, never the album edits.
struct PreparedPhotoSetDay: Codable {
    let day, signature: String
    let frames: [String]
    let decisions: [String: PhotoSetEvidence]
    let covers: [String: String]
}

final class PhotoSetPreparation {
    let remote: Set<String>
    let ratings: RatingSnapshot
    let saved: [String: String]
    var fetch = [(String, String, [String])]()
    var publish = [PreparedPhotoSetDay]()
    var generated = Set<String>()

    init(remote: Set<String>, ratings: RatingSnapshot, saved: [String: String]) {
        self.remote = remote
        self.ratings = ratings
        self.saved = saved
    }

    func prepare(day: String, signature: String, members: [PhotoSetMember], decisions: [String: PhotoSetEvidence]) {
        let grouped = Dictionary(grouping: members, by: { decisions[$0.identity]?.setID })
        var covers = [String: String]()
        for (key, group) in grouped {
            guard let id = key else { continue }
            if let previous = saved[id], group.contains(where: { $0.identity == previous }) {
                covers[id] = previous
                continue
            }
            var set = SemanticPhotoSet(id: id, day: day, photos: group.map(\.shot), isPending: false)
            for member in group { set.evidence[member.shot.cacheID] = decisions[member.identity] }
            if let chosen = set.automaticCover(using: ratings) { covers[id] = ratings.corrections.identity(chosen) }
        }
        generated.insert(signature)
        publish.append(PreparedPhotoSetDay(day: day, signature: signature, frames: members.compactMap(\.shot.frameVersion),
                                           decisions: decisions, covers: covers))
    }
}

#if LUMA2
extension Ratings {
    // Executed on the index exchange queue, never from a search or wall.
    // Network requests bracket the rating snapshot, not its read transaction.
    func exchangeAutomaticSets(snapshot: SharedSnapshot, library: UUID, service: String, token: String,
                               access: AnalysisAccess, flag: StopFlag, check: () throws -> Void,
                               call: SharedResults.Call) throws -> Bool {
        let index = try SemanticIndex(directory: directory)
        guard let state = try index.mirrorState(), state.complete, state.service == service,
              state.root == snapshot.state.root, state.policy == token, access.token == token,
              snapshot.state.ratingService == service, snapshot.state.complete else { return false }
        let generation = try index.analysisGeneration()
        func request(_ fields: [String: Any]) throws -> [String: Any] {
            try flag.checkpoint()
            try check()
            var input = fields
            input["token"] = token
            input["inventory"] = snapshot.state.cursor
            input["library"] = library.uuidString.lowercased()
            let reply = try call("sets.suggestions", input)
            try SharedResultFailure.requireOK(reply)
            return reply
        }
        let manifest: [String]?
        do {
            let reply = try request(["manifest": true])
            guard let keys = reply["signatures"] as? [String] else { throw SharedResultFailure.incompatible }
            manifest = keys
        } catch SharedResultFailure.inventory {
            // A newer import need not stall organization of a verified mirror.
            try check()
            manifest = nil
        }
        let scope = Ratings.sharedSetLibrary(service: service, id: library)
        let batch = PhotoSetPreparation(remote: Set(manifest ?? []), ratings: RatingSnapshot(self),
                                        saved: try savedSetCovers(scope))
        let indexed = try index.indexedSetCopies(access: access, flag: flag)
        let photos = snapshot.photos.filter { indexed($0) && $0.indexedCaptureDay != nil && identities.corrections.sharedDigest($0) != nil }
        guard !photos.isEmpty else { return false }
        _ = try photoSetCatalog(photos, matching: [], libraryID: scope, access: access, flag: flag, preparing: batch)
        var changed = false
        for day in batch.publish where batch.generated.contains(day.signature) {
            try flag.checkpoint()
            try check()
            try index.storePreparedDay(day, policy: token, generation: generation)
            changed = true
        }
        if manifest == nil { return changed }
        func exchange(day: String, signature: String, frames: [String], proposed: PreparedPhotoSetDay?) throws {
            var fields: [String: Any] = ["day": day, "signature": signature]
            if let proposed {
                let data = try JSONEncoder().encode(proposed)
                guard data.count < 3_800_000 else { throw SharedResultFailure.incompatible }
                fields["result"] = try JSONSerialization.jsonObject(with: data)
            }
            let response = try request(fields)
            if proposed != nil, response["accepted"] as? Bool == true { return }
            guard let body = response["result"] as? [String: Any] else { throw SharedResultFailure.incompatible }
            let data = try JSONSerialization.data(withJSONObject: body)
            let result = try JSONDecoder().decode(PreparedPhotoSetDay.self, from: data)
            let photos = Set(frames.map { $0.components(separatedBy: ".")[0] })
            guard result.day == day, result.signature == signature, result.frames == frames,
                  Set(result.decisions.keys) == photos,
                  result.decisions.values.allSatisfy({ photos.isSuperset(of: $0.supportingIdentities) }),
                  result.covers.allSatisfy({ result.decisions[$0.value]?.setID == $0.key })
            else { throw SharedResultFailure.incompatible }
            try flag.checkpoint()
            try check()
            try index.storePreparedDay(result, policy: token, generation: generation)
            changed = true
        }
        for (day, signature, frames) in batch.fetch {
            try exchange(day: day, signature: signature, frames: frames, proposed: nil)
        }
        for result in batch.publish {
            try exchange(day: result.day, signature: result.signature, frames: result.frames, proposed: result)
        }
        return changed
    }
}
#endif

#if LUMA2
extension Browser {
    // Start after the paired poll releases its cursor. Do not hold up the next
    // transfer or the person picker while computing or sending suggestions.
    func schedulePreparedSets(_ snapshot: SharedSnapshot, policy: SharedProtection,
                              peer: MacRatingDevice, eventsOnly: Bool) {
        let state = snapshot.state
        guard !preparingSets, !singlePhoto, root == state.root, state.protected == true, state.complete,
              state.revoked != true, !holds.holds(.manual), !holds.holds(.semanticSync),
              let library = db.identities.ratingLibrary, let token = policy.page?.token,
              !policy.pending, policy.quarantineToken == nil, policy.service == peer.serviceID,
              state.ratingService == peer.serviceID, policy.root == state.root else { return }
        let url = db.url, exclusions = localAIExcluded, previous = preparedMirror, paired = ratingPeer
        let flag = holds.flag(.semanticSync)
        preparingSets = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            var processed: MirrorState?, refresh = false
            defer {
                DispatchQueue.main.async { [weak self, processed, refresh] in
                    guard let self else { return }
                    self.preparingSets = false
                    guard self.root == state.root else { return }
                    if let processed { self.preparedMirror = processed }
                    if refresh, self.setPicker == nil {
                        self.photoSetSession?.refreshPreparedDays()
                        self.warmSetPages()
                    }
                }
            }
            do {
                let index = try SemanticIndex(directory: url.deletingLastPathComponent())
                guard let mirror = try index.mirrorState(), mirror.complete, mirror.service == peer.serviceID,
                      mirror.root == state.root, mirror.policy == token,
                      !eventsOnly || previous != mirror else { return }
                let checkpoint = ExchangeCheckpoint(try SharedLibrary(url), peer: peer, snapshot: snapshot, policy: policy)
                func verify() throws {
                    try flag.checkpoint()
                    guard try paired()?.pairingID == peer.pairingID, self.db.owner({
                        self.root == state.root && !self.singlePhoto && !self.clearingAnalysis && !self.holds.holds(.manual) &&
                        self.db.identities.ratingLibrary == library && self.localAIExcluded == exclusions
                    }) else { throw CancellationError() }
                    _ = try checkpoint.check()
                }
                try verify()
                let capability = try peer.call("protection.check", ["token": token, "capabilities": true])
                guard capability["current"] as? Bool == true, capability["setSuggestions"] as? Int == 1 else { return }
                let ratings = try Ratings(url)
                refresh = try ratings.exchangeAutomaticSets(snapshot: snapshot, library: library, service: peer.serviceID,
                    token: token, access: policy.access(local: exclusions), flag: flag, check: verify, call: checkpoint.call)
                processed = mirror
            } catch is CancellationError { return }
            catch {
                // An interrupted publication is retried against the next
                // manifest. Never invalidate a foreground browse for it.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.root == state.root else { return }
                    self.resultSummary = "套图将在下次索引同步时重试 · " + error.localizedDescription
                }
            }
        }
    }
}
#endif
