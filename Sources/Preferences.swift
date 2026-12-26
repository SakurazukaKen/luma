import Foundation

struct PreferenceRatio {
    let numerator: Int
    let denominator: Int
    var value: Double? { denominator == 0 ? nil : Double(numerator) / Double(denominator) }
    var label: String {
        guard let value else { return "暂无样本" }
        if value > 0 && value < 0.001 { return "<0.1%" }
        if value < 1 && value > 0.999 { return ">99.9%" }
        return value.formatted(.percent.precision(.fractionLength(0...1)))
    }
}

struct PreferenceCounts {
    var total = 0, rated = 0, high = 0, conflicts = 0
    var histogram = [0, 0, 0, 0, 0]
    var warning: String? {
        var notes = [String]()
        if rated < 10 { notes.append("样本少") }
        if (coverage.value ?? 0) < 0.2 { notes.append("覆盖不足") }
        return notes.isEmpty ? nil : notes.joined(separator: " · ")
    }
    var coverage: PreferenceRatio { PreferenceRatio(numerator: rated, denominator: total) }
    var rate: PreferenceRatio { PreferenceRatio(numerator: high, denominator: rated) }

    mutating func count(_ stars: Int?, threshold: Int) {
        total += 1
        guard let stars else { conflicts += 1; return }
        guard stars > 0 else { return }
        rated += 1
        histogram[stars - 1] += 1
        if stars >= threshold { high += 1 }
    }
}

enum PreferenceAxis: String, CaseIterable {
    case focal = "实际焦距", equivalent = "35 mm 等效", camera = "相机", year = "拍摄年份"
    case session = "拍摄场次"
    case model = "模特", character = "角色", pose = "姿势", composition = "主体构图"
    case angle = "机位俯仰", light = "光影"

    var visual: Bool { self == .pose || self == .light }
}

enum PreferenceKey: Hashable {
    case focal(Double?), equivalent(Double?), camera(String?), year(String?)
    case session(String)
    case feature(PreferenceAxis, [String], String)

    var axis: PreferenceAxis {
        switch self {
        case .focal: return .focal
        case .equivalent: return .equivalent
        case .camera: return .camera
        case .year: return .year
        case .session: return .session
        case .feature(let axis, _, _): return axis
        }
    }

    var title: String {
        switch self {
        case .focal(let mm), .equivalent(let mm): return mm.map { String(format: "%g mm", $0) } ?? "未知"
        case .session(let name): return name
        case .feature(_, _, let name): return name
        case .camera(let value), .year(let value): return value ?? "未知"
        }
    }

    func precedes(_ other: Self) -> Bool {
        switch (self, other) {
        case (.focal(let a), .focal(let b)), (.equivalent(let a), .equivalent(let b)):
            return (a ?? .infinity) < (b ?? .infinity)
        case (.year(let a), .year(let b)): return (a ?? "") > (b ?? "")
        case (.camera(let a?), .camera(let b?)): return a.localizedStandardCompare(b) == .orderedAscending
        case (.camera(.some), .camera(nil)): return true
        case (.camera(nil), _): return false
        default: return title.localizedStandardCompare(other.title) == .orderedAscending
        }
    }
}

enum PreferenceUnit: String, CaseIterable {
    case photo = "照片", burst = "连拍最佳", session = "场次分布"
}

struct PreferenceGroup {
    let key: PreferenceKey
    var counts = PreferenceCounts()
    var indices = [Int]()
    var highIndices = [Int]()
    var representative: Int?
    fileprivate var best = -2
    var scopeHigh = 0
    var share: PreferenceRatio { PreferenceRatio(numerator: counts.high, denominator: scopeHigh) }

    mutating func add(_ index: Int, stars: Int?, threshold: Int) {
        counts.count(stars, threshold: threshold)
        indices.append(index)
        if (stars ?? -1) > best {
            best = stars ?? -1
            representative = index
        }
        if let stars, stars >= threshold { highIndices.append(index) }
    }
}

struct PreferenceReport {
    let groups: [PreferenceGroup]
    let summary: PreferenceCounts
    let unidentified: Int
    let omitted: Int
    let effectiveSessions: Int
}

struct PreferenceScope {
    let photos: [Shot]
    let ratings: RatingSnapshot
    let url: URL
    let access: AnalysisAccess?

