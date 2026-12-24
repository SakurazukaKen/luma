import CoreGraphics
import CryptoKit
import Foundation

func check(_ description: String, _ run: () throws -> Void) rethrows {
    try run()
    print("PASS · " + description)
}

check("只有当前节点的明确授权可跨启动待机，手动暂停跟随授权且旧凭据不生效") {
    let settings = MacWorkerRegistration(store: TestPreferences())
    precondition(!settings.enabled(for: "cli"))
    settings.enable("first")
    precondition(settings.enabled(for: "first"))
    precondition(!settings.enabled(for: "replacement"))
    settings.pause()
    precondition(!settings.enabled(for: "first"))
    let restored = MacWorkerRegistration(store: settings.store)
    precondition(restored.paused && !restored.enabled(for: "first"))
    restored.enable("first")
    precondition(!restored.paused && restored.enabled(for: "first"))
    restored.forget()
    precondition(!restored.enabled(for: "first"))
}

check("连续选片延后待机，曾被打断的一张在恢复空闲后仍不能提交") {
    var now = 100.0
    let activity = MacWorkerActivity(now: { now })
    precondition(activity.pressure() == "manual")
    activity.resume()
    precondition(activity.pressure() == "editing")
    now += 16
    precondition(activity.pressure().isEmpty)
    let started = activity.ticket
    activity.editing()
    now += 12
    activity.editing()
    now += 12
    precondition(activity.pressure() == "editing")
    now += 4
    precondition(activity.pressure().isEmpty && activity.pressure(since: started) == "editing")
    let next = activity.ticket
    activity.onBattery(true)
    precondition(activity.pressure() == "battery")
    activity.onBattery(false)
    precondition(activity.pressure().isEmpty && activity.pressure(since: next) == "battery")
    activity.pause()
    activity.editing()
    precondition(activity.pressure() == "manual")
}

let large = MacWorkerCapability(profile: "semantic/Siglip2-787800c8-sRGB2560-v1", runtime: URL(fileURLWithPath: "/offline/large"), dimensions: 1024)
let gemma = MacWorkerCapability(profile: "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1", runtime: URL(fileURLWithPath: "/offline/gemma"), dimensions: 768)
let sam = MacWorkerCapability(profile: "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4",
                              runtime: URL(fileURLWithPath: "/offline/pose"), surface: true)
let face = MacWorkerCapability(profile: "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2",
                               runtime: URL(fileURLWithPath: "/offline/pose"))
let capabilities = [gemma, sam, face]
let formats = ["jpg", "jpeg", "png"]
let autoFormats = formats + ["tif", "tiff"]

try check("只报已安装能力，空队列和选片时均不领取或加载") {
    var pressure = ""
    let node = MacWorkerSession { op, payload in
        precondition(op == "jobs.demand")
        precondition(payload["pressure"] as? String == pressure)
        let expected: [[String: Any]] = [
            ["profile": gemma.profile, "backend": "mac", "extensions": autoFormats],
            ["profile": sam.profile, "backend": "mac", "extensions": autoFormats, "surface": true],
            ["profile": face.profile, "backend": "mac", "extensions": autoFormats],
        ]
        precondition(NSArray(array: expected).isEqual(to: payload["capabilities"] as! [Any]))
        return pressure.isEmpty ? ["state": "waiting"] : ["state": "ready", "profile": large.profile, "surface": false]
    }
    for expected in ["waiting", "editing", "battery"] {
        if expected != "waiting" { pressure = expected }
        let result = try node.poll([large] + capabilities, pressure: { pressure }) { _ in fatalError("应保持冷态") }
        precondition(result.state == expected)
    }
}

try check("旧 NAS 只在明确不兼容时先退单页 TIFF 再退人脸，报到和领取沿用协商格式") {
    for refused in [1, 2] {
        var attempts = 0
        let session = MacWorkerSession { op, payload in
            if op == "jobs.demand" {
                let entries = payload["capabilities"] as! [[String: Any]]
                let expected = attempts >= 2 ? [gemma, sam] : capabilities
                precondition(entries.compactMap { $0["profile"] as? String } == expected.map(\.profile))
                for entry in entries {
                    let tiff = attempts == 0
                    precondition(entry["extensions"] as? [String] == (tiff ? autoFormats : formats))
                }
                if attempts < refused {
                    attempts += 1
                    return ["state": "incompatible"]
                }
                return ["state": "ready", "profile": sam.profile, "surface": false]
            }
            precondition(op == "jobs.claim" && payload["extensions"] as? [String] == formats)
            return ["state": "waiting"]
        }
        for _ in 0..<2 {
            let result = try session.poll(capabilities, pressure: { "" }) { _ in fatalError("不应预热") }
            precondition(result.state == "waiting")
        }
    }
}

final class DeviceFixture {
    let lease = "3d377e08-decd-4767-ab3e-eaac0a3bb0ae"
    let image = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
    var digest: String { Data(SHA256.hash(data: image)).base64EncodedString() }
    var selected: MacWorkerCapability
    var state = "ready", pressure = ""
    private let lock = NSRecursiveLock()
    var captured = [(String, [String: Any])]()
    var onCall: ((String, [String: Any]) throws -> Void)?
    var claim = [String: Any]()
    var submission: [String: Any] = ["state": "accepted"]
    var meshReply = "accepted"
    var extensionName = "png"
    var surface = false
    var corrupt = false
    var originals = [String: Data]()
    init(_ selected: MacWorkerCapability) { self.selected = selected }

    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        captured.append((operation, payload))
        try onCall?(operation, payload)
        switch operation {
        case "jobs.demand":
            return state == "ready" ? ["state": state, "profile": selected.profile, "surface": surface] : ["state": state]
        case "jobs.claim", "surface.claim":
            return ["state": operation == "jobs.claim" ? "leased" : "job", "profile": selected.profile,
                    "lease": lease, "frame": digest, "delay": 0.25].merging(claim) { _, new in new }
        case "jobs.input", "surface.input":
            let image = originals[payload["lease"] as! String] ?? self.image
            let offset = payload["offset"] as! Int
            var bytes = image.dropFirst(offset).prefix(38)
            if corrupt { bytes[offset] = 9 }
            return ["state": "ok", "size": image.count, "extension": extensionName,
                    "digest": Data(SHA256.hash(data: image)).base64EncodedString(),
                    "data": bytes.base64EncodedString()]
        case "jobs.submit": return submission
        case "jobs.mesh": return ["state": meshReply]
        case "surface.submit": return ["state": "accepted"]
        case "jobs.fail": return ["state": "retry"]
        case "surface.fail": return ["state": "failed"]
        default: fatalError("意外操作")
        }
    }

    var operations: [String] { captured.map { $0.0 } }
    var last: [String: Any] { captured.last!.1 }
}

