import CryptoKit
import Foundation
import SQLite3

// Dense unit vectors with an independent integer oracle. The squared weights
// sum to 2^16. Even the largest partial dot is exact in Float (2^22 / 2^22).
private struct Signs {
    static let weights = [104, 82, 12, 16, 36, 20, 48, 108, 47, 111, 30, 40, 57, 76, 66, 39]
    var bits: UInt64

    mutating func next() -> UInt64 {
        bits &+= 0x9e3779b97f4a7c15
        var z = bits
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        return z ^ (z >> 31)
    }

    static func bytes(_ seed: Int) -> Data {
        var rng = Signs(bits: UInt64(seed))
        var values = [Float]()
        values.reserveCapacity(weights.count * 64)
        for weight in weights {
            var signs = rng.next()
            let value = Float(weight) / 2048
            for _ in 0..<64 {
                values.append(signs & 1 == 0 ? value : -value)
                signs >>= 1
            }
        }
        return values.withUnsafeBytes { Data($0) }
    }

    static func distance(_ seed: Int, _ query: Int) -> Int {
        var left = Signs(bits: UInt64(seed)), right = Signs(bits: UInt64(query))
        var sum = 0
        for weight in weights {
            sum += (left.next() ^ right.next()).nonzeroBitCount * weight * weight
        }
        return sum
    }
}

@main
enum HotSemantic {
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4, args[1].hasPrefix("/tmp/luma90."),
              let n = Int(args[2]), [1000, 10000, 300000, 500000].contains(n),
              ["shared", "local"].contains(args[3]),
              dir(args[1]).lastPathComponent == "luma90.\(n).\(args[3])",
              dir(args[1]).resolvingSymlinksInPath() == home.resolvingSymlinksInPath(),
              ProcessInfo.processInfo.environment["TMPDIR"] == args[1],
              !SemanticIndex.exists(in: home) else { throw fault("请使用 check-mac.sh --semantic 与独立空目录") }
        let shared = args[3] == "shared", start = now
        let db = try Ratings(home.appendingPathComponent("ratings.sqlite"))
        try db.index([], receipts: [:])
        let root = home.appendingPathComponent("unmounted").path
        var access = AnalysisAccess(folders: [root + "/c"], token: "synthetic")
        let shots = inventory(n, root: root, shared: shared)
        for i in stride(from: 50, to: n, by: 101) {
            let shot = shots[n / 20 + i]
            access.deleted[shot.id] = [shot.frameVersion!: shot.sharedRevision ?? 0]
        }
        let service = SemanticService(directory: home, resources: home)
        // A placeholder settings file selects the active profile. No runtime,
        // encoder, original, image or network service is opened.
        try service.configure(SemanticSettings(runtime: home.appendingPathComponent("absent")))
        try seed(shots, n: n, root: root, shared: shared, access: access)
        let seconds = now - start
        let path = home.appendingPathComponent(SemanticIndex.namespace + ".sqlite").path
        let size = try fm.attributesOfItem(atPath: path)[.size]!
        var samples = ["all": [Double](), "strict": [Double]()]
        var counts = [String: [Int]]()