    init(photos: [Shot], db: Ratings, access: AnalysisAccess? = nil) {
        self.access = access
        self.photos = photos
        ratings = RatingSnapshot(db)
        url = db.url
    }

    private func bursts(_ indices: [Int]) throws -> [[Int]] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        var cameras = [[String]: [(time: Date, index: Int)]]()
        var runs = [[Int]]()
        for index in indices {
            try Task.checkCancellation()
            let shot = photos[index]
            guard let camera = shot.capture?.camera, let time = shot.capture?.captured.flatMap(formatter.date)
            else { runs.append([index]); continue }
            cameras[[shot.folder, camera], default: []].append((time, index))
        }
        for frames in cameras.values {
            var previous: Date?
            for frame in frames.sorted(by: { $0.time < $1.time }) {
                if let previous, frame.time.timeIntervalSince(previous) <= 1 {
                    runs[runs.count - 1].append(frame.index)
                } else {
                    runs.append([frame.index])
                }
                previous = frame.time
            }
        }
        return runs.sorted { $0[0] < $1[0] }
    }

    func report(threshold: Int, by axis: PreferenceAxis = .focal, filters: [PreferenceKey] = [],
                unit: PreferenceUnit = .photo) throws -> PreferenceReport {
        guard (1...5).contains(threshold) else { throw fault("高分门槛须为 1 至 5 星") }
        let axis = unit == .session ? .session : axis
        let db = try Ratings(url)
        let axes = Set(filters.map(\.axis) + [axis])
        let evidence = try PreferenceEvidence(db: db, axes: axes, access: access)
        let recycled = RecycledCopies(directory: db.directory)
        var sessions = Set<String>()
        var omitted = 0
        var groups = [PreferenceKey: PreferenceGroup]()
        var unidentified = 0
        var summary = PreferenceCounts()
        let visual = axes.contains(where: \.visual)
        var blocked = Set<String>()
        var seen = Set<String>()
        var indices = [Int]()
        for (index, shot) in photos.enumerated() {
            if index % 256 == 0 { try Task.checkCancellation() }
            guard shot.evidence != nil else { unidentified += 1; continue }
            guard access?.visible(shot) != false, !recycled.visible([shot]).isEmpty else { continue }
            let identity = ratings.corrections.identity(shot)
            if visual, access?.allows(shot) != true {
                blocked.insert(identity)
                continue
            }
            // Keep the same representative when a user drills down across axes.
            guard seen.insert(identity).inserted else { continue }
            indices.append(index)
        }
        omitted += blocked.subtracting(seen).count
        func add(_ index: Int, others: [Int] = []) throws {
            try Task.checkCancellation()
            let shot = photos[index]
            let keys = try evidence.read(shot)
            guard filters.allSatisfy({ keys[$0.axis] == $0 }) else { return }
            guard let key = keys[axis] else { omitted += 1; return }
            let stars = ratings.knownStars(shot)
            summary.count(stars, threshold: threshold)
            if case .session(let session) = keys[.session], (stars ?? 0) > 0 { sessions.insert(session) }
            groups[key, default: PreferenceGroup(key: key)].add(index, stars: stars, threshold: threshold)
            if !others.isEmpty { groups[key]?.indices.append(contentsOf: others) }
        }
        if unit == .burst {
            for run in try bursts(indices) {
                let best = run.max { (ratings.knownStars(photos[$0]) ?? -1) < (ratings.knownStars(photos[$1]) ?? -1) }!
                try add(best, others: run.filter { $0 != best })
            }
        } else {
            for index in indices { try add(index) }
        }
        try evidence.validate()
        var rows = groups.values.sorted { $0.key.precedes($1.key) }
        for i in rows.indices { rows[i].scopeHigh = summary.high }
        return PreferenceReport(groups: rows, summary: summary, unidentified: unidentified,
                                omitted: omitted, effectiveSessions: sessions.count)
    }
}

extension Browser {
    func preferenceScope() -> PreferenceScope {
        PreferenceScope(photos: list, db: db, access: try? browsingAnalysisAccess())
    }

    func openPreferencePhoto(_ shot: Shot) {
        guard let index = list.firstIndex(where: { $0.id == shot.id && $0.cacheID == shot.cacheID }) else {
            toast("结果已变化，请重新打开统计")
            return
        }
        switchMode(false)
        select(index, reset: true)
    }
}