try check("人脸仅提交画面和 512 维单位向量候选，零人成功，旧特征与额外身份字段被拦截") {
    typealias Packet = MacWorkerSession.Packet
    let detection: Packet = ["box": [0.1, 0.1, 0.8, 0.8], "eyes": [[0.2, 0.1], [0.6, 0.1]],
                             "confidence": 0.91, "vector": [1.0] + Array(repeating: 0.0, count: 511)]
    let frame: Packet = ["width": 1, "height": 1, "digest": DeviceFixture(face).digest,
                         "detections": [detection]]
    func submit(_ fields: Packet, accepted: Bool) throws {
        let fixture = DeviceFixture(face)
        fixture.extensionName = "tiff"
        let result = try MacWorkerSession(call: fixture.call).poll(capabilities, pressure: { "" }) { selected in
            precondition(selected == face && fixture.last["extensions"] as? [String] == autoFormats)
            return { bytes, options in
                precondition(bytes == fixture.image && options.isEmpty)
                return ["faces": fields]
            }
        }
        if accepted {
            precondition(result.state == "accepted" && fixture.operations.last == "jobs.submit")
            precondition(NSDictionary(dictionary: fixture.last).isEqual(to: [
                "profile": face.profile, "lease": fixture.lease, "faces": fields]))
        } else {
            precondition(result.state == "retry" && fixture.operations.last == "jobs.fail")
            precondition(fixture.last["reason"] as? String == "encode" && fixture.last["faces"] == nil)
        }
    }
    try submit(frame, accepted: true)
    var noEyes = detection
    noEyes["eyes"] = []
    for n in [0, 64, 65] {
        var fields = frame
        fields["detections"] = Array(repeating: noEyes, count: n)
        try submit(fields, accepted: n <= 64)
    }
    for (key, bad) in ["name": "unknown", "width": 2561, "height": true, "digest": "wrong"] as Packet {
        var fields = frame
        fields[key] = bad
        try submit(fields, accepted: false)
    }
    let invalid: [Packet] = [["identity": "unknown"], ["confidence": true], ["confidence": -0.1],
                             ["box": [0.4, 0.1, 0.4, 0.2]], ["eyes": [[1.1, 0.2], [0.2, 0.2]]],
                             ["vector": [1.0] + Array(repeating: 0.0, count: 127)],
                             ["vector": Array(repeating: 0.0, count: 512)]]
    for bad in invalid {
        var fields = frame
        fields["detections"] = [detection.merging(bad) { _, value in value }]
        try submit(fields, accepted: false)
    }
}

try check("完整 SHA 核对后只提交一张，向量尺寸跟随调度版本") {
    for capability in [gemma] {
        let fixture = DeviceFixture(capability)
        let node = MacWorkerSession(call: fixture.call)
        let vector = Data([0, 0, 128, 63]) + Data(count: 3068)
        let result = try node.poll(capabilities, pressure: { fixture.pressure }) { selected in
            precondition(selected == capability && fixture.operations == ["jobs.demand", "jobs.claim"])
            return { bytes, _ in
                precondition(bytes == fixture.image)
                return ["vector": vector.base64EncodedString()]
            }
        }
        precondition(result.state == "accepted" && result.delay == 0.25)
        precondition(fixture.operations == ["jobs.demand", "jobs.claim", "jobs.input", "jobs.input", "jobs.submit"])
        precondition(NSDictionary(dictionary: fixture.last).isEqual(to: ["profile": capability.profile,
            "lease": fixture.lease, "vector": vector.base64EncodedString()]))
    }
}

func automaticBatch(_ server: DeviceFixture) -> [String] {
    let rest: [MacWorkerSession.Packet] = (1...3).map { index in
        let lease = UUID().uuidString, bytes = server.image + Data([UInt8(index)])
        server.originals[lease] = bytes
        return ["state": "leased", "profile": server.selected.profile, "lease": lease,
                "frame": Data(SHA256.hash(data: bytes)).base64EncodedString(), "delay": 0.0,
                "direct": ["path": "session/\(index).png", "size": bytes.count]]
    }
    server.claim = ["batch": rest, "direct": ["path": "session/0.png", "size": server.image.count]]
    return [server.lease] + rest.map { $0["lease"] as! String }
}

func withWorkerShare(_ model: MacWorkerCapability, _ run: (DeviceFixture, [String], [Data]) throws -> Void) throws {
    let server = DeviceFixture(model), leases = automaticBatch(server)
    let images = leases.map { server.originals[$0] ?? server.image }
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = root.appendingPathComponent("session")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
        for key in ["root", "testShare", "aiExcludedFolders"] { prefs.removeObject(forKey: key) }
        try? fm.removeItem(at: root)
    }
    for (i, image) in images.enumerated() { try image.write(to: folder.appendingPathComponent("\(i).png")) }
    // Foundation may shorten /private/tmp to /tmp, which O_NOFOLLOW_ANY rejects.
    guard let path = realpath(root.path, nil) else { throw CocoaError(.fileReadUnknown) }
    defer { free(path) }
    prefs.set(String(cString: path), forKey: "root")
    prefs.set(String(cString: path), forKey: "testShare")
    try run(server, leases, images)
}

let gemmaVectors = (0..<4).map { index in
    (Data(count: index * 4) + Data([0, 0, 128, 63]) + Data(count: 3068 - index * 4)).base64EncodedString()
}

