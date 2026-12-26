#if LUMA2
import Foundation

struct SharedResultSelection: Codable, Equatable {
    var gemma = false
    var meshes = false
    var isEmpty: Bool { !gemma && !meshes }

    func retaining(_ preference: Self?) -> Self? {
        guard let preference else { return nil }
        let kept = Self(gemma: gemma && preference.gemma, meshes: meshes && preference.meshes)
        return kept.isEmpty ? nil : kept
    }
}

struct SharedResultReport {
    struct Counts {
        var total = 0, accepted = 0, present = 0, skipped = 0, failed = 0
        var completed: Int { accepted + present + skipped + failed }
    }
    var vectors = Counts(), meshes = Counts()
    var received = 0
    var prepareSets = false
    var exchanged = Set<String>()
    var unconfirmed = Set<String>()
    var issues = [String]()

    func summary(_ selection: SharedResultSelection) -> String {
        func counts(_ label: String, _ value: Counts) -> String {
            "\(label) \(value.completed)/\(value.total) · 已确认 \(value.accepted) · 已有 \(value.present) · 跳过 \(value.skipped) · 失败 \(value.failed)"
        }
        var lines = [String]()
        if selection.gemma { lines.append(counts("Gemma", vectors) + " · 接收 \(received)") }
        if selection.meshes { lines.append(counts("网格", meshes)) }
        return (lines + issues).joined(separator: "\n")
    }

    func progress(_ selection: SharedResultSelection) -> String {
        var lines = [String]()
        if selection.gemma { lines.append("Gemma \(vectors.completed)/\(vectors.total) · 接收 \(received)") }
        if selection.meshes { lines.append("网格 \(meshes.completed)/\(meshes.total)") }
        return lines.joined(separator: "  ")
    }
}

// An explicit result exchange is independent of rating sync and does not
// enumerate directories. The input is the same inventory the user approved.
struct SharedResults {
    typealias Call = (String, [String: Any]) throws -> [String: Any]
    let directory: URL
    let snapshot: SharedSnapshot
    let policy: SharedProtection
    let local: [Shot]
    let corrections: PhotoCorrections
    let exclusions: Set<String>
    var inventory: SharedLibrary.Inventory = .shared

    private struct Exchange {
        let token, inventory: String
        let check: () throws -> Void
        let call: Call
        let progress: (SharedResultReport) -> Void
        var report = SharedResultReport()

        func publish(_ operation: String, _ fields: [String: Any]) throws -> [String: Any] {
            var input = fields
            input["token"] = token
            input["inventory"] = inventory
            try check()
            return try call(operation, input)
        }

        func notify() { progress(report) }
    }

