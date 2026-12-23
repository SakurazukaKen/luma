import CryptoKit
import Foundation

// Native device calls and a normal, independent SQLite library per Mac. No
// application, keychain, photo files, mounted share or model runtime.
@main
enum SyncScale {
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    // Pump the main queue as the editor would during an exchange. Record the
    // longest interval between ticks as a diagnostic, never as a UI P95.
    static func measure(_ action: @escaping () throws -> Void) throws -> [String: Double] {
        var result: Result<Void, Error>?
        let start = now
        DispatchQueue.global(qos: .utility).async {
            let finished = Result { try action() }
            DispatchQueue.main.async { result = finished }
        }
        var previous = start, gap = 0.0
        while result == nil {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
            let tick = now
            gap = max(gap, tick - previous)
            previous = tick
        }
        try result!.get()
        return ["seconds": previous - start, "maxTickMs": gap * 1000]
    }

    static func main() {
        do { try run() }
        catch { print(error.localizedDescription); exit(1) }
    }

    static func run() throws {
        let args = CommandLine.arguments
        guard args.count == 4, let port = UInt16(args[1]), let count = Int(args[2]),
              [1000, 10000, 100000, 300000, 500000].contains(count), args[3].hasPrefix("/tmp/luma48-test."),
              dir(args[3]).resolvingSymlinksInPath() == home.resolvingSymlinksInPath() else {
            throw fault("请使用隔离压力测试")
        }
        let root = home.appendingPathComponent("originals").path
        func pair(_ name: String) throws -> MacDevice {
            try MacDevice.pair(host: "127.0.0.1", port: port, code: readLine()!, name: name)
        }
        let first = try pair("积压"), second = try pair("新设备")
        let a = try Ratings(home.appendingPathComponent("a/ratings.sqlite"))
        let b = try Ratings(home.appendingPathComponent("b/ratings.sqlite"))
        var timings = [String: [String: Double]]()
        func inventory(_ db: Ratings, _ device: MacDevice, key: String) throws -> [Shot] {
            let start = now
            let shared = try SharedLibrary(db.url)
            while !(try shared.receive(device, root: root)).complete {}
            guard let snapshot = try shared.snapshot(root: root), snapshot.photos.count == count else {
                throw fault("共享照片组缺失")
            }
            timings[key] = ["seconds": now - start]
            return snapshot.photos
        }

        let shots = try inventory(a, first, key: "firstInventory")
        let ids = Set(shots.map { a.identity($0) })
        let offline = (1...count / 4).map { i -> Shot in
            let key = "local-\(i)"
            return Shot(folder: "/synthetic", stem: key, files: [key + ".jpg"], raw: nil, jpg: key + ".jpg",
                        id: "/synthetic/" + key, format: "JPG", date: "260101",
                        evidence: PhotoEvidence(digest: Data(SHA256.hash(data: Data(key.utf8))).base64EncodedString(),
                                                stamp: nil, changeSeconds: 0, changeNanos: 0))
        }
        let start = now
        try a.index([], receipts: [:])
        let model = try a.saveProfile(ModelProfile(cn: "合成档案"))
        // A long local-only prefix must stay pending, even after repeated exchanges.
        for group in [offline, shots] {
            try a.identities.appendBatch(group.map { try a.change($0, to: 4) })
            try a.peopleTransaction {
                for shot in group {
                    let item = Occurrence(frame: shot.annotationVersion!, box: [0.1, 0.2, 0.9, 1],
                                          role: .primary, model: model.id.uuidString)
                    _ = try a.savePerson(item, on: shot)
                }
            }
        }
        try a.identities.prepareSharing(ids, legacy: [:])
        timings["localEdits"] = ["seconds": now - start]
        // Cancellation during the eligibility scan must not publish a partial batch.
        let cancelled = StopFlag()
        _ = try measure {
            try a.exchange(first, flag: cancelled, accepts: { photo in
                precondition(!Thread.isMainThread, "共享范围筛选阻塞了编辑器")
                if ids.contains(photo) { cancelled.stop(); return true }
                return false
            })
        }
        guard cancelled.value, try a.identities.ratingCounts(ids).pending == count else {
            throw fault("中止后仍然提交了评分")
        }
        timings["pushRatings"] = try measure { try a.exchange(first, photos: ids) }
        timings["pushPeople"] = try measure { try a.exchangePeople(first, frames: ids) }
        let fresh = try inventory(b, second, key: "freshInventory")
        try b.index([], receipts: [:])
        try b.identities.prepareSharing(ids, legacy: [:])
        timings["pullRatings"] = try measure { try b.exchange(second, photos: ids) }
        timings["pullPeople"] = try measure { try b.exchangePeople(second, frames: ids) }
        guard fresh.allSatisfy({ b.value($0) == 4 }),
              try b.profiles() == [model], try b.records(for: model.id).count == count,
              try a.identities.ratingCounts(ids).pending == 0,
              try a.identities.ratingCounts(Set(offline.map(a.identity))).pending == offline.count,
              try a.records(for: model.id).count == count + offline.count,
              try b.people(on: offline[0]).isEmpty else { throw fault("跨端评分或人物范围异常") }

        var increments = [Double]()
        for i in 0..<20 {
            let shot = shots[i]
            try a.set(shot, 0)
            let before = try a.people(on: shot)[0]
            var updated = before.person!
            updated.role = .secondary
            _ = try a.savePerson(updated, on: shot, replacing: before)
            let time = try measure {
                try a.exchange(first, photos: ids)
                try a.exchangePeople(first, frames: ids)
                try b.exchange(second, photos: ids)
                try b.exchangePeople(second, frames: ids)
            }
            increments.append(time["seconds"]! * 1000)
            guard b.rating(shot).choices == ["Mac": 0], try b.history(shot).count == 2,
                  try b.people(on: shot).map(\.person) == [updated] else { throw fault("增量写入或回读失败") }
        }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw fault("无法读取内存用量") }
        if count == 1000 {
            // Defer a whole chain before other eligible edits, then expand the scope.
            let deferred = shots[150], eligible = shots[200]
            let scope = Set([a.identity(eligible)])
            var last = try a.people(on: deferred)[0]
            for i in 1...101 {
                try a.set(deferred, i % 5 + 1)
                var person = last.person!
                person.look = "造型\(i)"
                last = try a.savePerson(person, on: deferred, replacing: last)
            }
            try a.mark(eligible, "favorite", true)
            let prior = try a.people(on: eligible)[0]
            var person = prior.person!
            person.role = .ignored
            _ = try a.savePerson(person, on: eligible, replacing: prior)
            for allowed in [scope, ids] {
                try a.exchange(first, photos: allowed)
                try a.exchangePeople(first, frames: allowed)
                try b.exchange(second, photos: ids)
                try b.exchangePeople(second, frames: ids)
                guard b.collections(eligible).contains("favorite"), try b.people(on: eligible).first?.person == person,
                      try b.history(deferred).count == (allowed == scope ? 1 : 102),
                      try b.people(on: deferred).first?.person?.look == (allowed == scope ? "" : "造型101") else {
                    throw fault("扩大共享范围后，延后的修改未按版本恢复")
                }
            }
            // The last page reuses an unsent local version for different content.
            // A failed replacement must leave neither a partial snapshot nor a lost edit.
            let trial = try Ratings(home.appendingPathComponent("collision/ratings.sqlite"))
            let pending = try trial.saveProfile(ModelProfile(cn: "待发送"))
            let other: [String: Any] = ["id": pending.id.uuidString, "version": pending.version.uuidString,
                "profile": ["cn": "版本冲突", "aliases": "", "homepage": "", "notes": ""]]
            let receipt = try second.call("people.sync", ["edits": [other]])
            guard receipt["receipts"] as? [String] == ["accepted"] else { throw fault("人物故障样本写入失败") }
            let failed = Result { try trial.exchangePeople(second, frames: ids) }
            let reopened = try Ratings(trial.url)
            guard case .failure = failed, try reopened.profiles() == [pending],
                  try reopened.records(for: model.id).isEmpty else { throw fault("人物版本冲突覆盖了待发送记录或发布了不完整快照") }
        }
        for key in ["pushPeople", "pullPeople", "pushRatings", "pullRatings", "freshInventory", "firstInventory"] {
            let events = key.hasSuffix("People") ? count + 1 : count
            let seconds = timings[key]!["seconds"]!
            timings[key]!["perSecond"] = Double(events) / seconds
        }
        let report: [String: Any] = ["timings": timings, "nativePeakBytes": usage.ru_maxrss, "identities": count, "localOnly": offline.count,
                                     "incrementMs": increments, "incrementP95Ms": increments.sorted()[18]]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report), as: UTF8.self))
    }
}
