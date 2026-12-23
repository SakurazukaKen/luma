#if LUMA2
import Foundation

struct NASDispatch: Equatable {
    enum Module: String, CaseIterable {
        case semantic, gemma, pose, face

        var profile: String {
            switch self {
            case .semantic: return SemanticProfile.sharedID
            case .gemma: return SemanticProfile.gemma560.remoteID
            case .pose: return RTMPose.guidedModel
            case .face: return MacWorkerCapability.faceProfile
            }
        }
    }

    struct Report {
        struct Task: Decodable {
            enum State: String, Decodable { case missing, waiting, active, completed, held, failed }
            let revision: String
            let state: State
            let target, device: String?
            let transferred, inputBytes: Int
        }

        struct Node: Decodable {
            let id, name: String
            let online: Bool
            let compatible: Bool?
            let pressure: String?
            let extensions: [String]?

            func accepts(_ formats: Set<String>) -> Bool {
                online && compatible == true && ["", "foreground"].contains(pressure ?? "") &&
                    (extensions?.isEmpty != false ? formats.isSubset(of: NASDispatch.standard) :
                        formats.isSubset(of: extensions ?? []))
            }
        }

        struct Schedule: Decodable {
            let paused: Bool
            let reason, node: String?
        }

        struct Response: Decodable {
            let schedule: Schedule
            let profile, dispatchProfile, policy: String
            let tasks: [Task]
            let dispatchNodes: [Node]
        }

        let order: NASDispatch
        let schedule: Schedule
        let tasks: [Task]
        let nodes: [Node]

        var formatIssue: String? {
            let extra = order.formats.subtracting(NASDispatch.standard)
            if extra.isEmpty { return nil }
            guard order.module != .semantic, extra.isSubset(of: ["tif", "tiff"]) else {
                return "请选用 JPG 或 PNG。RAW 可使用配对 JPG。"
            }
            // The owner reads only the inventory. The claiming worker checks
            // the page count when decoding the approved input.
            guard extra.allSatisfy({ ext in
                nodes.contains { $0.online && $0.compatible == true && $0.extensions?.contains(ext) == true }
            }) else { return "暂无在线节点声明支持所选单页 TIFF 格式。" }
            return nil
        }
    }

    let module: Module
    private let token, service, inventory, policy: String
    private let revisions: [String]
    let formats: Set<String>

    static let limit = 100
    private static let standard: Set<String> = ["jpg", "jpeg", "png"]

    // The browser can show local copies, names or a different frame at the
    // same path. Offer a named NAS version for explicit review only.
    struct Catalog {
        let cursor, service, token, policy: String
        private var byID = [String: Shot]()

        init(_ library: SharedLibrary, root: String, cursor: String?, photos: [Shot],
             exclusions: Set<String>, corrections: PhotoCorrections) throws {
            let locations = Set(photos.filter { $0.id.hasPrefix(root + "/") }.map { String($0.id.dropFirst(root.count + 1)) })
            guard let snapshot = try library.snapshot(root: root, locations: Array(locations)),
                  snapshot.state.complete, snapshot.state.protected == true, !snapshot.state.cursor.isEmpty,
                  cursor == nil || snapshot.state.cursor == cursor,
                  let saved = try library.protection(), saved.root == root, !saved.pending,
                  saved.quarantineToken == nil, saved.service == snapshot.state.ratingService,
                  let page = saved.page, !page.token.isEmpty else { throw SharedResultFailure.inventory }
            let directory = library.policyURL.deletingLastPathComponent()
            var access = saved.access(local: exclusions)
            for event in SharedRemoval.local(directory: directory, root: root) where !saved.localHistory.contains(event.key) {
                access.browseOnly.insert(root + "/" + event.location)
            }
            self.cursor = snapshot.state.cursor
            token = page.token
            service = saved.service
            policy = String(page.epoch)
            for shot in RecycledCopies(directory: directory).visible(snapshot.photos) {
                guard access.allows(shot), corrections.sharedDigest(shot) != nil, shot.frameVersion != nil,
                      let revision = shot.sharedRevision, revision > 0, String(revision).count <= 18 else { continue }
                byID[shot.id] = shot
            }
        }

