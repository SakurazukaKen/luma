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
    let rows: [Row]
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
                       received: (Int) -> Void = { _ in }) throws {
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
            request["cursor"] = state.cursor
            let response = try call("semantic.sync", request)
            try flag.checkpoint()
            try check()
            do { try SharedResultFailure.requireOK(response) }
            catch SharedResultFailure.disabled {
                try dropMirror()
                throw SharedResultFailure.disabled
            }
            let delta = try JSONDecoder().decode(MirrorPage.self, from: JSONSerialization.data(withJSONObject: response))
            guard delta.profile == profile.remoteID, delta.token == page.token, delta.reset || state.cursor != nil,
                  !delta.cursor.isEmpty, delta.complete || delta.cursor != state.cursor else {
                throw SharedResultFailure.incompatible
            }
            state.cursor = delta.cursor
            state.complete = delta.complete
            if delta.reset { state.lastSync = nil }
            if state.complete { state.lastSync = Date() }
            try apply(delta, state: state, replacing: prior, allowed: allowed)
            prior = state
            received(delta.rows.filter { $0.frame != nil && allowed[policy.root + "/" + $0.location] == $0.frame }.count)
        } while !state.complete
    }
}

// Only data files. Local bundled code verifies all pinned hashes before any
// deserialization. Publish the whole directory at once, never replace a model.
extension SemanticEncoder {
    static func installModel(_ call: (String, [String: Any]) throws -> [String: Any],
                             runtime: URL, resources: URL, flag: StopFlag = StopFlag()) throws {
        let destination = runtime.appendingPathComponent("model")
        guard !fm.fileExists(atPath: destination.path) else { throw fault("已有模型，请选择新环境") }
        let stage = runtime.appendingPathComponent(".download-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        for name in ["config.json", "preprocessor_config.json", "special_tokens_map.json",
                     "tokenizer_config.json", "tokenizer.json", "model.safetensors"] {
            let url = stage.appendingPathComponent(name)
            try Data().write(to: url, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            var offset = 0, size: Int?
            repeat {
                try flag.checkpoint()
                // Release JSON and base64 buffers before fetching the next 2 MiB.
                try autoreleasepool {
                    let result = try call("semantic.model", [
                        "profile": SemanticProfile.sharedID, "name": name, "offset": offset])
                    guard result["state"] as? String == "ok", let expected = result["size"] as? Int,
                          name == "model.safetensors" ? expected == 3_526_204_360 : expected <= 40_000_000,
                          size == nil || size == expected, let text = result["data"] as? String,
                          let chunk = Data(base64Encoded: text), !chunk.isEmpty, offset + chunk.count <= expected
                    else { throw fault("NAS 模型文件不可用或版本不匹配，请检查服务配置") }
                    size = expected
                    try handle.write(contentsOf: chunk)
                    offset += chunk.count
                }
            } while offset != size
        }
        try flag.checkpoint()
        _ = try SemanticEncoder(runtime: runtime, resources: resources, model: stage).text("校验")
        try flag.checkpoint()
        guard renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw fault("无法保存已核验模型，请检查目录权限和已有文件")
        }
    }
}