try check("网络卷打开停滞时只退未提交的租约，只报到不领单，系统返回后自动恢复") {
    for (model, slot, completed) in [(gemma, 0, 0), (gemma, 2, 0), (sam, 1, 1)] {
        try withWorkerShare(model) { server, leases, _ in
            let gate = DispatchSemaphore(value: 0)
            let wait: (String) -> Void = { path in
                if path == "session/\(slot).png" { _ = gate.wait(timeout: .now() + 1) }
            }
            prefs.set(wait, forKey: "testShareOpen")
            defer { prefs.removeObject(forKey: "testShareOpen"); gate.signal() }
            let node = MacWorkerSession(call: server.call)
            func poll() throws -> String {
                try node.poll([model], pressure: { server.pressure }) { _ in
                    { _, _ in
                        if model == sam { return ["pose": [:]] }
                        return ["results": gemmaVectors.map { ["vector": $0] }]
                    }
                }.state
            }
            let first = try poll()
            precondition(first == "volume", "网络卷仍在等待，实际状态 \(first)")
            let returned = leases.dropFirst(completed)
            precondition(server.operations == ["jobs.demand", "jobs.claim"] + Array(repeating: "jobs.submit", count: completed)
                         + Array(repeating: "jobs.fail", count: returned.count))
            precondition(server.captured.dropFirst(2).compactMap { $0.1["lease"] as? String } == leases)
            precondition(server.captured.suffix(returned.count).allSatisfy {
                $0.1["reason"] as? String == "interrupted" && $0.1["pressure"] as? String == "manual"
            })
            for pressure in ["", "editing", "manual", ""] {
                server.pressure = pressure
                server.captured = []
                let state = try poll()
                precondition(state == (pressure.isEmpty ? "volume" : pressure))
                precondition(server.operations == ["jobs.demand"])
                precondition(server.last["pressure"] as? String == (pressure.isEmpty ? "manual" : pressure))
            }
            prefs.removeObject(forKey: "testShareOpen")
            gate.signal()
            let deadline = DispatchTime.now() + 1
            var resumed = "volume"
            while resumed == "volume" && .now() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
                resumed = try poll()
            }
            precondition(resumed == "accepted" && server.operations.suffix(4).allSatisfy { $0 == "jobs.submit" })
        }
    }
}

try check("全速补领和异步提交，TLS 原片按四张推理，跨模型复用只限同一已授权副本") {
    typealias Packet = MacWorkerSession.Packet
    let server = DeviceFixture(gemma)
    let node = MacWorkerSession(call: server.call)
    var round = 0
    func group(_ profile: String, _ count: Int, start: Int, epoch: Int = 1) -> Packet {
        let items: [Packet] = (start..<(start + count)).map { i in
            ["state": "leased", "profile": profile, "frame": server.digest, "delay": 0.0,
             "copyKey": "\(epoch)/\(i)", "lease": UUID().uuidString,
             "direct": ["path": "shots/\(i).png", "size": server.image.count]]
        }
        return items[0].merging(["batch": Array(items.dropFirst()), "pipeline": 16]) { _, new in new }
    }
    server.onCall = { op, payload in
        if op == "jobs.claim" {
            precondition(payload["pipeline"] as? Int == 16)
            round += 1
            if round == 1 { server.claim = group(gemma.profile, 16, start: 0) }
            if round == 2 { server.claim = group(gemma.profile, 4, start: 16) }
        }
    }
    var completed = 0, batches = 0
    let result = try node.poll([gemma, face], pressure: { "" }, accepted: { completed += 1 }) { _ in
        { data, options in
            precondition(options["sizes"] as? [Int] == Array(repeating: server.image.count, count: 4))
            batches += 1
            return ["results": gemmaVectors.map { ["vector": $0] }]
        }
    }
    precondition(result.state == "accepted" && completed == 20 && batches == 5 && round == 2)
    let submits = server.captured.filter { $0.0 == "jobs.submit" }
    precondition(Set(submits.compactMap { $0.1["lease"] as? String }).count == 20)
    precondition(submits.allSatisfy { $0.1["direct"] == nil })
    server.selected = face
    for epoch in [1, 2] {
        server.captured.removeAll()
        server.claim = group(face.profile, 4, start: 0, epoch: epoch)
        let result = try node.poll([gemma, face], pressure: { "" }) { _ in
            { data, _ in
                precondition(data == server.image)
                return ["faces": ["width": 1, "height": 1, "digest": server.digest, "detections": []] as Packet]
            }
        }
        precondition(result.state == "accepted" && server.operations.contains("jobs.input") == (epoch == 2))
        precondition(server.captured.filter { $0.0 == "jobs.submit" && $0.1["direct"] != nil }.count == (epoch == 1 ? 4 : 0))
    }
}

try check("新版 NAS 的暂停回执阻止后续回传，未提交租约只归还一次") {
    try withWorkerShare(gemma) { server, leases, _ in
        server.claim["pipeline"] = 4
        server.submission["paused"] = true
        var accepted = 0
        let result = try MacWorkerSession(call: server.call).poll([gemma], pressure: { "" }, accepted: { accepted += 1 }) { _ in
            { _, _ in ["results": gemmaVectors.map { ["vector": $0] }] }
        }
        precondition(result.state == "paused" && accepted == 1)
        precondition(server.captured.compactMap { $0.1["lease"] as? String } == leases)
        precondition(server.operations.suffix(3).allSatisfy { $0 == "jobs.fail" })
    }
}

try check("Gemma 直读四张只发一个无标识推理帧，按各自原片摘要和租约提交，坏图只退本张") {
    try withWorkerShare(gemma) { server, leases, images in
        let node = MacWorkerSession(call: server.call)
        var completed = 0
        let outcome = try node.poll([gemma], pressure: { "" }, accepted: { completed += 1 }) { _ in
            { bytes, options in
                precondition(options.count == 1 && options["sizes"] as? [Int] == images.map(\.count))
                precondition(bytes == images.reduce(Data(), +) && completed == 0)
                return ["results": [["vector": gemmaVectors[0]], ["error": "decode"],
                                    ["vector": gemmaVectors[2]], ["vector": gemmaVectors[3]]]]
            }
        }
        precondition(outcome.state == "accepted" && outcome.delay == 0.25 && completed == 3,
                     "\(outcome), accepted \(completed), \(server.operations), \(server.last["reason"] ?? "")")
        precondition(server.operations == ["jobs.demand", "jobs.claim", "jobs.submit", "jobs.fail", "jobs.submit", "jobs.submit"])
        for (i, entry) in server.captured.dropFirst(2).enumerated() {
            var expected: MacWorkerSession.Packet = ["profile": gemma.profile, "lease": leases[i]]
            if i == 1 { expected["reason"] = "decode" }
            else {
                expected["batch"] = true
                expected["vector"] = gemmaVectors[i]
                expected["direct"] = ["digest": Data(SHA256.hash(data: images[i])).base64EncodedString(),
                                      "size": images[i].count]
            }
            precondition(NSDictionary(dictionary: entry.1).isEqual(to: expected))
        }
    }
}

