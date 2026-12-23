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

    mutating func enqueue(_ edit: PeopleChange, target: String, replacement: String?, offset: Int64?) throws {
        var fields: [String: Any]
        // Only send confirmed NAS identities. Purely local choices migrate
        // with the corresponding detections once their frame is verified.
        func known(_ group: String) -> Bool {
            aliases[group] != nil || pending.contains { $0.result == group }
        }
        switch edit {
        case let .rename(group, name):
            guard known(group) else { return }
            fields = ["action":"rename", "group":group, "name":name.trimmingCharacters(in: .whitespacesAndNewlines)]
        case let .cover(group, member):
            guard known(group), let face = members[member] else { return }
            fields = ["action":"cover", "group":group, "member":face]
        case let .split(group, selected, destination):
            let ids = selected.compactMap { members[$0] }
            guard known(group), !ids.isEmpty else { return }
            switch destination {
            case .existing(let destination):
                guard known(destination) else { return }
                fields = ["action":"move", "group":group, "members":ids, "target":destination]
            case .new(let name):
                fields = ["action":"split", "group":group, "members":ids, "newGroup":target]
                if !name.isEmpty { fields["name"] = name }
            }
            if let replacement { fields["replacement"] = members[replacement] }
        case let .link(group, choice):
            guard known(group), case let .existing(model) = choice else { return }
            fields = ["action":"link", "group":group, "model":model.uuidString.lowercased()]
        case let .visibility(group, selected, ignored):
            guard known(group) else { return }
            fields = ["action": ignored ? "ignore" : "restore", "group":group]
            if let selected {
                let ids = selected.compactMap { members[$0] }
                guard !ids.isEmpty else { return }
                fields["members"] = ids
            }
        case let .deny(groups):
            guard groups.count == 2, groups.allSatisfy(known) else { return }
            fields = ["action":"deny", "groups":groups]
        case let .merge(groups):
            let selected = groups.filter(known)
            guard selected.first == target, selected.count > 1 else { return }
            fields = ["action":"merge", "groups":selected]
        }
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
        let faces: Features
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
}

extension Browser {
    func exchangeFaces(_ store: SharedLibrary, device: LibraryDevice, snapshot: SharedSnapshot,
                       policy: SharedProtection, flag: StopFlag) throws {
        guard let token = policy.page?.token, policy.quarantineToken == nil, !policy.pending,
              policy.service == device.serviceID, policy.root == snapshot.state.root,
              snapshot.state.complete, snapshot.state.protected == true,
              snapshot.state.ratingService == device.serviceID, !policy.hasLocalChanges(directory: db.directory)
        else { throw SharedResultFailure.changed }
        let capabilities = try device.call("protection.check", ["token": token, "capabilities": true])
        guard capabilities["current"] as? Bool == true else { throw SharedResultFailure.changed }
        guard capabilities["faceExchange"] as? Int == 1 else { return }
        db.owner { faceSync = flag }
        defer { db.owner { if faceSync === flag { faceSync = nil } } }
        let (local, corrections, exclusions, generation) = db.owner {
            (mac.photos, db.identities.corrections, localAIExcluded, macGeneration)
        }
        let input = PeopleLibrary(url: db.url, root: policy.root, checkpoint: snapshot.state,
                                  photos: local, corrections: corrections,
                                  access: policy.access(local: exclusions), exclusions: exclusions)
        let directory = try LocalPeople(library: input, flag: flag)
        let manualOnly = db.owner { holds.holds(.people) }
        let result = try directory.exchange(device: device, snapshot: snapshot, flag: flag, manualOnly: manualOnly) { [self] in
            guard db.owner({
                root == policy.root && macGeneration == generation && localAIExcluded == exclusions &&
                    db.identities.corrections.events.count == corrections.events.count && pairedSync === flag &&
                    !clearingAnalysis && copying == nil
            }), try store.checkpoint()?.cursor == snapshot.state.cursor,
                  !policy.hasLocalChanges(directory: db.directory) else { throw SharedResultFailure.changed }
        }
        db.owner {
            if root == policy.root, pairedSync === flag {
                faceExchange = (root, result.frames, result.review)
                if !result.frames.isEmpty && sharedSync == nil {
                    refreshFaceResults()
                }
            }
        }
    }
}
#endif
