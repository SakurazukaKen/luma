import Foundation
import CryptoKit

// Same identity, path, cast and scenes as web_cos.py. The native browser
// consumes a full result list on every request, even when showing one page.
@main
enum MacCos {
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    struct Query {
        let key: String
        let rules: [PhotoRule]
        let digits: [Int]
    }
    static let colors: [PhotoRule] = [.hair("银"), .clothing("白"), .iris("金")]
    static let cases = [
        Query(key: "colors", rules: colors, digits: [2, 1, 0]),
        Query(key: "colorsLeafMoon", rules: colors + [.background("枫叶"), .background("月亮")], digits: [0]),
        Query(key: "flowerIris", rules: [.background("花朵"), .iris("金")], digits: [3, 2, 1]),
    ]

    static func seed(_ shots: [Shot], url: URL) throws {
        let db = try Ratings(url)
        try db.index([], receipts: [:])
        for start in stride(from: 0, to: shots.count, by: 5000) {
            var tags = [RatingChange]()
            try db.peopleTransaction {
                for i in start..<min(start + 5000, shots.count) {
                    let digest = shots[i].evidence!.digest, d = i % 10
                    for (tag, digits) in [("枫叶", [0,1,3,4,5]), ("月亮", [0,2,3,4,6]), ("花朵", [1,2,3])] where digits.contains(d) {
                        tags.append(RatingChange(id: UUID(), photo: digest, base: [], source: "Web",
                            before: RatingState(choices: [:]), after: RatingState(choices: ["Web": 1]),
                            undoOf: nil, field: "tag:背景：" + tag))
                    }
                    guard d <= 4 else { continue }
                    for secondary in [false, true] where !secondary || d == 3 {
                        let id = UUID(), base = UUID()
                        var p = Occurrence(frame: digest, box: secondary ? [0.5,0,1,1] : [0,0,0.5,1],
                                           role: secondary ? .secondary : .primary)
                        try db.appendPeople(PeopleEdit(id: id, version: base, base: nil, profile: nil,
                                                       person: p, source: "Web"), pending: false)
                        p.colors = ManualColors(subject: id, hair: secondary ? ["黑"] : ["银"],
                            clothing: secondary ? ["黑"] : ["白"], iris: d == 4 ? [] : [d == 3 && !secondary ? "蓝" : "金"])
                        try db.appendPeople(PeopleEdit(id: id, version: UUID(), base: base, profile: nil,
                                                       person: p, source: "Web"), pending: false)
                    }
                }
            }
            try db.identities.appendBatch(tags)
        }
    }

    static func inventory(_ count: Int, root: String) -> [Shot] {
        let folder = root + "/b"
        return (0..<count).map { i in
            let digest = Data(SHA256.hash(data: Data(String(i).utf8))).base64EncodedString()
            let stem = String(format: "%06d", i), name = stem + ".jpg"
            let proof = PhotoEvidence(digest: digest, stamp: nil, changeSeconds: -1, changeNanos: -1)
            return Shot(folder: folder, stem: stem, files: [name], raw: nil, jpg: name,
                        id: folder + "/" + stem, format: "JPG", date: "b", evidence: proof,
                        sharedRevision: i + 1, sharedDigests: [name: digest])
        }
    }

    static func main() {
        do { try run() }
        catch { fputs(error.localizedDescription + "\n", stderr); exit(1) }
    }

    static func run() throws {
        let args = CommandLine.arguments, env = ProcessInfo.processInfo.environment
        guard args.count == 3, let n = Int(args[2]), [1000, 10000, 300000, 500000].contains(n),
              env["HOME"] == args[1], env["CFFIXED_USER_HOME"] == args[1], env["TMPDIR"] == args[1],
              dir(args[1]).resolvingSymlinksInPath() == home.resolvingSymlinksInPath(),
              home.lastPathComponent == "mac-cos-\(n)",
              home.deletingLastPathComponent().lastPathComponent.range(of: #"^luma90-cos\.[a-zA-Z0-9]{6}$"#,
                                                                       options: .regularExpression) != nil,
              try fm.contentsOfDirectory(atPath: home.path).isEmpty else {
            throw fault("请使用 check-mac-cos.sh 和独立空目录")
        }
        let url = home.appendingPathComponent("ratings.sqlite")
        let root = home.appendingPathComponent("unmounted").path
        let start = now
        let shots = inventory(n, root: root)
        try seed(shots, url: url)
        let seedSeconds = now - start
        let bytes = try fm.attributesOfItem(atPath: url.path)[.size]!

        func query(_ spec: Query, _ db: Ratings) throws -> Double {
            let search = PhotoSearch(include: spec.rules)
            let began = now
            let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false,
                                    connected: true, filter: .all, search: search, sharedRoot: root)
            let flag = StopFlag()
            let local = try scope.withPeople(from: db.url, flag: flag)
            guard let hits = local.run(shots, keep: nil, flag: flag) else { throw fault("检索中断") }
            let elapsed = (now - began) * 1000
            let total = n / 10 * spec.digits.count
            guard hits.photos.count == total, hits.counts.migratable == total, hits.counts.offline == 0 else {
                throw fault("\(spec.key) 命中或可迁移数量错误")
            }
            for (rank, shot) in hits.photos.enumerated() {
                let (block, offset) = rank.quotientAndRemainder(dividingBy: spec.digits.count)
                let i = n - (block + 1) * 10 + spec.digits[offset]
                let expected = shots[i]
                guard shot.id == expected.id, shot.folder == expected.folder, shot.files == expected.files,
                      shot.evidence?.digest == expected.evidence?.digest, shot.frameVersion == expected.frameVersion else {
                    throw fault("\(spec.key) 第 \(rank + 1) 项路径、画面或身份错误，应为 \(i)")
                }
            }
            return elapsed
        }

        var first = [String: Double](), open = [String: Double](), warm = [String: [Double]]()
        var active: Ratings?
        for spec in cases {
            active = nil
            let before = now
            active = try Ratings(url)
            open[spec.key] = (now - before) * 1000
            first[spec.key] = try query(spec, active!)
        }
        for _ in 0..<20 {
            for spec in cases { warm[spec.key, default: []].append(try query(spec, active!)) }
        }
        var timings = [String: [String: Any]]()
        for spec in cases {
            let samples = warm[spec.key]!
            timings[spec.key] = ["matches": n / 10 * spec.digits.count, "open": open[spec.key]!,
                "first": first[spec.key]!, "warm": samples, "warmP95": samples.sorted()[18]]
        }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw fault("无法读取内存用量") }
        let report: [String: Any] = ["identities": n, "seedSeconds": seedSeconds, "databaseBytes": bytes,
                                     "maxRSSBytes": usage.ru_maxrss, "timingsMs": timings]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
    }
}