try check("Gemma 已合批仍在每份回执后让出，暂停和选片都只退未提交的租约") {
    for mode in ["paused", "editing"] {
        try withWorkerShare(gemma) { server, leases, images in
            if mode == "paused" { server.submission["paused"] = true }
            else { server.onCall = { op, _ in if op == "jobs.submit" { server.pressure = "editing" } } }
            let node = MacWorkerSession(call: server.call)
            let result = try node.poll([gemma], pressure: { server.pressure }) { _ in
                { _, options in
                    precondition(options["sizes"] as? [Int] == images.map(\.count))
                    return ["results": gemmaVectors.map { ["vector": $0] }]
                }
            }
            precondition(result.state == mode && server.operations == [
                "jobs.demand", "jobs.claim", "jobs.submit", "jobs.fail", "jobs.fail", "jobs.fail"])
            precondition(server.captured.compactMap { $0.1["lease"] as? String } == leases)
            precondition(server.captured.suffix(3).allSatisfy {
                $0.1["pressure"] as? String == (mode == "paused" ? "manual" : "editing")
            })
        }
    }
}

try check("Gemma 跳过排除和缺失副本合并其余两张，缺失副本另走授权输入，提交前重查排除") {
    try withWorkerShare(gemma) { server, leases, images in
        let folder = prefs.string(forKey: "root")! + "/session"
        prefs.set([folder + "/1.png"], forKey: "aiExcludedFolders")
        try fm.moveItem(atPath: folder + "/2.png", toPath: folder + "/missing.png")
        let node = MacWorkerSession(call: server.call)
        let result = try node.poll([gemma], pressure: { "" }) { _ in
            { bytes, options in
                if options.isEmpty {
                    precondition(bytes == images[2])
                    prefs.set([folder + "/1.png", folder + "/3.png"], forKey: "aiExcludedFolders")
                    return ["vector": gemmaVectors[2]]
                }
                precondition(options["sizes"] as? [Int] == [images[0].count, images[3].count])
                precondition(bytes == images[0] + images[3])
                return ["results": [["vector": gemmaVectors[0]], ["vector": gemmaVectors[3]]]]
            }
        }
        precondition(result.state == "restricted")
        let submits = server.captured.filter { $0.0 == "jobs.submit" }.map(\.1)
        precondition(submits.compactMap { $0["lease"] as? String } == [leases[0], leases[2]])
        precondition(submits[0]["direct"] != nil && submits[1]["direct"] == nil)
        precondition(server.captured.filter { $0.0 == "jobs.input" }.allSatisfy { $0.1["lease"] as? String == leases[2] })
        let skipped = server.captured.filter { $0.1["restricted"] as? Bool == true }
        precondition(skipped.compactMap { $0.1["lease"] as? String } == [leases[1], leases[3]])
    }
}

try check("同一模型一次领取四张并逐张提交，只预热一次，批尾沿用 NAS 限速") {
    let server = DeviceFixture(gemma), vector = (Data([0, 0, 128, 63]) + Data(count: 3068)).base64EncodedString()
    let leases = automaticBatch(server)
    let node = MacWorkerSession(call: server.call)
    var warmed = false, completed = 0
    let result = try node.poll(capabilities, pressure: { "" }, accepted: { completed += 1 }) { model in
        precondition(!warmed && model == gemma)
        warmed = true
        return { bytes, _ in
            precondition(bytes == (server.originals[leases[completed]] ?? server.image))
            return ["vector": vector]
        }
    }
    let submits = server.captured.filter { $0.0 == "jobs.submit" }.map(\.1)
    precondition(server.captured[1].1["batch"] as? Int == 4)
    precondition(submits.compactMap { $0["lease"] as? String } == leases)
    precondition(submits.allSatisfy { $0["batch"] as? Bool == true && $0["direct"] == nil })
    precondition(result.state == "accepted" && result.delay == 0.25 && completed == 4)
}

try check("本机排除只退本张，继续同批合规副本，短时跳过已退副本且不发送路径") {
    prefs.set("/restricted", forKey: "root")
    prefs.set(["/restricted/private"], forKey: "aiExcludedFolders")
    defer {
        prefs.removeObject(forKey: "root")
        prefs.removeObject(forKey: "aiExcludedFolders")
    }
    let server = DeviceFixture(gemma), leases = automaticBatch(server)
    server.claim["direct"] = ["path": "private/0.png", "size": server.image.count]
    let node = MacWorkerSession { op, fields in
        let reply = try server.call(op, fields)
        if op == "jobs.fail" && fields["restricted"] as? Bool == true {
            return ["state": "retry", "revision": 41]
        }
        return reply
    }
    var completed = 0
    let result = try node.poll(capabilities, pressure: { "" }, accepted: { completed += 1 }) { _ in
        { bytes, _ in
            precondition(bytes == server.originals[leases[completed + 1]])
            return ["vector": (Data([0, 0, 128, 63]) + Data(count: 3068)).base64EncodedString()]
        }
    }
    precondition(result.state == "accepted" && completed == 3)
    let returned = server.captured.filter { $0.0 == "jobs.fail" }.map(\.1)
    precondition(returned.count == 1 && returned[0]["lease"] as? String == leases[0])
    precondition(!server.captured.contains { $0.0 == "jobs.input" && $0.1["lease"] as? String == leases[0] })
    let sent = server.captured.filter { $0.0 == "jobs.submit" }.compactMap { $0.1["lease"] as? String }
    precondition(sent == Array(leases.dropFirst()))
    server.claim = ["state": "waiting"]
    _ = try node.poll(capabilities, pressure: { "" }) { _ in fatalError() }
    precondition(Array(server.operations.suffix(2)) == ["jobs.demand", "jobs.claim"])
    precondition(server.captured.suffix(2).allSatisfy { $0.1["skip"] as? [Int] == [41] })
    let wire = try JSONSerialization.data(withJSONObject: server.captured.map(\.1))
    precondition(!String(decoding: wire, as: UTF8.self).contains("private"))
}

