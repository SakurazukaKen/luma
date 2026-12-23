import Foundation

// Run as a command line client only. Never load or save a pairing in Keychain.
@main
enum FirstSync {
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func run() throws {
        let args = CommandLine.arguments
        guard args.count == 4,
              let n = Int(args[2]), [1000, 10000, 300000, 500000].contains(n),
              dir(args[1]).deletingLastPathComponent().path == "/tmp",
              dir(args[1]).lastPathComponent.hasPrefix("luma90."),
              dir(args[1]).resolvingSymlinksInPath() == home.resolvingSymlinksInPath(),
              ProcessInfo.processInfo.environment["TMPDIR"] == args[1]
        else { throw fault("请通过隔离的首次同步测试运行") }
        let url = home.appendingPathComponent("ratings.sqlite")
        let root = home.appendingPathComponent("unmounted").path
        let restart = args[3] == "restart"
        guard fm.fileExists(atPath: url.path) == restart, !fm.fileExists(atPath: root)
        else { throw fault("需要空库或刚刚同步的离线图库") }
        let start = now
        let db = try Ratings(url)
        let shared = try SharedLibrary(db.url)
        var seconds = [String: Double]()
        func next(_ phase: String) throws {
            print(phase)
            fflush(stdout)
            guard readLine() == "continue" else { throw fault("同步阶段已中断") }
        }
        var snapshot: SharedSnapshot?
        if !restart {
            guard let port = UInt16(args[3]), let invitation = readLine() else { throw fault("没有配对信息") }
            let device = try MacDevice.pair(host: "127.0.0.1", port: port, code: invitation, name: "合成首轮")
            seconds["pair"] = now - start
            try next("inventory")
            let inventory = now
            while !(try shared.receive(device, root: root)).complete {}
            snapshot = try shared.snapshot(root: root)
            guard let snapshot else { throw fault("共享快照缺失") }
            seconds["inventory"] = now - inventory
            try next("ratings")
            let ratings = now
            let ids = Set(snapshot.photos.compactMap(db.identities.corrections.sharedDigest))
            guard ids.count == n else { throw fault("照片身份数异常") }
            try db.index([], receipts: [:])
            try db.identities.prepareSharing(ids, legacy: [:])
            try db.exchange(device, photos: ids)
            try shared.finishRatings(cursor: snapshot.state.cursor)
            seconds["ratings"] = now - ratings
            try next("people")
            let people = now
            try db.exchangePeople(device, frames: ids)
            try db.exchangeViews(device, photos: ids)
            try db.exchangePoses(device)
            seconds["people"] = now - people
            try next("vectors")
            let vectors = now
            try mirror(snapshot, shared, device)
            seconds["vectors"] = now - vectors
            try next("disconnect")
        }
        let search = now
        if restart { snapshot = try shared.snapshot(root: root) }
        guard let snapshot, snapshot.photos.count == n + n / 10, snapshot.state.complete,
              snapshot.state.lastSync != nil, try shared.checkpoint()?.ratingsReconciled == true,
              let protection = try shared.protection(), !protection.pending, protection.page?.folders == ["a"]
        else { throw fault("清单、评分或保护记录不完整") }
        let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false, connected: false,
                                filter: .all, search: PhotoSearch(include: [.stars(4, nil)]), sharedRoot: root)
        guard let hits = scope.run(snapshot.photos, keep: nil, flag: StopFlag()),
              hits.photos.count == n / 5, hits.counts.offline == n / 5, hits.counts.migratable == 0
        else { throw fault("四星以上的离线命中数有误") }
        seconds["search"] = now - search
        let annotation = now
        let named = SearchScope(ratings: scope.ratings, excluded: [], unified: false, connected: false, filter: .all,
                                search: PhotoSearch(include: [.model("合成档案"), .stars(4, nil)]), sharedRoot: root,
                                people: try db.personIndex())
        guard let people = named.run(snapshot.photos, keep: nil, flag: StopFlag()),
              people.photos.count == n / 10, people.counts.offline == n / 10,
              people.counts.migratable == 0 else { throw fault("离线人工标注与评分交集有误") }
        seconds["named"] = now - annotation
        let rank = now
        let unit = Data([0, 0, 128, 63]) + Data(count: SemanticEncoder.bytes - 4)
        let all = SearchScope(ratings: scope.ratings, excluded: [], unified: false, connected: false,
                              filter: .all, search: PhotoSearch(), sharedRoot: root)
        let result = try all.semanticResults(snapshot.photos, access: protection.access(local: []),
            index: SemanticIndex(directory: home), vector: SemanticVector(profile: .shared, bytes: unit),
            keep: nil, flag: StopFlag())
        guard result.photos.count == n, result.counts.offline == n, result.counts.coverage == n,
              result.counts.eligible == n, result.counts.migratable == 0
        else { throw fault("离线向量命中或覆盖数异常") }
        seconds["rank"] = now - rank
        seconds["total"] = now - start
        for (shot, i) in zip(result.photos, stride(from: n - 7, through: 3, by: -10)) {
            guard shot.id == root + String(format: "/b/%06d", i) else { throw fault("合成单位向量排序错误") }
        }
        for (shot, i) in zip(people.photos, stride(from: n - 10, through: 0, by: -10)) {
            guard shot.id == root + String(format: "/b/%06d", i) else { throw fault("离线人工标注绑定错误") }
        }
        for (shot, i) in zip(hits.photos, stride(from: n - 5, through: 0, by: -5)) {
            guard shot.id == root + String(format: "/b/%06d", i),
                  db.knownStars(shot) == (i.isMultiple(of: 10) ? 4 : 5)
            else { throw fault("离线命中的副本、次序或星级不符") }
        }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw fault("无法读取内存用量") }
        let report: [String: Any] = ["seconds": seconds, "stars": hits.photos.count, "people": people.photos.count,
                                     "copies": snapshot.photos.count, "peakBytes": usage.ru_maxrss,
                                     "vectors": result.photos.count]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report), as: UTF8.self))
    }

    // Drive the same public device API and SQLite mirror without initializing
    // the encoder. The app's syncSemantics verifies weights via a real query.
    static func mirror(_ snapshot: SharedSnapshot, _ shared: SharedLibrary, _ device: MacDevice) throws {
        guard let saved = try shared.protection(), saved.service == device.serviceID, !saved.pending,
              saved.root == snapshot.state.root, let policy = saved.page, policy.folders == ["a"]
        else { throw fault("保护记录未就绪") }
        let access = saved.access(local: [])
        var allowed = [String: String]()
        for shot in snapshot.photos where access.allows(shot) { allowed[shot.id] = shot.frameVersion }
        let index = try SemanticIndex(directory: home)
        let profile = SemanticProfile.sharedID
        var state = MirrorState(service: saved.service, root: saved.root, profile: profile,
                                policy: policy.token, folders: access.folders)
        var previous: MirrorState?
        var remaining = allowed.count
        repeat {
            var request: [String: Any] = ["profile": profile, "token": policy.token, "inventory": snapshot.state.cursor]
            request["cursor"] = state.cursor
            let response = try device.call("semantic.sync", request)
            guard response["state"] as? String == "ok" else { throw fault("合成向量不可用") }
            let delta = try JSONDecoder().decode(MirrorPage.self, from: JSONSerialization.data(withJSONObject: response))
            guard delta.reset == (previous == nil), !delta.rows.isEmpty, delta.rows.count <= remaining
            else { throw fault("向量分页错误") }
            remaining -= delta.rows.count
            state.cursor = delta.cursor
            state.complete = delta.complete
            if state.complete { state.lastSync = Date() }
            try index.apply(delta, state: state, replacing: previous, allowed: allowed)
            previous = state
        } while !state.complete
        guard remaining == 0 else { throw fault("向量分页提前结束") }
    }
}
