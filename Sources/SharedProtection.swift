import Foundation

// Only paths relative to the configured NAS root leave this Mac.
struct SharedRemoval: Codable {
    let id: UUID
    let location: String
    let frame: String
    let action: String
    let files: [String]
    let purgedAt: Double?
    var revision: Int?

    var key: String { id.uuidString + "/" + action + "/" + location }

    static func local(directory: URL, root: String, recycled: RecycledCopies? = nil) -> [Self] {
        let restored = BinEntry.history(in: directory.appendingPathComponent("Recycle/Restored"))
        let records = (recycled ?? RecycledCopies(directory: directory)).records
        let restoredIDs = Set(restored.map(\.id))
        return (restored + records).flatMap { entry -> [Self] in
            guard entry.pathBatch == nil else { return [] }
            let action = entry.purgedAt != nil ? "purge" : restoredIDs.contains(entry.id) ? "restore" : "soft"
            return recycledFrames(entry.members).compactMap { path, source in
                guard path.hasPrefix(root + "/") else { return nil }
                let folder = (path as NSString).deletingLastPathComponent
                let files = entry.members.filter { $0.original.deletingLastPathComponent().path == folder }
                return Self(id: entry.id, location: String(path.dropFirst(root.count + 1)), frame: source.stored,
                            action: action, files: files.map { $0.original.lastPathComponent },
                            purgedAt: entry.purgedAt?.timeIntervalSince1970, revision: files.first?.sharedRevision)
            }
        }
    }
}

struct ProtectionPage: Codable {
    let epoch: Int
    let token: String
    var folders: [String]
    var history: [String: Int]
    let cleared: Int
    var deletions: [SharedRemoval]
    var more: Int?
    var invalidGemma: [String: Int]?
    var restored: [SharedRemoval]?
    var stamp: [String: Any] { ["token": token, "epoch": epoch] }

    // Several versions or copies can have the same primary. Even one
    // recoverable deletion keeps its membership until the final purge.
    var purgedPhotos: Set<String> {
        var purged = Set<String>(), recoverable = Set<String>()
        for record in deletions {
            let photo = FrameDigests(stored: record.frame).primary
            if record.action == "purge" { purged.insert(photo) }
            else { recoverable.insert(photo) }
        }
        return purged.subtracting(recoverable)
    }
}

// Independent of replaceable inventory snapshots and vector databases. A
// crash between quarantine and receipt leaves AI disabled until reconciliation.
struct SharedProtection: Codable {
    let root: String
    let service: String
    let page: ProtectionPage?
    var pending: Bool
    var localHistory = Set<String>()
    var quarantineToken: String?
    var revokedPairing: String?
    var previousRoots: Set<String>?
    // A pending transport page does not mean this library applied any policy.
    var initialSync: Bool?

    func roots(except active: String) -> Set<String> {
        (previousRoots ?? []).union([root]).subtracting([active])
    }

    static func keys(_ records: [SharedRemoval]) -> Set<String> {
        Set(records.map(\.key))
    }

    func hasLocalChanges(directory: URL, recycled: RecycledCopies? = nil) -> Bool {
        let local = SharedRemoval.local(directory: directory, root: root, recycled: recycled)
        return !Self.keys(local).isSubset(of: localHistory)
    }

    func access(local: Set<String>, since: Int? = nil, device: MacDevice? = nil, currentRoot: String? = nil) -> AnalysisAccess {
        var folders = local.union(previousRoots ?? [])
        // A user-selected alias may start inside an excluded subtree. Until a
        // new shared snapshot is verified, do not infer a relative mapping.
        if let currentRoot, currentRoot != root, !currentRoot.isEmpty { folders.insert(currentRoot) }
        if pending { folders.insert(root) }
        let shared = SharedRead(root: root, service: service)
        guard let page else { return AnalysisAccess(folders: folders, token: quarantineToken, shared: shared) }
        var rules = Set(page.folders)
        if let since {
            for (folder, epoch) in page.history where epoch > since { rules.insert(folder) }
        }
        #if LUMA2
        let settings = LibrarySettings()
        folders.formUnion(FolderAIRules(root: root, service: service).projected(rules, target: settings.destination))
        #else
        for folder in rules { folders.insert(folder == "." ? root : root + "/" + folder) }
        #endif
        var policy = AnalysisAccess(folders: folders, token: quarantineToken ?? page.token, shared: shared, device: device)
        policy.purgedPhotos = page.purgedPhotos
        for record in page.deletions {
            let path = root + "/" + record.location
            let existing = policy.deleted[path]?[record.frame] ?? 0
            policy.deleted[path, default: [:]][record.frame] = max(existing, record.revision ?? 0)
        }
        return policy
    }
}

extension SharedLibrary {
    func protection() throws -> SharedProtection? {
        guard fm.fileExists(atPath: policyURL.path) else { return nil }
        return try JSONDecoder().decode(SharedProtection.self, from: Data(contentsOf: policyURL))
    }

    private func persist(_ value: SharedProtection) throws {
        try JSONEncoder().encode(value).write(to: policyURL, options: .atomic)
    }