try check("一张成功后暂停、选片或第二张异常，仅交还未完成的租约") {
    for mode in ["paused", "editing", "encode"] {
        let server = DeviceFixture(gemma), leases = automaticBatch(server)
        let node = MacWorkerSession(call: server.call)
        if mode == "paused" { server.submission["paused"] = true }
        if mode == "editing" {
            server.onCall = { op, _ in if op == "jobs.submit" { server.pressure = "editing" } }
        }
        var completed = 0
        do {
            let result = try node.poll(capabilities, pressure: { server.pressure }, accepted: { completed += 1 }) { _ in
                { _, _ in
                    if completed > 0 { throw MacWorkerProcess.Failure.engine }
                    return ["vector": (Data([0, 0, 128, 63]) + Data(count: 3068)).base64EncodedString()]
                }
            }
            precondition(result.state == mode)
        } catch MacWorkerProcess.Failure.engine { precondition(mode == "encode") }
        try node.release(pressure: "manual")
        let returned = server.captured.filter { $0.0 == "jobs.fail" }.map(\.1)
        precondition(completed == 1 && returned.compactMap { $0["lease"] as? String } == Array(leases.dropFirst()))
        precondition(returned.dropFirst(mode == "encode" ? 1 : 0).allSatisfy {
            $0["reason"] as? String == "interrupted" && $0["pressure"] as? String == (mode == "editing" ? "editing" : "manual")
        })
    }
}

try check("只请求相对路径，未配置共享目录走既有授权输入，异常路径与排除目录都不取图") {
    let server = DeviceFixture(gemma), node = MacWorkerSession(call: server.call)
    let path = "session/frame.png"
    func run(_ name: String) throws -> String {
        server.captured = []
        server.claim = ["batch": [], "direct": ["path": name, "size": server.image.count]]
        let result = try node.poll(capabilities, pressure: { "" }) { _ in
            { bytes, options in
                precondition(bytes == server.image && options.isEmpty)
                return ["vector": (Data([0, 0, 128, 63]) + Data(count: 3068)).base64EncodedString()]
            }
        }
        return result.state
    }
    let state = try run(path)
    precondition(state == "accepted" && server.captured[1].1["direct"] as? String == "smb-v1")
    precondition(server.operations.contains("jobs.input") && server.last["direct"] == nil)
    for bad in ["../a.png", "/a.png", "dir//a.png", "dir/./a.png", "dir\\a.png", ".hidden/a.png",
                "#Recycle/a.png", "a\0.png", "a.png:other", "a.nef", "png", "a.jpg."] {
        let result = try run(bad)
        precondition(result != "accepted" && !server.operations.contains("jobs.input"))
    }
    prefs.set("/restricted", forKey: "root")
    prefs.set(["/restricted/SESSION"], forKey: "aiExcludedFolders")
    defer {
        prefs.removeObject(forKey: "root")
        prefs.removeObject(forKey: "aiExcludedFolders")
    }
    let excluded = try run(path)
    precondition(excluded == "restricted" && !server.operations.contains("jobs.input"))
}

try check("翻图不中断已明确指定的一张，电池和手动暂停仍立即让出") {
    for reason in ["editing", "battery", "manual"] {
        let server = DeviceFixture(sam)
        server.claim = ["manual": true, "batch": []]
        let node = MacWorkerSession(call: server.call)
        let result = try node.poll([sam], pressure: { server.pressure }) { _ in
            { _, _ in
                server.pressure = reason
                let pose: [String: Any] = ["digest": server.digest, "width": 1, "height": 1, "bodies": []]
                return ["pose": pose]
            }
        }
        precondition(result.state == (reason == "editing" ? "accepted" : reason))
        precondition(server.operations.last == (reason == "editing" ? "jobs.submit" : "jobs.fail"))
    }
}

try check("预热、领取、分块、推理时开始选片，停止读取和提交，已有租约交还") {
    for stop in ["jobs.demand", "warmup", "jobs.claim", "jobs.input", "encode"] {
        let server = DeviceFixture(gemma)
        let node = MacWorkerSession(call: server.call)
        server.onCall = { operation, _ in if stop == operation { server.pressure = "editing" } }
        let result = try node.poll(capabilities, pressure: { server.pressure }) { _ in
            if stop == "warmup" { server.pressure = "editing" }
            return { _, _ in
                if stop == "encode" { server.pressure = "editing" }
                throw DeviceFailure.connection
            }
        }
        precondition(result.state == "editing" && !server.operations.contains("jobs.submit"))
        if stop == "jobs.demand" {
            precondition(server.operations == ["jobs.demand"])
        } else {
            precondition(server.operations.last == "jobs.fail")
            precondition(server.last["pressure"] as? String == "editing")
            precondition(server.last["reason"] as? String == "interrupted")
            precondition(server.operations.filter { $0 == "jobs.input" }.count ==
                         (stop == "encode" ? 2 : stop == "jobs.input" ? 1 : 0))
        }
    }
}

try check("有 MHR 时姿态只附带经批准的等效焦距，不向本地推理传凭据和设备信息") {
    let server = DeviceFixture(sam)
    server.claim = ["surfaceSession": true, "unknown": "不得转发"]
    let session = MacWorkerSession(call: server.call)
    let outcome = try session.poll(capabilities, pressure: { "" }) { _ in
        { _, options in
            precondition(NSDictionary(dictionary: options).isEqual(to: ["camera": true]))
            let pose: [String: Any] = ["digest": server.digest, "width": 1, "height": 1, "bodies": []]
            return ["pose": pose, "focal35": 35]
        }
    }
    precondition(outcome.state == "accepted")
    precondition(server.captured[1].1["surface"] as? Bool == true)
    precondition(server.last["focal35"] as? Int == 35 && server.last["retained"] == nil)
}

let guide = Dictionary(uniqueKeysWithValues: (["nose"] + ["left", "right"].flatMap { side in
    ["Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"].map { side + $0 }
}).map { ($0, [0.5, 0.5, 1.0]) })

