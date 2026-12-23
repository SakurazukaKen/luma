import Foundation
import CryptoKit

// Public search and mirror operations on deterministic, offline synthetic photos.
@main
enum Scale {
    static func hot(_ query: () throws -> Bool) throws -> Double {
        var times = [Double]()
        for i in 0...20 {
            let start = ProcessInfo.processInfo.systemUptime
            guard try query() else { throw fault("检索结果错误") }
            if i > 0 { times.append(1000 * (ProcessInfo.processInfo.systemUptime - start)) }
        }
        return times.sorted()[18]
    }

    static func main() throws {
        let args = CommandLine.arguments
        let base = dir(args[1])
        guard base.lastPathComponent.hasPrefix("luma90."),
              home.resolvingSymlinksInPath() == base.resolvingSymlinksInPath(),
              let n = Int(args[2]), [1000, 10000, 300000, 500000].contains(n) else {
            throw fault("请用 check-mac.sh 和指定的四档规模")
        }
        let shots = (0..<n).map { i -> Shot in
            let key = "p\(i)"
            return Shot(folder: "/synthetic", stem: key, files: [key + ".jpg"], raw: nil,
                        jpg: key + ".jpg", id: "/synthetic/" + key, format: "JPG", date: "260101",
                        evidence: PhotoEvidence(digest: Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString(),
                                                stamp: nil, changeSeconds: 0, changeNanos: 0))
        }
        let search = PhotoSearch(include: [.stars(4, 5)])
        let strict = try hot {
            var count = 0
            for (i, shot) in shots.enumerated() where search.matches(shot, stars: i % 5 + 1) { count += 1 }
            return count == 2 * n / 5
        }
        print("synthetic \(n) strictRuleP95Ms \(strict)")
        if n <= 10000 || args.contains("--mirror") {
            try mirror(shots, base: base)
            let size = try fm.attributesOfItem(atPath: base.appendingPathComponent(SemanticIndex.namespace + ".sqlite").path)
            print("mirrorBytes", size[.size]!)
        }
    }

    static func mirror(_ shots: [Shot], base: URL) throws {
        let index = try SemanticIndex(directory: base)
        try index.commitPolicy("synthetic", epoch: 1)
        var state = MirrorState(service: "local", root: "/synthetic", profile: SemanticProfile.sharedID,
                                policy: "synthetic", folders: [])
        var previous: MirrorState?
        var samples = [Data]()
        for i in 0..<index.profile.dimensions {
            var v = [Float](repeating: 0, count: index.profile.dimensions)
            v[i] = 1
            samples.append(v.withUnsafeBytes { Data($0) })
        }
        let start = ProcessInfo.processInfo.systemUptime
        for offset in stride(from: 0, to: shots.count, by: 200) {
            let end = min(offset + 200, shots.count)
            var allowed = [String: String]()
            let rows = (offset..<end).map { i -> MirrorPage.Row in
                let shot = shots[i]
                allowed[shot.id] = shot.frameVersion
                return MirrorPage.Row(location: shot.stem, frame: shot.frameVersion, vector: samples[i % samples.count])
            }
            state.cursor = String(end)
            state.complete = end == shots.count
            let page = MirrorPage(token: state.policy, profile: state.profile, reset: previous == nil,
                                  complete: state.complete, cursor: String(end), rows: rows)
            try index.apply(page, state: state, replacing: previous, allowed: allowed)
            previous = state
        }
        print("mirrorApplySeconds", ProcessInfo.processInfo.systemUptime - start)
        let query = SemanticVector(profile: .shared, bytes: samples[0])
        let rank = try hot {
            let hits = try index.rank(shots, query: query, flag: StopFlag())
            return hits.coverage == shots.count && hits.photos.count == shots.count &&
                Int(hits.photos[0].stem.dropFirst())! % samples.count == 0
        }
        print("mirrorRankP95Ms", rank)
    }
}
