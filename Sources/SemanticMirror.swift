import Foundation

struct MirrorState: Codable, Equatable {
    let service: String
    let root: String
    let profile: String
    let policy: String
    let folders: Set<String>
    var cursor: String?
    var lastSync: Date?
    var complete = false
}

struct MirrorPage: Decodable {
    struct Row: Decodable {
        let location: String
        let frame: String?
        let vector: Data?
    }
    let token: String
    let profile: String
    let reset: Bool
    let complete: Bool
    let cursor: String
    var rows: [Row]
}

extension SharedLibrary {
    func syncSemantics(_ device: MacDevice, snapshot: SharedSnapshot, service: SemanticService, flag: StopFlag) throws {
        guard let settings = service.settings, settings.syncEnabled, !settings.paused else { return }
        let root = snapshot.state.root
        guard snapshot.state.complete, let saved = try protection(), saved.root == root,
              saved.service == device.serviceID, !saved.pending, saved.page != nil else {
            throw fault("请先同步共享图库和 AI 排除记录")
        }
        let access = saved.access(local: Set(LibrarySettings().aiExclusions))
        try access.checkRuntime(settings.runtime)
        // The local encoder verifies the pinned tokenizer, weights and dependency versions.
        _ = try service.queries.sync { try service.query("校验") }
        let index = try SemanticIndex(directory: service.directory)
        do {
            try index.receiveMirror(snapshot: snapshot, policy: saved, access: access, flag: flag,
                check: {
                    guard try self.checkpoint()?.cursor == snapshot.state.cursor, service.settings == settings else {
                        throw fault("共享索引已变化，请重试")
                    }
                }, call: device.call)
        } catch DeviceFailure.unauthorized {
            try quarantine(root: root, device: device)
            throw DeviceFailure.unauthorized
        } catch SharedResultFailure.changed {
            try quarantine(root: root, device: device)
            throw SharedResultFailure.changed
        }
    }
}

enum SharedResultFailure: LocalizedError {
    case changed, inventory, disabled, incompatible, offline
    var errorDescription: String? {
        switch self {
        case .changed: return "共享保护记录已变更，请重新同步共享图库"
        case .inventory: return "NAS 清单已变化，请续传共享图库"
        case .disabled: return "服务端未启用对应模块"
        case .incompatible: return "服务端版本或同步内容不兼容"
        case .offline: return "NAS 暂不可用，已保留本机结果"
        }
    }

    static func requireOK(_ response: [String: Any]) throws {
        switch response["state"] as? String {
        case "ok": return
        case "changed": throw Self.changed
        case "inventory": throw Self.inventory
        case "disabled": throw Self.disabled
        case "offline": throw Self.offline
        default: throw Self.incompatible
        }
    }
}