    func quarantine(root: String, device: LibraryDevice, revokedPairing: String? = nil) throws {
        let prior = try protection()
        let token = UUID().uuidString
        let roots = prior?.roots(except: root) ?? []
        try persist(SharedProtection(root: root, service: prior?.service ?? device.serviceID,
                                     page: prior?.page, pending: true, quarantineToken: token,
                                     revokedPairing: revokedPairing ?? prior?.revokedPairing,
                                     previousRoots: roots, initialSync: prior?.initialSync ?? (prior?.page == nil)))
        let directory = policyURL.deletingLastPathComponent()
        SemanticService(directory: directory).cancel()
        let lifecycle = AnalysisLifecycle(directory: directory)
        try lifecycle.reconcile([], access: AnalysisAccess(folders: roots.union([root])))
        let index = try SemanticIndex(directory: directory)
        try index.commitPolicy(token, epoch: index.policyEpoch())
    }

    func reconcileProtection(_ device: LibraryDevice, root: String, flag: StopFlag? = nil) throws -> Int {
        let directory = policyURL.deletingLastPathComponent()
        let prior = try protection()
        let index = try SemanticIndex(directory: directory)
        let applied = try index.policyEpoch()
        let committed = try index.policyToken()
        let initial = applied == 0 && (prior?.initialSync ?? (prior?.page == nil || (prior?.pending == true && committed == nil)))
        var request = prior?.page?.stamp ?? [:]
        if let prior, prior.service != device.serviceID {
            try quarantine(root: root, device: device)
            throw fault("设备服务身份已更改，无法自动合并旧图库")
        }
        // An AI-only exchange never publishes or acknowledges local recycle records.
        let history = inventory == .shared ? SharedRemoval.local(directory: directory, root: root) : []
        let localHistory = inventory == .shared ? SharedProtection.keys(history) : (prior?.localHistory ?? [])
        var records = history.filter { record in
            prior?.localHistory.contains(record.key) != true
        }[...]
        var policy: ProtectionPage?
        repeat {
            request["initialSync"] = initial
            if !records.isEmpty {
                var size = min(records.count, 200)
                while true {
                    request["records"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Array(records.prefix(size))))
                    if try JSONSerialization.data(withJSONObject: request).count <= 3 * 1024 * 1024 { break }
                    guard size > 1 else { throw fault("单条回收记录过大") }
                    size /= 2
                }
                records.removeFirst(size)
            }
            try flag?.checkpoint()
            let response = try device.call("protection.sync", request)
            if response["rollback"] as? Bool == true {
                try quarantine(root: root, device: device)
                throw fault("服务端缺少已应用的删除或排除记录，已暂停共享分析")
            }
            let page = try JSONDecoder().decode(ProtectionPage.self, from: JSONSerialization.data(withJSONObject: response))
            if policy == nil, page.more != nil || !records.isEmpty {
                try persist(SharedProtection(root: root, service: device.serviceID, page: page, pending: true, previousRoots: prior?.roots(except: root), initialSync: initial))
            }
            guard page.epoch >= applied else {
                try quarantine(root: root, device: device)
                throw fault("服务端 AI 记录早于本机，已暂停共享分析")
            }
            if request["after"] != nil, var existing = policy {
                guard page.token == existing.token else { throw fault("共享规则变化，请重试") }
                existing.folders += page.folders
                existing.history.merge(page.history, uniquingKeysWith: max)
                existing.deletions += page.deletions
                if let restored = page.restored {
                    existing.restored = (existing.restored ?? []) + restored
                }
                if let invalid = page.invalidGemma {
                    existing.invalidGemma = (existing.invalidGemma ?? [:]).merging(invalid, uniquingKeysWith: max)
                }
                existing.more = page.more
                policy = existing
            } else { policy = page }
            request = page.stamp
            if let more = page.more, records.isEmpty { request["after"] = more }
        } while !records.isEmpty || request["after"] != nil
        guard let page = policy else { throw fault("共享保护记录不完整") }
        var value = SharedProtection(root: root, service: device.serviceID, page: page, pending: true)
        value.previousRoots = prior?.roots(except: root)
        value.localHistory = localHistory
        value.initialSync = initial
        try persist(value)
        let service = SemanticService(directory: directory)
        service.cancel()
        let lifecycle = AnalysisLifecycle(directory: directory)
        let previous: [Shot]
        if try index.policyToken() != page.token || prior?.root != root {
            previous = try snapshot(root: root)?.photos ?? []
        } else { previous = [] }
        if page.cleared > applied {
            #if LUMA2
            try revokeMeshFollowing(service: device.serviceID)
            #endif
            try service.pauseAndClear()
        } else if let invalid = page.invalidGemma {
            let cleared = Set(invalid.compactMap { frame, epoch in epoch > applied ? frame : nil })
            try index.remove(.semantic, sources: cleared)
        }
        value.pending = false
        value.initialSync = false
        let local = Set(LibrarySettings().aiExclusions)
        // Offline clients may have missed both deletion and restoration.
        // Fence the old revision during cleanup only. A verified replacement
        // remains readable in the following inventory.
        var historical = page
        if page.epoch > applied { historical.deletions += page.restored ?? [] }
        let cleanup = SharedProtection(root: root, service: device.serviceID, page: historical,
                                       pending: false, previousRoots: value.previousRoots)
        try lifecycle.reconcile(previous, access: cleanup.access(local: local, since: applied), protection: cleanup)
        try index.commitPolicy(page.token, epoch: page.epoch)
        try persist(value)
        guard try device.call("protection.ack", page.stamp)["accepted"] as? Bool == true else {
            try quarantine(root: root, device: device)
            throw fault("共享保护记录已变更，请重试")
        }
        return page.epoch
    }
}
