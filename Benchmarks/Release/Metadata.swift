import CryptoKit
import Foundation

// Same frozen inventory and requests as metadata.py. The Mac browser
// consumes a whole in-memory list from SearchScope.run.
@main
enum MetadataScale {
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 3, args[1].hasPrefix("/tmp/luma90."),
              let n = Int(args[2]), [1000, 10000, 300000, 500000].contains(n),
              dir(args[1]).lastPathComponent == "luma90.\(n)",
              dir(args[1]).resolvingSymlinksInPath() == home.resolvingSymlinksInPath(),
              ProcessInfo.processInfo.environment["TMPDIR"] == args[1] else {
            throw fault("请使用 check-mac.sh --metadata 和指定的四档规模")
        }
        let start = now
        let db = try Ratings(home.appendingPathComponent("ratings.sqlite"))
        try db.index([], receipts: [:])
        let root = home.appendingPathComponent("originals").path
        let photos = try inventory(n, db: db, root: root)
        let seconds = now - start
        let focal = PhotoSearch(include: [.focalLength(85, 85)])
        let high = PhotoSearch(include: [.stars(4, nil)])
        let target = photos[n / 10]  // b/000000
        var samples = ["focal": [Double](), "stars": [Double](), "rate": [Double]()]

        var windows = [String: [String: Any]]()
        func query(_ search: PhotoSearch, key: String, expected: [Int]) throws {
            let start = now
            let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false,
                                    connected: true, filter: .all, search: search, sharedRoot: root)
            guard let hits = scope.run(photos, keep: nil, flag: StopFlag()) else { throw fault("检索中断") }
            samples[key]!.append(1000 * (now - start))
            guard hits.photos.count == expected.count, hits.counts.migratable == expected.count,
                  hits.counts.offline == 0 else { throw fault("\(key) 命中或可迁移数量错误") }
            // Keep one copy of each distinct Web page for independent comparison.
            let page = key == "focal" ? hits.photos.prefix(72) : hits.photos.suffix(72)
            let window = key == "focal" ? "focal" : expected.count == n / 5 ? "stars" : "afterDowngrade"
            let anchors = page.map { String($0.path($0.main).dropFirst(root.count + 1)) }
            let numbers = key == "focal" ? expected.prefix(72) : expected.suffix(72)
            guard anchors == numbers.map({ String(format: "b/%06d.jpg", $0) }) else {
                throw fault("\(window) 与 Web 分页路径不一致")
            }
            windows[window] = ["count": hits.photos.count, "anchors": anchors]
            // Verify every remaining identity and its chosen copy as well.
            for (shot, number) in zip(hits.photos, expected) {
                let anchor = photos[n / 10 + number]
                guard shot.id == anchor.id, shot.main == anchor.main, shot.evidence?.digest == anchor.evidence?.digest,
                      key != "stars" || (db.knownStars(shot) ?? 0) >= 4 else {
                    throw fault("\(key) 排序、副本或评分错误，应为 \(number)")
                }
            }
        }

        let focalOrder = stride(from: n, to: 0, by: -5).flatMap { [$0 - 2, $0 - 5] }
        let starOrder = Array(stride(from: n - 5, through: 0, by: -5))
        let withoutLast = Array(starOrder.dropLast())
        for round in 0...40 {
            try query(focal, key: "focal", expected: focalOrder)
            try query(high, key: "stars", expected: round.isMultiple(of: 2) ? starOrder : withoutLast)
            let stars = round.isMultiple(of: 2) ? 1 : 4
            let start = now
            try db.set(target, stars)
            samples["rate"]!.append(1000 * (now - start))
            guard db.knownStars(photos[0]) == stars else { throw fault("另一份副本未更新评分") }
        }
        let final = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false, connected: true,
                                filter: .all, search: high, sharedRoot: root)
        let remaining = final.run(photos, keep: nil, flag: StopFlag(), resume: db.identity(target))
        guard remaining?.photos.count == n / 5 - 1, remaining?.selected == nil else {
            throw fault("最后一次降星后不应仍能续选已移出的照片")
        }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw fault("无法读取内存用量") }
        let timings = samples.mapValues { values -> [String: Any] in
            let warm = Array(values[1...20]), repeatWarm = Array(values[21...40])
            return ["first": values[0], "warm": warm, "warmP95": warm.sorted()[18],
                    "repeatWarm": repeatWarm, "repeatWarmP95": repeatWarm.sorted()[18]]
        }
        let report: [String: Any] = ["identities": n, "copies": photos.count, "seedSeconds": seconds,
                                     "maxRSSBytes": usage.ru_maxrss, "timingsMs": timings, "windows": windows]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
    }

    static func inventory(_ n: Int, db: Ratings, root: String) throws -> [Shot] {
        var shots = [Shot](), edits = [RatingChange]()
        shots.reserveCapacity(n + n / 10)
        // SharedLibrary.snapshot reads in ascending location order.
        for folder in ["a", "b"] {
            let path = root + "/" + folder
            for i in stride(from: 0, to: n, by: folder == "a" ? 10 : 1) {
                let stem = String(format: "%06d", i), name = stem + ".jpg"
                let digest = Data(SHA256.hash(data: Data(String(i).utf8))).base64EncodedString()
                let capture = Capture(focalLength: i % 5 == 0 || i % 5 == 3 ? 85 : 35)
                let proof = PhotoEvidence(digest: digest, stamp: nil, changeSeconds: -1, changeNanos: -1,
                                          capture: capture)
                let shot = Shot(folder: path, stem: stem, files: [name], raw: nil, jpg: name,
                                id: path + "/" + stem, format: "JPG", date: folder, evidence: proof,
                                sharedRevision: shots.count + 1, sharedDigests: [name: digest])
                shots.append(shot)
                guard folder == "b" else { continue }
                let stars: Int
                switch i % 10 {
                case 0: stars = 4
                case 5: stars = 5
                case 3: stars = 2
                default: continue
                }
                edits.append(try db.change(shot, to: stars, source: "Web"))
                if edits.count == 10000 {
                    try db.identities.appendBatch(edits)
                    edits.removeAll(keepingCapacity: true)
                }
            }
        }
        if !edits.isEmpty { try db.identities.appendBatch(edits) }
        return shots
    }
}