extension SemanticIndex {
    // Receive an independent stream per model. A local decision to publish
    // cached Gemma data never launches an encoder or changes the active model.
    func receiveMirror(snapshot: SharedSnapshot, policy: SharedProtection, access: AnalysisAccess, flag: StopFlag,
                       check: () throws -> Void, call: (String, [String: Any]) throws -> [String: Any],
                       localFrames: Set<String>? = nil, received: ([String]) -> Void = { _ in }) throws {
        guard profile.supportsMirror, let page = policy.page, !policy.pending, snapshot.state.complete,
              policy.root == snapshot.state.root, page.token == access.token else { throw SharedResultFailure.changed }
        var state = MirrorState(service: policy.service, root: policy.root, profile: profile.remoteID,
                                policy: page.token, folders: access.folders)
        var prior = try mirrorState()
        if let prior, prior.service == state.service, prior.root == state.root, prior.profile == state.profile,
           prior.policy == state.policy, prior.folders == state.folders { state = prior }
        var allowed = [String: String]()
        for shot in snapshot.photos where access.allows(shot) { allowed[shot.id] = shot.frameVersion }
        repeat {
            try flag.checkpoint()
            try check()
            var request: [String: Any] = ["profile": profile.remoteID, "token": page.token, "inventory": snapshot.state.cursor]
            if localFrames != nil {
                request["manifest"] = true
                request["dimensions"] = profile.dimensions
            }
            request["cursor"] = state.cursor
            let response = try call("semantic.sync", request)
            try flag.checkpoint()
            try check()
            do { try SharedResultFailure.requireOK(response) }
            catch SharedResultFailure.disabled {
                try dropMirror()
                throw SharedResultFailure.disabled
            }
            var delta = try JSONDecoder().decode(MirrorPage.self, from: JSONSerialization.data(withJSONObject: response))
            guard delta.profile == profile.remoteID, delta.token == page.token, delta.reset || state.cursor != nil,
                  !delta.cursor.isEmpty, delta.complete || delta.cursor != state.cursor else {
                throw SharedResultFailure.incompatible
            }
            var frames = delta.rows.compactMap { row -> String? in
                allowed[policy.root + "/" + row.location] == row.frame ? row.frame : nil
            }
            #if LUMA2
            if let localFrames {
                guard response["dimensions"] as? Int == profile.dimensions, response["version"] == nil else {
                    throw SharedResultFailure.incompatible
                }
                frames = try resolve(&delta, root: policy.root, inventory: snapshot.state.cursor,
                                    allowed: allowed, local: localFrames, check: check, call: call)
                try flag.checkpoint()
                try check()
            }
            #endif
            state.cursor = delta.cursor
            state.complete = delta.complete
            if delta.reset { state.lastSync = nil }
            if state.complete { state.lastSync = Date() }
            try apply(delta, state: state, replacing: prior, allowed: allowed)
            prior = state
            received(frames)
        } while !state.complete
    }
}

#if LUMA2
private extension SemanticIndex {
    // Keep the page and its cursor together until every missing frame has
    // been fetched and validated. A disconnect replays only this page.
    func resolve(_ page: inout MirrorPage, root: String, inventory: String, allowed: [String: String],
                 local: Set<String>, check: () throws -> Void,
                 call: (String, [String: Any]) throws -> [String: Any]) throws -> [String] {
        var missing = [String: String](), vectors = [String: Data]()
        guard page.rows.count <= 200 else { throw SharedResultFailure.incompatible }
        for row in page.rows {
            guard let frame = row.frame, allowed[root + "/" + row.location] == frame,
                  vectors[frame] == nil, missing[frame] == nil else { continue }
            if local.contains(frame), let bytes = try gemmaVector(frame) {
                vectors[frame] = bytes
            } else if !page.reset, let bytes = try mirroredVector(frame, allowed: allowed) {
                vectors[frame] = bytes
            } else {
                missing[frame] = row.location
            }
        }
        let requested = Array(missing.keys)
        if !missing.isEmpty {
            let fetch = missing.map { ["location": $0.value, "frame": $0.key] }
            try check()
            let result = try call("semantic.sync", ["profile": profile.remoteID, "dimensions": profile.dimensions,
                "token": page.token, "inventory": inventory, "fetch": fetch])
            try SharedResultFailure.requireOK(result)
            guard result["token"] as? String == page.token, result["profile"] as? String == profile.remoteID,
                  result["dimensions"] as? Int == profile.dimensions, result["version"] == nil,
                  let rows = result["rows"] as? [[String: String]] else { throw SharedResultFailure.incompatible }
            for row in rows {
                guard let frame = row["frame"], let location = row["location"],
                      missing.removeValue(forKey: frame) == location,
                      let vector = row["vector"], let data = Data(base64Encoded: vector)
                else { throw SharedResultFailure.incompatible }
                vectors[frame] = data
            }
            guard missing.isEmpty else { throw SharedResultFailure.incompatible }
        }
        page.rows = page.rows.map { row in
            .init(location: row.location, frame: row.frame, vector: row.frame.flatMap { vectors[$0] })
        }
        return requested
    }
}
#endif
