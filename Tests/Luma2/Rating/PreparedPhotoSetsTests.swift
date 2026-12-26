import Foundation

func checkPreparedPhotoSets(_ temporary: URL, jpeg: Data) throws {
    let service = "sets-peer", token = "sets-policy", library = UUID()
    let scope = Ratings.sharedSetLibrary(service: service, id: library)
    let flag = StopFlag()
    let face = FaceDetection(box: [0.1,0.1,0.3,0.3], eyes: [[0.15,0.2],[0.25,0.2]], confidence: 0.98,
                             vector: [1] + Array(repeating: Float(0), count: FaceDetection.dimensions - 1))
    var saved = [String: [String: Any]](), sends = 0, fetches = 0
    func server(_ op: String, _ payload: [String: Any]) throws -> [String: Any] {
        guard op == "sets.suggestions", payload["token"] as? String == token,
              payload["library"] as? String == library.uuidString.lowercased() else { throw fault("套图库错误") }
        if payload["manifest"] as? Bool == true { return ["state":"ok", "signatures":Array(saved.keys)] }
        let key = payload["signature"] as! String
        if let result = payload["result"] as? [String: Any] {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
            guard !text.contains("jpg"), !text.contains("vector"), !text.contains("folder"),
                  !text.contains("box"), saved[key] == nil else { throw fault("自动套图携带了原始资料或重复发送") }
            saved[key] = result
            sends += 1
            return ["state":"ok", "accepted":true]
        }
        fetches += 1
        return ["state":"ok", "result":saved[key]!]
    }
    for mac in ["A", "B"] {
        let dir = temporary.standardizedFileURL.appendingPathComponent("自动分套-" + mac)
        let db = try Ratings(dir.appendingPathComponent("ratings.sqlite"))
        let index = try SemanticIndex(directory: dir)
        var photos = [Shot]()
        for i in 1...4 {
            let name = "\(i).jpg"
            try (jpeg + Data([UInt8(i)])).write(to: dir.appendingPathComponent(name))
            var shot = assemble([["", name]], root: dir.path)[0].identified(nil)
            shot.evidence?.capture = Capture(captured: "2026:07:01 12:00:0\(i)")
            try db.index([shot], receipts: [:])
            try index.analyzeFaces(shot, access: .init(folders: []), detect: { _ in [face] }, authorized: { true })
            if i == (mac == "A" ? 2 : 3) { try db.set(shot, 5) }
            shot.sharedRevision = i
            shot.sharedDigests = [name:shot.frameVersion!]
            photos.append(shot)
        }
        try index.commitPolicy(token, epoch: 1)
        let access = AnalysisAccess(folders: [], token: token, shared: SharedRead(root: dir.path, service: service))
        let state = LibraryCheckpoint(root: dir.path, cursor: mac, total: 4, complete: true, lastSync: nil,
                                      excluded: [], aiExcluded: [], protected: true, ratingService: service)
        let snapshot = SharedSnapshot(state: state, photos: photos)
        func mirror(_ count: Int) throws {
            let name = SemanticProfile.gemma560.remoteID
            let stored = MirrorState(service: service, root: dir.path, profile: name, policy: token,
                                     folders: [], cursor: mac, complete: true)
            let vector = ([Float(1)] + Array(repeating: Float(0), count: SemanticEncoder.bytes / 4 - 1))
                .withUnsafeBytes { Data($0) }
            let rows: [MirrorPage.Row] = photos.prefix(count).map {
                .init(location: String($0.id.dropFirst(dir.path.count + 1)), frame: $0.frameVersion, vector: vector)
            }
            try index.apply(MirrorPage(token: token, profile: name, reset: true, complete: true, cursor: mac, rows: rows),
                            state: stored, replacing: index.mirrorState(),
                            allowed: Dictionary(uniqueKeysWithValues: photos.map { ($0.id, $0.frameVersion!) }))
        }
        func sync() throws -> Bool {
            try db.exchangeAutomaticSets(snapshot: snapshot, library: library, service: service,
                                         token: token, access: access, flag: flag, check: {}, call: server)
        }
        func catalog() throws -> PhotoSetCatalog {
            let current = try Ratings(db.url)
            let groups = try current.photoSetCatalog(photos, matching: photos, libraryID: scope, access: access, flag: flag)
            return try current.selectingCovers(in: groups, libraryID: scope, using: RatingSnapshot(current), flag: flag)
        }
        try mirror(0)
        guard try !sync(), try catalog().groups.isEmpty else { throw fault("仅有人脸不能创建待整理") }
        try mirror(3)
        guard try sync(), try !sync(), sends == 1, fetches == (mac == "A" ? 0 : 1) else {
            throw fault("已有索引应按日生成一次，第二台 Mac 直接复用")
        }
        // A normal inventory scan repeatedly reconciles excluded frames.
        // It must not evict a different day's already synchronized result.
        let other = PreparedPhotoSetDay(day: "2026-07-02", signature: "other", frames: ["old-frame"],
                                       decisions: [:], covers: [:])
        try index.storePreparedDay(other, policy: token, generation: index.analysisGeneration())
        try index.remove(frames: ["old-frame"], missing: [dir.path + "/missing"])
        guard try index.preparedDay(other.day, signature: other.signature) == nil,
              try !sync(), sends == 1, fetches == (mac == "A" ? 0 : 1) else {
            throw fault("清理另一日的旧画面不应清空已同步的套图或触发重新下载")
        }
        let result = try catalog()
        guard result.groups.count == 1, let group = result.groups.first, group.photos.count == 3,
              group.cover.stem == "2", group.suggestedCover == db.identity(photos[1]),
              try db.photoSetRevision(scope) == 0 else { throw fault("未提取特征的第四张不应参与分套，高星封面应跨设备固定") }
        if mac == "B" {
            var pin = PhotoSetOperation(moved: [], offset: nil)
            pin.chooseCover(db.identity(photos[0]), for: group, in: result.records)
            try db.commitPhotoSet(pin, library: scope)
            try mirror(4)
            let offline = try db.exchangeAutomaticSets(snapshot: snapshot, library: library, service: service,
                token: token, access: access, flag: flag, check: {}, call: { _, _ in ["state": "inventory"] })
            guard offline, try catalog().groups.first?.photos.count == 4, sends == 1 else {
                throw fault("清单落后时也应从已核验的索引生成本机结果")
            }
            _ = try sync()
            guard sends == 2, try catalog().groups.first?.cover.stem == "1" else {
                throw fault("补齐新特征不能覆盖手选主图")
            }
        }
    }
    print("PASS · 两台 Mac 自动同步已索引成员和高星封面，避免重复上传并保留手选主图")
}
