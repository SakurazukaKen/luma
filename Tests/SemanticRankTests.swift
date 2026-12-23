import Foundation
import SQLite3

// Existing Large 256 rows are a fixture. Observe every result through the
// production query queue, including changes committed by another connection.
func checkSemanticRank(_ base: URL) throws {
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    try checkSemanticPhotoSets(base.appendingPathComponent("sets"))
    try checkSemanticProfiles(base.appendingPathComponent("profiles"))
    let index = try SemanticIndex(directory: base)
    let stopped = StopFlag()
    stopped.stop()
    guard (try? index.rank([], query: nil, flag: stopped)) == nil else {
        throw fault("取消后即使没有候选，也不能返回未分析结果")
    }

    func vector(_ x: Float, _ y: Float = 0) -> SemanticVector {
        var bytes = [x, y].withUnsafeBytes { Data($0) }
        bytes.append(Data(count: SemanticEncoder.bytes - bytes.count))
        return SemanticVector(profile: .large16, bytes: bytes)
    }
    let positive = vector(1), negative = vector(-1)
    try seedOldFrames(base, images: ["x": positive, "y": vector(0, 1), "bad": vector(.nan),
                                     "minus": negative, "zero": vector(-0.0, -1),
                                     "small": vector(0.6, 0.8), "below": vector(-0.6, 0.8)])
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    try db.index([], receipts: [:])
    func copy(_ name: String, _ digest: String, _ focal: Double?) -> Shot {
        let path = base.path + "/" + name
        let proof = PhotoEvidence(digest: digest, stamp: nil, changeSeconds: -1, changeNanos: -1,
                                  capture: Capture(focalLength: focal))
        return Shot(folder: path, stem: "one", files: ["one.jpg"], raw: nil, jpg: "one.jpg", id: path + "/one",
                    format: "JPG", date: name, evidence: proof, sharedRevision: 1)
    }
    let a = copy("a", "x", 85), z = copy("z", "x", 35), m = copy("m", "y", 85)
    let u = copy("u", "pending", nil), v = copy("v", "pending", nil), bad = copy("private", "bad", nil)
    let photos = [a, z, m, u, v, bad]
    let policy = AnalysisAccess(folders: [base.path + "/PRIVATE"], token: "one")
    let service = SemanticService(directory: base, resources: base)
    let settings = SemanticSettings(runtime: base.appendingPathComponent("absent"))
    try service.configure(settings)
    try index.commitPolicy("one", epoch: 1)
    var state = MirrorState(service: "test", root: base.path, profile: "semantic/Siglip2-787800c8-sRGB2560-v1",
                            policy: "one", folders: policy.folders, cursor: "1", complete: true)
    func replace(_ first: SemanticVector, _ last: SemanticVector, prior: MirrorState?) throws {
        let page = MirrorPage(token: state.policy, profile: state.profile, reset: prior == nil, complete: true,
                              cursor: state.cursor!, rows: [.init(location: "a/one", frame: "x", vector: first.bytes),
                                                          .init(location: "z/one", frame: "x", vector: last.bytes)])
        try index.apply(page, state: state, replacing: prior, allowed: [a.id: "x", z.id: "x"])
    }
    try replace(negative, positive, prior: nil)

    let focal = PhotoSearch(include: [.focalLength(85, 85)])
    func run(_ query: SemanticVector?, search: PhotoSearch = PhotoSearch(),
             access: AnalysisAccess? = nil, source: [Shot]? = nil,
             order: SavedView.Order? = nil, people: PersonIndex? = nil) throws -> SearchScope.Results {
        try service.queries.sync {
            let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false,
                                    connected: false, filter: .all, search: search, order: order, people: people)
            return try scope.semanticResults(source ?? photos, access: access ?? policy,
                                             index: service.activeIndex(), vector: query, keep: m.id, flag: StopFlag())
        }
    }
    func hits(_ query: SemanticVector?, _ expected: [String], eligible: Int = 3, coverage: Int = 2,
              search: PhotoSearch = PhotoSearch(), access: AnalysisAccess? = nil, source: [Shot]? = nil) throws {
        let result = try run(query, search: search, access: access, source: source)
        guard result.photos.map(\.date) == expected, result.counts.eligible == eligible,
              result.counts.coverage == coverage, result.counts.offline == expected.count,
              result.counts.migratable == 0, result.selected == expected.firstIndex(of: "m") else {
            throw fault("代表副本、严格条件、覆盖、离线或选中项有误，应为 \(expected)，得到 \(result.photos.map(\.date))")
        }
    }
    try hits(positive, ["z", "m"])
    try hits(negative, ["a", "m"])
    try hits(nil, ["v"])
    var local = photos
    for i in local.indices { local[i].sharedRevision = nil }
    try hits(positive, ["z", "m", "a"], eligible: 5, coverage: 3, source: local)
    let pending = try run(nil, source: local, order: .descending)
    guard pending.photos.map(\.id) == [v.id, u.id], pending.counts.eligible == 5, pending.counts.coverage == 3 else {
        throw fault("本机目录待分析列表须按指定顺序保留每个副本")
    }
    let rated = PhotoSearch(include: [.stars(4, nil)])
    try db.set(a, 5)
    try hits(positive, ["z"], eligible: 1, coverage: 1, search: rated)
    try db.set(z, 1)
    try hits(positive, [], eligible: 0, coverage: 0, search: rated)
    try db.mark(a, "tag:机位：仰拍", true)
    try db.mark(z, "tag:背景：花朵", true)
    let scene = PhotoSearch(include: [.pitch(.up), .background("花朵"), .focalLength(85, 85)])
    try hits(positive, ["a"], eligible: 1, coverage: 1, search: scene)
    try db.mark(a, "tag:背景：花朵", false)
    try hits(positive, [], eligible: 0, coverage: 0, search: scene)
    var people = PersonIndex(corrections: db.identities.corrections)
    people.models["one"] = ["青"]
    people.frames[db.annotationFrame(a)!] = [.init(edit: nil, options: [.model: ["one": "候选依据"]])]
    let candidates = PhotoSearch(include: [.model("青")], candidates: true)
    let evidence = try run(positive, search: candidates, people: people)
    guard evidence.photos.map(\.id) == [z.id], evidence.evidence == [a.id: ["候选依据"], z.id: ["候选依据"]] else {
        throw fault("按身份合并不应丢失严格范围内的逐副本候选依据")
    }
    // The malformed local row must never be scored outside the strict scope.
    let unrestricted = AnalysisAccess(folders: [], token: "one")
    try hits(positive, ["m", "a"], eligible: 2, search: focal, access: unrestricted)
    guard (try? run(positive, access: unrestricted)) == nil,
          (try? run(SemanticVector(profile: .large16, bytes: Data()))) == nil else {
        throw fault("无效查询或异常索引行必须拒绝")
    }
    var alternate = settings
    alternate.selected = .large
    try service.configure(alternate)
    guard (try? run(positive)) == nil else { throw fault("查询与索引版本不匹配") }
    try hits(SemanticVector(profile: .large, bytes: Data([0, 0, 128, 63]) + Data(count: 3068)), [], coverage: 0)
    try service.configure(settings)
    try hits(positive, ["z", "m"])
    var revoked = policy
    revoked.deleted[z.id] = ["x": 1]
    try hits(positive, ["m", "a"], access: revoked)
    var changed = photos
    changed[1] = copy("z", "new", 85)
    try hits(positive, ["m", "a"], eligible: 4, source: changed)
    try hits(nil, ["z", "v"], eligible: 4, source: changed)
    try hits(positive, ["z", "m"])
    try db.identities.record(PhotoCorrection(date: Date(), copy: PhotoCopy(a)!, action: .split("separate")))
    try hits(positive, ["z", "m", "a"], eligible: 4, coverage: 3)
    try db.identities.record(PhotoCorrection(date: Date(), copy: PhotoCopy(a)!, action: .undo("separate")))
    let previous = state
    state.cursor = "2"
    try replace(negative, negative, prior: previous)
    try hits(positive, ["m", "z"])
    try index.dropMirror()
    try hits(positive, ["z", "m"])
    // The two zero projections interleave in descending path order. Inverting
    // the query flips the score groups only, including equal negative scores.
    let columns = ["minus", "zero", "x", "small", "y", "below"]
    let many = (0..<6144).map { copy(String(format: "r%05d", $0), columns[$0 % 6], nil) }
    let groups = [[2], [3], [4, 1], [5], [0]]
    for (query, order) in [(positive, groups), (negative, Array(groups.reversed()))] {
        let expected = order.flatMap { group in
            many.indices.reversed().compactMap { group.contains($0 % 6) ? many[$0].id : nil }
        }
        let sorted = try index.rank(many, query: query, flag: StopFlag())
        guard sorted.coverage == many.count, sorted.photos.map(\.id) == expected else {
            throw fault("正负、零分或并列照片的精确顺序错误")
        }
    }
    // Inject concurrent commits at the point a caller supplies the first
    // photo identity. A new origin cannot revoke a read, but a removal can.
    let interrupted = StopFlag()
    let cancelled = try? index.rank([a, m], query: positive, flag: interrupted) { shot in
        interrupted.stop()
        return db.identity(shot)
    }
    guard cancelled == nil else { throw fault("检索中途停止后仍发布了结果") }
    let writer = try SemanticIndex(directory: base)
    var written = false
    let concurrent = try index.rank([a, m], query: positive, flag: StopFlag()) { shot in
        if shot.id == a.id { written = (try? writer.rememberPreview(v)) != nil }
        return db.identity(shot)
    }
    guard written, concurrent.photos.map(\.id) == [a.id, m.id] else { throw fault("新增来源中断了检索") }
    var removed = false
    let revokedResult = try? index.rank([a, m], query: positive, flag: StopFlag()) { shot in
        if shot.id == a.id { removed = (try? writer.remove(.semantic, sources: ["x"])) != nil }
        return db.identity(shot)
    }
    guard removed, revokedResult == nil else { throw fault("检索期间已清理的向量仍可显示") }
    try hits(positive, ["m"], coverage: 1)
    try hits(nil, ["z", "v"], coverage: 1)
    try index.clear()
    try hits(positive, [], coverage: 0)
    try hits(nil, ["z", "v", "m"], coverage: 0)
    try index.commitPolicy("two", epoch: 2)
    guard (try? run(positive)) == nil else { throw fault("旧授权仍可查询") }
    print("PASS · exact semantic order, alternate copies, scoped pending, replacement, policy, clear and cancellation")
}

private func seedOldFrames(_ base: URL, images: [String: SemanticVector]) throws {
    var handle: OpaquePointer?
    defer { sqlite3_close(handle) }
    let url = base.appendingPathComponent(SemanticIndex.namespace + ".sqlite")
    guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
        throw fault("无法打开旧索引样本")
    }
    for (key, vector) in images {
        let hex = vector.bytes.map { String(format: "%02x", $0) }.joined()
        let sql = "INSERT INTO image_l16_256 VALUES('\(key)',X'\(hex)'); INSERT INTO frame_l16_256 VALUES('\(key)','\(key)',X'00')"
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw fault("旧索引样本写入失败") }
    }
}