    func run(_ selection: SharedResultSelection, service: String, flag: StopFlag, following: Bool = false, verifyLegacy: Bool = false,
             check: @escaping () throws -> Void, call: @escaping Call, progress: @escaping (SharedResultReport) -> Void = { _ in }) throws
        -> SharedResultReport {
        guard !selection.isEmpty else { return SharedResultReport() }
        let state = snapshot.state
        guard state.complete, state.protected == true, state.ratingService == service,
              policy.service == service, state.root == policy.root, !policy.pending, policy.quarantineToken == nil,
              let page = policy.page else { throw SharedResultFailure.changed }
        let pending = SharedRemoval.local(directory: directory, root: state.root).filter {
            !policy.localHistory.contains($0.key)
        }
        guard pending.isEmpty || (inventory == .results && !following) else { throw SharedResultFailure.changed }
        let index = try SemanticIndex(directory: directory, profile: .gemma560)
        let generation = try index.analysisGeneration()
        func verify() throws {
            try flag.checkpoint()
            try check()
            guard index.isCurrentFile, try index.policyToken() == page.token, try index.analysisGeneration() == generation
            else { throw fault("分析授权或本机结果已变化，请重试") }
        }
        try verify()
        let capabilities = try call("protection.check", ["token": page.token, "capabilities": true])
        guard capabilities["current"] as? Bool == true else { throw SharedResultFailure.changed }
        var exchange = Exchange(token: page.token, inventory: state.cursor, check: verify, call: call, progress: progress)
        var access = policy.access(local: exclusions)
        // Only an ordinary shared sync can publish pending removals/restores.
        // Until then neither side of the affected copy can be used for AI.
        access.browseOnly.formUnion(pending.map { state.root + "/" + $0.location })
        let trash = RecycledCopies(directory: directory)
        let remote = trash.visible(snapshot.photos).filter {
            access.allows($0) && corrections.sharedDigest($0) != nil &&
            $0.sharedDigests != nil && $0.id.hasPrefix(state.root + "/") && Self.validFrame($0.frameVersion)
        }
        let permitted = trash.visible(local.compactMap { localCopy($0) }).filter { access.allows($0) }
        var targets = [String: Shot](), duplicates = Set<String>()
        for shot in remote {
            guard let frame = shot.frameVersion else { continue }
            if let existing = targets[frame] {
                duplicates.insert(frame)
                if existing.id < shot.id { continue }
            }
            targets[frame] = shot
        }
        let manifest = capabilities["gemmaManifest"] as? Int == 1
        if !manifest { for frame in duplicates { targets[frame] = nil } }
        let inventory = SharedSnapshot(state: state, photos: remote)
        if selection.gemma {
            if capabilities["gemmaApproved"] as? Bool != true {
                exchange.report.issues.append("Gemma 尚未获服务端批准")
            } else if capabilities["gemmaPublish"] as? Int == 1 {
                do {
                    let sources = try index.gemmaSources(flag: flag)
                    exchange.report.vectors.total = sources.count
                    exchange.notify()
                    let allowed = try index.authorizedOrigins(permitted, remote: remote, flag: flag)
                    let publishable = sources.intersection(allowed)
                    let priority = manifest && capabilities["gemmaPriority"] as? Int == 1 && !targets.isEmpty
                    func receive(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
                        var fields = payload
                        if priority, payload["manifest"] as? Bool == true { fields["exchanging"] = true }
                        return try call(operation, fields)
                    }
                    try index.receiveMirror(snapshot: inventory, policy: policy, access: access, flag: flag, check: verify,
                                            call: receive, localFrames: manifest ? publishable : nil) { frames in
                        exchange.report.received += frames.count
                        exchange.report.exchanged.formUnion(frames)
                        exchange.notify()
                    }
                    try publishVectors(index, sources: publishable, targets: targets,
                                       exchange: &exchange)
                    exchange.report.prepareSets = inventory.state.complete && capabilities["setSuggestions"] as? Int == 1
                    if priority {
                        // An interrupted exchange expires on the NAS. Never
                        // replay uploads just because this release was lost.
                        _ = try? exchange.publish("semantic.sync", ["profile": index.profile.remoteID,
                            "dimensions": index.profile.dimensions, "exchanging": false])
                    }
                } catch SharedResultFailure.disabled { exchange.report.issues.append("Gemma 尚未获服务端批准") }
            } else { exchange.report.issues.append("服务器不支持 Gemma 同步") }
        }
        if selection.meshes {
            // Pose publication still requires a unique camera and target.
            for frame in duplicates { targets[frame] = nil }
            if capabilities["surfaceApproved"] as? Bool != true {
                exchange.report.issues.append("姿态模块尚未获服务端批准")
            } else if capabilities["surfacePublish"] as? Int == 1 {
                do {
                    try publishMeshes(copies: permitted, targets: targets, access: access, epoch: generation,
                                      index: index, following: following, verifyLegacy: verifyLegacy && !following,
                                      exchange: &exchange)
                } catch SharedResultFailure.disabled { exchange.report.issues.append("姿态模块尚未获服务端批准") }
            } else { exchange.report.issues.append("服务器不支持网格同步") }
        }
        return exchange.report
    }

    private func publishMeshes(copies: [Shot], targets: [String: Shot], access: AnalysisAccess, epoch: Int64,
                               index: SemanticIndex, following: Bool, verifyLegacy: Bool, exchange: inout Exchange) throws {
        let cache = try SAMPhotoCache.inventory(in: directory)
        exchange.report.meshes.total = cache.people
        exchange.notify()
        guard cache.people > 0 else { return }
        let unknown = local.filter {
            $0.frameVersion == nil && corrections.previousCopies.frameVersion($0) == nil && access.allows($0)
        }
        let candidates = cache.candidateFrames(unknown, targets: targets)
        let identified = unknown.compactMap { localCopy($0, candidate: candidates[$0.id]) }
        let additional = RecycledCopies(directory: directory).visible(identified).filter(access.allows)
        for (i, copy) in (copies + additional).enumerated() {
            if i % 256 == 0 { try exchange.check() }
            guard let frame = copy.frameVersion, let remote = targets[frame],
                  let match = try cache.match(copy, directory: directory, access: access, epoch: epoch,
                                              index: index, remote: remote, candidateOnly: candidates[copy.id] != nil,
                                              verifyLegacy: verifyLegacy, check: exchange.check) else { continue }
            let location = String(remote.id.dropFirst(snapshot.state.root.count + 1))
            let target = SAMPhotoCache.ReceiptTarget(service: policy.service, policy: exchange.token,
                                                     copy: remote.id, revision: remote.sharedRevision)
            for guide in match.detections()?.compactMap(\.guide) ?? [] {
                try autoreleasepool {
                    try exchange.check()
                    if following, remote.sharedRevision != nil, match.acknowledged(guide, by: target) {
                        exchange.report.meshes.present += 1
                        return
                    }
                    guard var input = try match.publication(guide) else { return }
                    input["location"] = location
                    input["frame"] = frame
                    let result = try exchange.publish("surface.publish", input)
                    switch result["state"] as? String {
                    case "accepted":
                        exchange.report.meshes.accepted += 1
                        _ = match.acknowledged(guide, by: target, save: true)
                    case "stale": exchange.report.meshes.skipped += 1
                    case "invalid": exchange.report.meshes.failed += 1
                    default: try SharedResultFailure.requireOK(result)
                    }
                    exchange.notify()
                }
            }
        }
        exchange.report.meshes.skipped += max(0, exchange.report.meshes.total - exchange.report.meshes.completed)
        exchange.notify()
    }

