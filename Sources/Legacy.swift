import Foundation
import CryptoKit

struct LegacyArchive {
    let directory: URL
    init(_ directory: URL) { self.directory = directory }

    func restore(to destination: URL) throws -> Ratings {
        let data = try Data(contentsOf: directory.appendingPathComponent("ratings.sqlite"))
        let digest = try Data(contentsOf: directory.appendingPathComponent("sha256"))
        guard Data(SHA256.hash(data: data)) == digest else { throw fault("旧库备份校验失败") }
        guard ["-wal", "-shm", "-journal"].allSatisfy({ !fm.fileExists(atPath: destination.path + $0) })
        else { throw fault("请使用空白恢复位置") }
        try data.write(to: destination, options: .withoutOverwriting)
        return try Ratings(destination)
    }
}

struct LegacyReport: Codable {
    let snapshot: Data
    let matches: [String: String]
    var scanned = 0
    var complete = false
    var unmatched = [String: Int]()
    var positiveStars = [String: [String: Int]]()
    var ratings = [String: Int]()
    var conflicts = [String: [String: Int]]()

    mutating func record(_ id: String, stars: Int) {
        scanned += 1
        guard let identity = matches[id], !identity.isEmpty else {
            unmatched[id] = stars
            return
        }
        recordMatched(id, stars: stars, identity: identity)
    }

    mutating func recordMatched(_ id: String, stars: Int, identity: String) {
        // A copy alone created a zero row in the old library.
        guard stars > 0 else { return }
        positiveStars[identity, default: [:]][id] = stars
        if conflicts[identity] != nil || (ratings[identity] ?? stars) != stars {
            ratings[identity] = nil
            conflicts[identity] = positiveStars[identity]
        } else {
            ratings[identity] = stars
        }
    }
}

extension LegacyArchive {
    // Callers supply only verified legacy ID → photo identity associations.
    func scan(matches: [String: String], limit: Int) throws -> LegacyReport {
        guard limit > 0 else { throw fault("扫描批量必须大于零") }
        let trial = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: trial, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: trial) }
        let library = try restore(to: trial.appendingPathComponent("trial.sqlite"))
        let snapshot = try Data(contentsOf: directory.appendingPathComponent("sha256"))
        let checkpoint = directory.appendingPathComponent("report.json")
        var report = LegacyReport(snapshot: snapshot, matches: matches)
        if fm.fileExists(atPath: checkpoint.path) {
            report = try JSONDecoder().decode(LegacyReport.self, from: Data(contentsOf: checkpoint))
            guard report.snapshot == snapshot, report.matches == matches else {
                throw fault("备份或身份关联已变更，请使用新备份重新扫描")
            }
        }
        let ids = Set(library.stars.keys).union(library.locations.keys).union(library.locations.values).sorted()
        guard (0...ids.count).contains(report.scanned) else { throw fault("扫描进度异常") }
        for id in ids.dropFirst(report.scanned).prefix(limit) {
            report.record(id, stars: library.stars[id] ?? 0)
        }
        report.complete = report.scanned == ids.count
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: checkpoint, options: .atomic)
        return report
    }
}

func runLegacyCommand(_ args: [String]) throws {
    guard args.count >= 3 else { throw fault("请提供操作、备份目录和参数") }
    let archive = LegacyArchive(dir(args[1]))
    switch args[0] {
    case "backup" where args.count == 3:
        let source = file(args[2])
        guard fm.fileExists(atPath: source.path) else { throw fault("找不到旧评分库") }
        try Ratings.backupLegacy(from: source, to: archive.directory)
    case "restore" where args.count == 3:
        let restored = try archive.restore(to: file(args[2]))
        print("评分及复制记录 \(restored.stars.count)，位置关联 \(restored.locations.count)")
    case "scan" where args.count == 4:
        guard let limit = Int(args[3]) else { throw fault("请输入扫描批量") }
        let matches = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: file(args[2])))
        let report = try archive.scan(matches: matches, limit: limit)
        print("已扫描 \(report.scanned)，未匹配 \(report.unmatched.count)，冲突 \(report.conflicts.count)，\(report.complete ? "已完成" : "请续扫")")
    default: throw fault("请检查旧库命令参数")
    }
}