        func run(_ round: Int, strict: Bool, pending: Bool = false) throws {
            let key = strict ? "strict" : "all"
            let query = 2_000_000 + round * 2 + (strict ? 1 : 0)
            let vector = pending ? nil : SemanticVector(profile: .shared, bytes: Signs.bytes(query))
            let search = PhotoSearch(include: strict ? [.focalLength(85, 85)] : [])
            let began = now
            let result = try service.queries.sync {
                let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: !shared,
                                        connected: !shared, filter: .all, search: search, sharedRoot: shared ? root : nil)
                return try scope.semanticResults(shots, access: access, index: service.activeIndex(),
                                                 vector: vector, keep: nil, flag: StopFlag())
            }
            let duration = (now - began) * 1000
            if !pending { samples[key]!.append(duration) }
            let expected = oracle(n, strict: strict, query: query, pending: pending)
            let hits = result.photos, c = result.counts
            guard c.eligible == expected.eligible, c.coverage == expected.coverage,
                  c.offline == (shared ? hits.count : 0), c.migratable == (shared ? 0 : hits.count),
                  hits.count == expected.order.count else { throw fault("覆盖、离线或可迁移数量错误") }
            for (shot, offset) in zip(hits, expected.order) {
                let anchor = shots[offset]
                guard shot.id == anchor.id, shot.frameVersion == anchor.frameVersion else {
                    throw fault("第 \(round) 轮 \(key) 顺序、画面或代表副本错误，预期 \(offset)")
                }
            }
            counts[key] = [c.eligible, c.coverage]
        }
        for round in 0...20 {
            try run(round, strict: false)
            try run(round, strict: true)
        }
        try run(21, strict: false, pending: true)
        try run(21, strict: true, pending: true)
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw fault("无法读取内存用量") }
        let timings = samples.mapValues { values -> [String: Any] in
            let warm = Array(values.dropFirst())
            return ["first": values[0], "warm": warm, "p95": warm.sorted()[18]]
        }
        let report: [String: Any] = ["identities": n, "copies": shots.count, "index": args[3],
                                     "seedSeconds": seconds, "indexBytes": size, "maxRSSBytes": usage.ru_maxrss,
                                     "eligibleAndCovered": counts, "timingsMs": timings]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
    }

    // One main copy each. Every twentieth identity also has an allowed copy
    // in a/. Half of those have a different paired JPEG. A further 5% have
    // a duplicate in c/, excluded from all analysis.
    static func inventory(_ n: Int, root: String, shared: Bool) -> [Shot] {
        var photos = [Shot]()
        photos.reserveCapacity(n + n / 10)
        for folder in ["a", "b", "c"] {
            let path = root + "/" + folder
            for i in stride(from: folder == "c" ? 10 : 0, to: n, by: folder == "b" ? 1 : 20) {
                let stem = String(format: "%06d", i), name = stem + ".jpg"
                let raw = folder == "a" && i % 40 == 20 ? stem + ".arw" : nil
                let digest = Data(SHA256.hash(data: Data(String(i).utf8))).base64EncodedString()
                let focal: Double? = i % 5 == 0 || i % 5 == 3 ? 85 : i % 5 == 2 ? nil : 35
                var proof = PhotoEvidence(digest: digest, stamp: nil, changeSeconds: -1, changeNanos: -1,
                                          capture: Capture(focalLength: focal))
                var digests = [raw ?? name: digest]
                if raw != nil {
                    let pair = Data(SHA256.hash(data: Data(name.utf8))).base64EncodedString()
                    digests[name] = pair
                    proof.companions = [name: PhotoEvidence(digest: pair, stamp: nil, changeSeconds: -1, changeNanos: -1)]
                }
                photos.append(Shot(folder: path, stem: stem, files: raw.map { [$0, name] } ?? [name], raw: raw,
                                   jpg: name, id: path + "/" + stem, format: raw == nil ? "JPG" : "ARW + JPG",
                                   date: folder, evidence: proof, sharedRevision: shared ? photos.count + 1 : nil,
                                   sharedDigests: shared ? digests : nil))
            }
        }
        return photos
    }

    static func oracle(_ n: Int, strict: Bool, query: Int, pending: Bool)
        -> (eligible: Int, coverage: Int, order: [Int]) {
        var eligible = 0, coverage = 0
        var winners = [(distance: Int, offset: Int)]()
        for i in 0..<n {
            if strict && i % 5 != 0 && i % 5 != 3 { continue }
            let main = i % 101 != 50, other = i % 20 == 0
            if !main && !other { continue }
            eligible += 1
            let pair = i % 40 == 20
            let a = other && (pair || i % 17 != 0), b = main && i % 17 != 0
            if a || b {
                coverage += 1
                guard !pending else { continue }
                let left = a ? Signs.distance(pair ? i + n : i, query) : Int.max
                let right = b ? Signs.distance(i, query) : Int.max
                winners.append(left < right ? (left, i / 20) : (right, n / 20 + i))
            } else if pending {
                winners.append((0, main ? n / 20 + i : i / 20))
            }
        }
        winners.sort { $0.distance == $1.distance ? $0.offset > $1.offset : $0.distance < $1.distance }
        return (eligible, coverage, winners.map(\.offset))
    }

    static func seed(_ photos: [Shot], n: Int, root: String, shared: Bool, access: AnalysisAccess) throws {
        let index = try SemanticIndex(directory: home)
        try index.commitPolicy("synthetic", epoch: 1)
        if !shared { return try seedLocal(photos, n: n) }
        var state = MirrorState(service: "local", root: root, profile: SemanticProfile.sharedID,
                                policy: "synthetic", folders: access.folders)
        var previous: MirrorState?
        let end = n + n / 20
        for start in stride(from: 0, to: end, by: 512) {
            var allowed = [String: String](), rows = [MirrorPage.Row]()
            for offset in start..<min(start + 512, end) {
                let shot = photos[offset], i = Int(shot.stem)!
                if (shot.raw == nil && i % 17 == 0) || !access.allows(shot) { continue }
                allowed[shot.id] = shot.frameVersion
                rows.append(.init(location: shot.date + "/" + shot.stem, frame: shot.frameVersion,
                                  vector: Signs.bytes(shot.raw == nil ? i : i + n)))
            }
            state.cursor = String(start)
            state.complete = start + 512 >= end
            let page = MirrorPage(token: state.policy, profile: state.profile, reset: previous == nil,
                                  complete: state.complete, cursor: String(start), rows: rows)
            try index.apply(page, state: state, replacing: previous, allowed: allowed)
            previous = state
        }
    }

    // Fixture only. Pre-existing local frames are the input, so populating
    // them must not require a model, an encoder override or a production API.
    static func seedLocal(_ photos: [Shot], n: Int) throws {
        let url = home.appendingPathComponent(SemanticIndex.namespace + ".sqlite")
        var db: OpaquePointer?, frame: OpaquePointer?, image: OpaquePointer?
        defer { sqlite3_finalize(frame); sqlite3_finalize(image); sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT INTO image_l16_256 VALUES(?,?)", -1, &image, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT INTO frame_l16_256 VALUES(?,?,X'00')", -1, &frame, nil) == SQLITE_OK else {
            throw fault("无法准备合成本地索引")
        }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for shot in photos.prefix(n + n / 20) {
            let i = Int(shot.stem)!
            if shot.raw == nil && (i % 17 == 0 || shot.date == "a") { continue }
            let source = shot.frameVersion!, pixel = "1024x768:" + source
            let bytes = Signs.bytes(shot.raw == nil ? i : i + n)
            sqlite3_reset(image)
            sqlite3_reset(frame)
            guard sqlite3_bind_text(image, 1, pixel, -1, copy) == SQLITE_OK,
                  bytes.withUnsafeBytes({ sqlite3_bind_blob(image, 2, $0.baseAddress, Int32($0.count), copy) }) == SQLITE_OK,
                  sqlite3_step(image) == SQLITE_DONE,
                  sqlite3_bind_text(frame, 1, source, -1, copy) == SQLITE_OK,
                  sqlite3_bind_text(frame, 2, pixel, -1, copy) == SQLITE_OK,
                  sqlite3_step(frame) == SQLITE_DONE else { throw fault("本地合成向量写入失败") }
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw fault("本地合成向量提交失败") }
    }
}