    private static func validFrame(_ value: String?) -> Bool {
        guard let frame = value else { return false }
        let parts = frame.components(separatedBy: ".")
        return parts.count <= 2 && parts.allSatisfy { Data(base64Encoded: $0)?.count == 32 }
    }

    // A receipt proves the listed stamps. A candidate from the cache alone
    // proves no stamp, so poseStamps must hash BOTH members on legacy reads.
    private func localCopy(_ original: Shot, candidate: String? = nil) -> Shot? {
        guard original.sharedDigests == nil, original.sharedRevision == nil else { return nil }
        var shot = original
        let receipt = corrections.previousCopies.frameVersion(original) ?? candidate
        if shot.frameVersion == nil, let receipt {
            let digests = FrameDigests(stored: receipt)
            let verified = candidate == nil ? shot.browseVersion : nil
            shot.evidence = PhotoEvidence(digest: digests.primary, stamp: verified?.primary.stamp,
                                          changeSeconds: -1, changeNanos: -1)
            if shot.paired, let name = shot.jpg, let jpeg = digests.paired {
                shot.evidence?.companions = [name: PhotoEvidence(digest: jpeg, stamp: verified?.jpeg?.stamp,
                                                                  changeSeconds: -1, changeNanos: -1)]
            }
        }
        guard Self.validFrame(shot.frameVersion), receipt == nil || receipt == shot.frameVersion,
              corrections.sharedDigest(shot) != nil else { return nil }
        return shot
    }

    private func publishVectors(_ index: SemanticIndex, sources: Set<String>, targets: [String: Shot],
                                exchange: inout Exchange) throws {
        let root = snapshot.state.root
        var rows = [[String: String]]()
        let profile = index.profile.remoteID
        func send() throws {
            guard !rows.isEmpty else { return }
            let response = try exchange.publish("semantic.publish", ["profile": profile, "rows": rows])
            try SharedResultFailure.requireOK(response)
            guard response["profile"] as? String == profile, response["token"] as? String == exchange.token,
                  let accepted = response["accepted"] as? Int, (0...rows.count).contains(accepted),
                  let skipped = response["skipped"] as? Int, skipped == rows.count - accepted
            else { throw SharedResultFailure.incompatible }
            // Older NAS releases acknowledge the batch as a count. Never
            // guess which individual rows succeeded after a partial response.
            let sent = rows.compactMap { $0["frame"] }
            if accepted == sent.count { exchange.report.exchanged.formUnion(sent) }
            else { exchange.report.unconfirmed.formUnion(sent) }
            exchange.report.vectors.accepted += accepted
            exchange.report.vectors.skipped += skipped
            rows.removeAll(keepingCapacity: true)
            exchange.notify()
        }
        for (offset, source) in sources.enumerated() {
            if offset % 256 == 0 { try exchange.check() }
            guard let shot = targets[source] else { continue }
            if try index.hasMirror(shot.id, source: source) { exchange.report.vectors.present += 1; continue }
            guard let vector = try index.gemmaVector(source) else { exchange.report.vectors.failed += 1; continue }
            rows.append(["location": String(shot.id.dropFirst(root.count + 1)), "frame": source,
                         "vector": vector.base64EncodedString()])
            if rows.count == 200 { try send() }
        }
        try send()
        exchange.report.vectors.skipped += max(0, exchange.report.vectors.total - exchange.report.vectors.completed)
        exchange.notify()
    }
}
#endif