func validMesh() -> MacWorkerSession.Packet {
    let points = Array(repeating: [0, 0, 1] as [Float], count: 18439).flatMap { $0 }
    let triangles = Array(repeating: [0, 1, 2] as [UInt16], count: 36874).flatMap { $0 }
    return ["format": "mhr-lod1-v1", "width": 1, "height": 1,
            "vertices": points.withUnsafeBytes { Data($0).base64EncodedString() },
            "faces": triangles.withUnsafeBytes { Data($0).base64EncodedString() }]
}

try check("网格和暂停同时返回时，当前帧先交网格，再归还未处理的三张") {
    let server = DeviceFixture(sam), leases = automaticBatch(server)
    server.claim["surfaceSession"] = true
    server.submission = ["state": "accepted", "cache": [guide], "paused": true]
    let pose: [String: Any] = ["width": 1, "height": 1, "digest": server.digest, "bodies": [["guide": guide]]]
    let session = MacWorkerSession(call: server.call)
    let result = try session.poll(capabilities, pressure: { "" }) { _ in
        { bytes, options in
            if !bytes.isEmpty { return ["pose": pose, "retained": true] }
            precondition(options["reuse"] as? Bool == true)
            return ["surface": validMesh()]
        }
    }
    precondition(result.state == "paused" && !session.selecting)
    precondition(Array(server.operations.suffix(5)) == ["jobs.submit", "jobs.mesh", "jobs.fail", "jobs.fail", "jobs.fail"])
    precondition(server.captured.suffix(4).compactMap { $0.1["lease"] as? String } == leases)
}

try check("SAM 只用本帧一次推理，按 NAS 指定的两位人物逆序回传网格，结束即释放") {
    let server = DeviceFixture(sam)
    server.extensionName = "tif"
    server.claim = ["surfaceSession": true]
    var other = guide
    other["leftWrist"] = [0.9, 0.3, 1.0]
    let cache = [other, guide]
    server.submission = ["state": "accepted", "cache": cache]
    let session = MacWorkerSession(call: server.call)
    let pose: [String: Any] = ["width": 1, "height": 1, "digest": server.digest,
                               "bodies": [["guide": guide], ["guide": other]]]
    let mesh = validMesh()
    var captures = 0, selections = 0
    let result = try session.poll(capabilities, pressure: { "" }) { _ in
        { bytes, options in
            if !bytes.isEmpty {
                captures += 1
                precondition(bytes == server.image && options["camera"] as? Bool == true)
                return ["pose": pose, "retained": true, "focal35": 85]
            }
            precondition(NSDictionary(dictionary: options).isEqual(to: [
                "width": 1, "height": 1, "digest": server.digest, "guide": cache[selections],
                "reuse": true, "focal35": 85]))
            selections += 1
            return ["surface": mesh]
        }
    }
    try session.release(pressure: "manual")
    precondition(result.state == "accepted" && !session.selecting && captures == 1 && selections == 2)
    precondition(server.operations == ["jobs.demand", "jobs.claim", "jobs.input", "jobs.input", "jobs.submit",
                                       "jobs.mesh", "jobs.mesh"])
    for (event, expected) in zip(server.captured.suffix(2), cache) {
        precondition(NSDictionary(dictionary: event.1).isEqual(to: [
            "profile": sam.profile, "lease": server.lease, "guide": expected, "mesh": mesh]))
    }
}

try check("SAM 长小数引导经子进程和 NAS 的 JSON 往返后保持逐值一致，拒绝相邻浮点") {
    typealias Rays = [String: [Double]]
    var exact = guide
    // A float32 pixel coordinate divided by 2560, as emitted by SAM.
    exact["nose"] = [0.0044658217579126355, 0.3895099195179774, 1.007982611656189]
    var adjacent = exact
    adjacent["nose"]![0] = exact["nose"]![0].nextDown
    let mesh = validMesh()
    for requested in [adjacent, exact] {
        let server = DeviceFixture(sam)
        server.claim = ["surfaceSession": true]
        server.submission = ["state": "accepted", "cache":
            try JSONSerialization.jsonObject(with: JSONEncoder().encode([requested]))]
        let rays = try JSONSerialization.jsonObject(with: JSONEncoder().encode(exact))
        let pose: [String: Any] = ["width": 1, "height": 1, "digest": server.digest, "bodies": [["guide": rays]]]
        func wire(_ value: Any) throws -> Rays {
            try JSONDecoder().decode(Rays.self, from: JSONSerialization.data(withJSONObject: value))
        }
        var reused = [Rays]()
        let result = try MacWorkerSession(call: server.call).poll(capabilities, pressure: { "" }) { _ in
            { bytes, options in
                if !bytes.isEmpty { return ["pose": pose, "retained": true] }
                if options["discard"] as? Bool == true { return ["discarded": true] }
                reused.append(try wire(options["guide"]!))
                return ["surface": mesh]
            }
        }
        let submitted = try server.captured.filter { $0.0 == "jobs.mesh" }.map { try wire($0.1["guide"]!) }
        let expected = requested == exact ? [exact] : []
        precondition(result.state == "accepted" && reused == expected && submitted == expected)
    }
}

