#if LUMA2
import Foundation

// The journal contains opaque identities and decisions only. Descriptors
// share the existing disposable face_frame store and its erasure policy.
struct FaceExchange: Codable {
    let service: String
    var version: String?
    var head: Int64?
    var after: String?
    var previous: Set<String>?
    var received = Set<String>()
    var stamps: [String: String]?
    var published = [String: String]()
    var members = [String: String]()
    var aliases = [String: [String]]()
    var previousCovers = [String: Set<String>]()
    var review = Set<String>()
    var decisionReview: Set<String>?

    struct Edit: Codable {
        let id: String
        let result: String
        let fields: Data
        let at, offset, base: Int64?
    }
    var pending = [Edit]()
    var receipts: Set<String>?

    mutating func enqueue(_ edit: PeopleChange, target: String, replacement: String?, offset: Int64?) throws {
        guard let (fields, result) = try edit.command(known: { id in
            aliases[id] != nil || pending.contains { $0.result == id }
        }, member: { members[$0] }, newGroup: target, replacement: replacement),
              result == target else { return }
        pending.append(Edit(id: UUID().uuidString.lowercased(), result: target,
                            fields: try JSONSerialization.data(withJSONObject: fields),
                            at: RatingChange.now, offset: offset, base: head ?? 0))
    }

    struct Correction: Codable {
        let id: UUID
        let action: FaceAction
    }
    var corrections = [String: [Correction]]()
    var localIDs = [String: String]()

    struct Features: Codable {
        let digest: String
        let width, height: Int
        let detections: [FaceDetection]
    }

    struct Member: Decodable {
        let id, group, name: String
        let aliases: [String]
        let redirects, denied: [String]?
        let corrections: [Correction]?
        let ignored, groupIgnored, managed: Bool?
        let profile: UUID?
        let cover, previousCover: Bool
        let box: [Double]
    }

    struct Frame: Decodable {
        let frame, revision: String
        let faces: Features?
        let members: [Member]
        let review: Int?
        let decisionReview: Bool?
    }

    struct Page: Decodable {
        let token, version, profile: String
        let complete: Bool
        let head: Int64?
        let rows: [Frame]
    }

    struct Manifest: Decodable {
        let token, version, profile: String
        let head: Int64?
        let stamps: [[String]]
        let complete: Bool
        let unchanged: Bool?
    }
}

extension Browser {
    // The protected inventory is complete before the much longer offline
    // descriptor exchange. The manager can read the live NAS directory now.
    func publishPeopleInventory(_ snapshot: SharedSnapshot, policy: SharedProtection, flag: StopFlag) {
        guard pairedSync === flag, sharedSync === flag, !flag.value, root == snapshot.state.root,
              !singlePhoto, !clearingAnalysis, snapshot.state.complete, snapshot.state.protected == true,
              snapshot.state.revoked != true, policy.root == root, policy.service == snapshot.state.ratingService,
              policy.page != nil, !policy.pending, policy.quarantineToken == nil, policy.revokedPairing == nil
        else { return }
        var access = policy.access(local: localAIExcluded, currentRoot: root)
        access.browseOnly = mac.previousOnly
        pairedPeopleLibrary = PeopleLibrary(url: db.url, root: root, checkpoint: snapshot.state,
            photos: snapshot.photos, corrections: db.identities.corrections, access: access, exclusions: localAIExcluded)
        if let manager = workspace?.tool as? PeopleSession, manager.managing { manager.resumeAfterSync() }
    }

    func exchangeFaces(_ store: SharedLibrary, device: LibraryDevice, snapshot: SharedSnapshot,
                       policy: SharedProtection, flag: StopFlag, editsOnly: Bool = false) throws {
        guard let token = policy.page?.token, policy.quarantineToken == nil, !policy.pending,
              policy.service == device.serviceID, policy.root == snapshot.state.root,
              snapshot.state.complete, snapshot.state.protected == true,
              snapshot.state.ratingService == device.serviceID, !policy.hasLocalChanges(directory: db.directory)
        else { throw SharedResultFailure.changed }
        let capabilities = try device.call("protection.check", ["token": token, "capabilities": true])
        guard capabilities["current"] as? Bool == true else { throw SharedResultFailure.changed }
        guard capabilities["faceExchange"] as? Int == 1 else { return }
        db.owner {
            faceSync = flag
            publishPeopleInventory(snapshot, policy: policy, flag: flag)
        }
        defer { db.owner { if faceSync === flag { faceSync = nil } } }
        let scope = db.owner { SharedAnalysisScope(self) }
        let input = PeopleLibrary(url: db.url, root: policy.root, checkpoint: snapshot.state,
                                  photos: scope.photos, corrections: scope.corrections,
                                  access: policy.access(local: scope.exclusions), exclusions: scope.exclusions)
        let directory = try LocalPeople(library: input, flag: flag)
        let manualOnly = editsOnly || db.owner { holds.holds(.people) }
        let checkpoint = ExchangeCheckpoint(store, peer: device, snapshot: snapshot, policy: policy)
        let result = try directory.exchange(device: checkpoint, snapshot: snapshot, flag: flag, manualOnly: manualOnly,
                                            incremental: capabilities["faceManifest"] as? Int == 1) { [self] in
            guard db.owner({
                scope.matches(self, root: policy.root) && pairedSync === flag && (editsOnly || copying == nil)
            }) else { throw SharedResultFailure.inventory }
            try checkpoint.check()
        }
        let pending = result.review.isEmpty ? Set<String>() :
            try Set(FaceCheck.pending(Ratings(input.url), service: device.serviceID).map(\.frame))
        db.owner {
            if root == policy.root, pairedSync === flag {
                faceExchange = (root, result.frames, result.review.intersection(pending))
                if let version = result.change {
                    peopleCache?.clear()
                    if peopleSearch?.source == .local || peopleFilter?.source == .local { localFacesChanged() }
                    remoteFacesChanged(version)
                }
            }
        }
    }
}
#endif