        func option(_ photo: Shot) -> Shot? {
            guard let known = byID[photo.id], known.files == photo.files else { return nil }
            if let revision = photo.sharedRevision, revision != known.sharedRevision { return nil }
            if photo.evidence != nil || photo.sharedDigests != nil || photo.sharedRevision != nil {
                guard known.frameVersion == photo.frameVersion else { return nil }
            }
            return known
        }
    }

    init(library: SharedLibrary, root: String, cursor: String, photos: [Shot], module: Module,
         exclusions: Set<String>, corrections: PhotoCorrections) throws {
        guard (1...Self.limit).contains(photos.count) else { throw SharedResultFailure.inventory }
        let catalog = try Catalog(library, root: root, cursor: cursor, photos: photos,
                                  exclusions: exclusions, corrections: corrections)
        try self.init(catalog: catalog, photos: photos, module: module)
    }

    init(catalog: Catalog, photos: [Shot], module: Module) throws {
        guard (1...Self.limit).contains(photos.count) else { throw SharedResultFailure.inventory }
        self.module = module
        token = catalog.token
        service = catalog.service
        inventory = catalog.cursor
        policy = catalog.policy
        formats = Set(photos.map { ext($0.jpg ?? $0.main) })
        revisions = try photos.map { photo in
            guard let known = catalog.option(photo), let revision = photo.sharedRevision,
                  known.sharedRevision == revision else { throw SharedResultFailure.changed }
            return String(revision)
        }
        guard Set(revisions).count == photos.count else { throw SharedResultFailure.inventory }
    }

    func status(on device: LibraryDevice) throws -> Report {
        try send(on: device, operation: "jobs.status")
    }

    func enqueue(on device: LibraryDevice, reviewed: Report, target: String?) throws -> Report {
        guard reviewed.order == self else { throw SharedResultFailure.inventory }
        if let issue = reviewed.formatIssue { throw fault(issue) }
        if let target, !reviewed.nodes.contains(where: { $0.id == target && $0.accepts(formats) }) {
            throw fault("此节点暂不能处理所选照片，请重新选择")
        }
        return try send(on: device, operation: "jobs.enqueue",
                        fields: ["policy": policy, "profile": module.profile, "target": target as Any? ?? NSNull()])
    }

    private func send(on device: LibraryDevice, operation: String, fields: [String: Any] = [:]) throws -> Report {
        guard device.serviceID == service else { throw DeviceFailure.identity }
        var input = fields
        input["token"] = token
        input["inventory"] = inventory
        input["module"] = module.rawValue
        input["revisions"] = revisions
        let response = try device.call(operation, input)
        switch response["state"] as? String {
        case "stale": throw fault("授权或照片版本已变化，请更新 NAS 清单")
        case "unavailable": throw fault("指定节点不可用，请重选节点或改为自动")
        case "unsupported": throw fault("此模块或计算节点不支持所选照片格式")
        default: try SharedResultFailure.requireOK(response)
        }
        let data = try JSONSerialization.data(withJSONObject: response)
        func validID(_ id: String) -> Bool { UUID(uuidString: id)?.uuidString.lowercased() == id }
        guard let report = try? JSONDecoder().decode(Report.Response.self, from: data),
              report.profile == module.profile, report.dispatchProfile == module.profile,
              report.policy == policy, report.tasks.map(\.revision) == revisions,
              Set(report.dispatchNodes.map(\.id)).count == report.dispatchNodes.count,
              report.dispatchNodes.allSatisfy({ validID($0.id) }),
              report.tasks.allSatisfy({ task in
                  task.inputBytes >= 0 && task.transferred >= 0 && task.transferred <= task.inputBytes &&
                      task.device.map(validID) != false && task.target.map(validID) != false
              }) else {
            throw SharedResultFailure.incompatible
        }
        return Report(order: self, schedule: report.schedule, tasks: report.tasks, nodes: report.dispatchNodes)
    }
}
#endif