try check("拒绝索引、歧义、重复或未经本帧检测的引导，已接受的姿态不因后续错误重交或报错") {
    let mesh = validMesh()
    var near = guide, other = guide, unobserved = guide
    near["nose"] = [0.500001, 0.5, 1.0]
    other["nose"] = [0.3, 0.5, 1.0]
    unobserved["nose"] = [0.300001, 0.5, 1.0]
    var boolean: [String: Any] = other
    boolean["leftHip"] = [0.5, 0.5, true] as [Any]
    for mode in ["ok", "stale", "offline", "expired", "decode", "editing", "battery", "invalid", "wrongSize"] {
        let server = DeviceFixture(sam)
        server.claim = ["surfaceSession": true]
        let targets: [Any] = [0, [:], guide, near, unobserved, boolean, other, other]
        server.submission = ["state": "accepted", "cache": targets]
        server.onCall = { op, _ in
            if op == "jobs.mesh" && mode == "offline" { throw DeviceFailure.connection }
            if op == "jobs.submit" && mode == "battery" { server.pressure = "battery" }
        }
        if ["stale", "invalid"].contains(mode) { server.meshReply = mode }
        let session = MacWorkerSession(call: server.call)
        let bodies = [guide, near, other].map { ["guide": $0] }
        let pose: [String: Any] = ["width": 1, "height": 1, "digest": server.digest, "bodies": bodies]
        var selections = 0, discarded = false
        let result = try session.poll(capabilities, pressure: { server.pressure }) { _ in
            { bytes, options in
                if !bytes.isEmpty { return ["pose": pose, "retained": true] }
                if options["discard"] as? Bool == true {
                    precondition(!discarded && options.count == 1)
                    discarded = true
                    return ["discarded": true]
                }
                precondition(options["guide"] as? [String: [Double]] == other && options["reuse"] as? Bool == true)
                selections += 1
                if mode == "expired" { return ["error": "expired"] }
                if mode == "decode" { throw MacWorkerProcess.Failure.engine }
                if mode == "editing" { server.pressure = "editing" }
                if mode == "wrongSize" { return ["surface": mesh.merging(["width": 2]) { _, new in new }] }
                return ["surface": mesh]
            }
        }
        try session.release(pressure: "manual")
        precondition(result.state == "accepted" && !session.selecting)
        precondition(selections == (mode == "battery" ? 0 : 1))
        precondition(server.operations.filter { $0 == "jobs.mesh" }.count ==
                     (["ok", "stale", "offline", "invalid"].contains(mode) ? 1 : 0))
        precondition(!server.operations.contains("jobs.fail") && !server.operations.contains("surface.input"))
        precondition(!server.pressure.isEmpty || discarded, "未用完的脱离张量只释放一次")
        server.onCall = nil
    }
}

try check("NAS 拒绝与既有姿态不符的补算时，只退回本张，不停用整台节点") {
    let server = DeviceFixture(sam)
    server.claim = ["surfaceSession": true]
    server.submission = ["state": "invalid"]
    let session = MacWorkerSession(call: server.call)
    let result = try session.poll(capabilities, pressure: { "" }) { _ in
        { _, _ in ["pose": ["width": 1, "height": 1, "digest": server.digest, "bodies": []]] }
    }
    try session.release(pressure: "manual")
    precondition(result.state == "retry" && !session.selecting)
    precondition(Array(server.operations.suffix(2)) == ["jobs.submit", "jobs.fail"])
    precondition(server.last["reason"] as? String == "encode")
}

try check("网格单独领取，在短时限内先取租约再预热，只给解码器选中人物和画面参数") {
    let server = DeviceFixture(sam)
    let view: [String: Any] = ["width": 1, "height": 1, "digest": server.digest, "guide": guide, "focal35": 50]
    server.surface = true
    server.claim = view.merging(["reuse": UUID().uuidString, "unknown": "不可转发"]) { a, _ in a }
    let session = MacWorkerSession(call: server.call)
    let outcome = try session.poll(capabilities, pressure: { "" }) { selected in
        precondition(selected == sam && server.operations.last == "surface.claim")
        precondition(server.last["surface"] == nil && server.last["batch"] == nil && server.last["direct"] == nil)
        return { data, options in
            precondition(data == server.image && NSDictionary(dictionary: options).isEqual(to: view))
            return ["surface": ["format": "mhr-lod1-v1"]]
        }
    }
    precondition(outcome.state == "accepted")
    precondition(server.operations == ["jobs.demand", "surface.claim", "surface.input", "surface.input", "surface.submit"])
    precondition(server.last["reuse"] == nil && server.last["surface"] != nil)
}

try check("提交回复丢失只重报中断，等服务端判断结果是否已接受") {
    let server = DeviceFixture(gemma)
    let session = MacWorkerSession(call: server.call)
    server.onCall = { operation, _ in
        if operation == "jobs.submit" { throw DeviceFailure.connection }
    }
    do {
        _ = try session.poll(capabilities, pressure: { "" }) { _ in
            { _, _ in ["vector": (Data([0, 0, 128, 63]) + Data(count: 3068)).base64EncodedString()] }
        }
        fatalError("连接已断")
    } catch DeviceFailure.connection {}
    server.onCall = { operation, payload in
        if operation == "jobs.fail" {
            precondition(payload["lease"] as? String == server.lease && payload["reason"] as? String == "interrupted")
        }
    }
    server.state = "waiting"
    _ = try session.poll(capabilities, pressure: { "" }) { _ in fatalError() }
    precondition(Array(server.operations.suffix(3)) == ["jobs.submit", "jobs.fail", "jobs.demand"])
}

try check("原片摘要不符和本地编码器混入未授权字段均按单张拒绝") {
    for corrupt in [true, false] {
        let server = DeviceFixture(gemma)
        server.corrupt = corrupt
        let node = MacWorkerSession(call: server.call)
        let outcome = try node.poll(capabilities, pressure: { "" }) { _ in
            { _, _ in
                precondition(!corrupt)
                return ["vector": Data(count: 3072).base64EncodedString(), "path": "secret"]
            }
        }
        precondition(outcome.state == "retry" && server.operations.last == "jobs.fail")
        precondition(server.last["reason"] as? String == (corrupt ? "digest" : "encode"))
        precondition(server.last["path"] == nil)
    }
}

try check("已授权的同一 v4 画面在网格请求中复用一次，不再读原片，也不跨画面复用") {
    for previous in [true, false] {
        let server = DeviceFixture(sam)
        server.claim = ["surfaceSession": true]
        if previous { server.submission["cache"] = [] as [Any] }
        let session = MacWorkerSession(call: server.call)
        let view: [String: Any] = ["width": 1, "height": 1, "digest": server.digest, "guide": guide, "focal35": 35]
        let pose: [String: Any] = ["digest": server.digest, "width": 1, "height": 1,
                                   "bodies": [["guide": guide, "joints": ["nose": ["x": 0.5, "y": 0.5]]]]]
        let first = try session.poll(capabilities, pressure: { "" }) { _ in
            { _, _ in ["pose": pose, "focal35": 35, "retained": true] }
        }
        precondition(first.state == "accepted" && server.last["retained"] as? Bool == true)
        server.state = "waiting"
        _ = try session.poll(capabilities, pressure: { "" }) { _ in fatalError() }
        server.state = "ready"
        server.surface = true
        server.claim = view
        server.claim["reuse"] = previous ? server.lease : UUID().uuidString
        let result = try session.poll(capabilities, pressure: { "" }) { _ in
            { data, options in
                precondition(data.isEmpty == previous)
                precondition((options["reuse"] as? Bool == true) == previous)
                return ["surface": ["format": "mhr-lod1-v1"]]
            }
        }
        precondition(result.state == "accepted")
        precondition(server.operations.contains("surface.input") != previous)
        precondition((server.last["reuse"] as? String == server.lease) == previous)
    }
}

try check("受限离线子进程可被选片打断，不等待模型返回") {
    let activity = MacWorkerActivity()
    let script = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Tests/Luma2/IdleWorker/fixture.py")
    let process = try MacWorkerProcess(interpreter: URL(fileURLWithPath: "/usr/bin/python3"), script: script,
                                       capability: gemma, pressure: { activity.pressure() == "editing" })
    let ready = try process.encode(Data([1,2,3]), [:])
    precondition(ready["error"] as? String == "decode")
    let start = Date()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { activity.resume() }
    do {
        _ = try process.encode(Data([4,5,6]), [:])
        fatalError("阻塞引擎应中断")
    } catch {}
    precondition(-start.timeIntervalSinceNow < 2.0)
}

try check("同时有另一节点抢先领走时不加载，模型起不来不下载输入也不占用尝试") {
    let server = DeviceFixture(gemma)
    let node = MacWorkerSession(call: server.call)
    server.claim = ["state": "waiting"]
    let result = try node.poll(capabilities, pressure: { "" }) { _ in fatalError("租约前不加载") }
    precondition(result.state == "waiting")
    server.claim = [:]
    do {
        let leases = automaticBatch(server)
        defer {
            let returned = server.captured.filter { $0.0 == "jobs.fail" }.map(\.1)
            precondition(returned.compactMap { $0["lease"] as? String } == leases)
            precondition(returned.compactMap { $0["pressure"] as? String } == ["manual", "manual", "manual", "unavailable"])
        }
        _ = try node.poll(capabilities, pressure: { "" }) { _ in throw MacWorkerProcess.Failure.engine }
        fatalError()
    } catch MacWorkerProcess.Failure.engine {}
    precondition(!server.operations.contains("jobs.input") && server.operations.last == "jobs.fail")
    precondition(server.last["reason"] as? String == "interrupted" && server.last["pressure"] as? String == "unavailable")
}

#if !IDLE_QUICK
try checkModels()
#endif

try check("同服务器新配对不会继承上次自动接单，Mac 配对码本地拒绝") {
    func device(_ token: String) throws -> MacDevice {
        let packet: [String: Any] = ["host": "invalid", "port": 7443, "name": "Test", "pin": "test", "token": token]
        return try JSONDecoder().decode(MacDevice.self, from: JSONSerialization.data(withJSONObject: packet))
    }
    let a = try device("fixture-a"), b = try device("fixture-b")
    let settings = MacWorkerRegistration(store: TestPreferences())
    settings.enable(a.pairingID)
    precondition(!settings.enabled(for: b.pairingID))
    do {
        _ = try MacDevice.pair(host: "", port: 0, code: "luma1.mac.invalid.invalid", name: "", role: .worker)
        fatalError()
    } catch DeviceFailure.workerCode {}
}

#if !IDLE_QUICK
check("设备页没有节点时不自动启用，不会从普通设备代取授权") {
    let controller = MacWorkerController()
    controller.start()
    controller.inspect()
    let deadline = Date().addingTimeInterval(3)
    while controller.status.loading && Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    precondition(!controller.status.loading && !controller.status.running && controller.status.node == nil)
    controller.pair(host: "", port: 0, code: "luma1.mac.invalid.invalid", name: "Test")
    while controller.status.loading && Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    precondition(controller.status.message == DeviceFailure.workerCode.localizedDescription)
    precondition(!controller.status.running)
}
#endif

try check("引擎启动时进入选片可及时中断，推理结束后才开始计算待选时限") {
    let activity = MacWorkerActivity()
    let script = URL(fileURLWithPath: fm.currentDirectoryPath)
        .appendingPathComponent("Tests/Luma2/IdleWorker/lifecycle.py")
    let python = URL(fileURLWithPath: "/usr/bin/python3")
    let start = Date()
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { activity.resume() }
    do {
        _ = try MacWorkerProcess(interpreter: python, script: script, capability: large,
                                 pressure: { activity.pressure() == "editing" })
        fatalError("预热时应及时中断")
    } catch {}
    precondition(-start.timeIntervalSinceNow < 2)
    let node = try MacWorkerProcess(interpreter: python, script: script, capability: sam, timeout: 1, pressure: { false })
    _ = try node.encode(Data([1]), [:])
    Thread.sleep(forTimeInterval: 0.65)
    let second = try node.encode(Data(), ["reuse": true])
    precondition(second["error"] as? String == "unmatched")
}
check("设备设置、任务入口、派单侧栏和控件快捷键不抢占本机，快速翻图与标注立即让出") {
    let toolbar = CGRect(x: 480, y: 14, width: 72, height: 32)
    let inspector = CGRect(x: 700, y: 58, width: 320, height: 600)
    let tab = CGRect(x: 912, y: 64, width: 60, height: 30)
    let pick = MacWorkerInput(gallery: true, taskButton: toolbar, taskTab: tab, tasks: inspector)
    var settings = pick
    settings.gallery = false
    precondition(!settings.pointer(at: CGPoint(x: 50, y: 100)) && !settings.key(123))
    precondition(!pick.pointer(at: CGPoint(x: 520, y: 25)))
    precondition(!pick.pointer(at: CGPoint(x: 750, y: 150)))
    precondition(!pick.key(124, taskControl: true))
    precondition(!pick.key(53) && !pick.key(43, command: true))
    precondition(pick.key(123) && pick.key(124) && pick.key(18))
    precondition(pick.pointer(at: CGPoint(x: 350, y: 180)))
    var annotation = pick
    annotation.tasks = .zero
    precondition(!annotation.pointer(at: CGPoint(x: 945, y: 77)))
    precondition(annotation.pointer(at: CGPoint(x: 750, y: 150)))
}
