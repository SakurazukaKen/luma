import Foundation
import CryptoKit

private final class BackupPeer: LibraryDevice {
    let serviceID = "fixture"
    let root: URL
    var calls = 0
    var batches = [Int]()
    var onBatch: () -> Void = {}
    var failOnce = false
    var stale = false
    init(_ root: URL) { self.root = root }
    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        if operation == "backup.verifyBatch", let groups = payload["groups"] as? [[String: Any]] {
            batches.append(groups.count)
            onBatch()
            if failOnce { failOnce = false; throw DeviceFailure.connection }
            return ["groups": try groups.map { try call("backup.verify", $0) }]
        }
        calls += 1
        guard operation == "backup.verify", let files = payload["files"] as? [String: String],
              let marker = payload["marker"] as? String, payload["day"] as? String == "2025-12-31"
        else { throw DeviceFailure.incompatible }
        let folder = root.appendingPathComponent("2025/2025-12-31")
        let data = try Data(contentsOf: folder.appendingPathComponent(marker))
        let challenge = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard payload["challenge"] as? String == challenge else { throw DeviceFailure.incompatible }
        for (name, expected) in files {
            let body = try Data(contentsOf: folder.appendingPathComponent(name))
            guard Data(SHA256.hash(data: body)).base64EncodedString() == expected else { return ["state": "fallback"] }
        }
        return ["state": "verified", "challenge": stale ? "previous" : challenge]
    }
}

func checkBackupPerformance(root: URL, photo: Shot) throws {
    // Neither a flush failure nor a delayed second callback may escape the
    // write pass. Use barriers instead of depending on a particular disk speed.
    let flushes = UploadFlushes()
    let blocked = DispatchSemaphore(value: 0), second = DispatchSemaphore(value: 0)
    let stamp = try FileStamp.read(file(photo.path(photo.main)))
    var delivered = [FileStamp]()
    try flushes.submit({
        _ = blocked.wait(timeout: .now() + 5)
        throw fault("模拟 SMB 刷盘失败")
    }, created: { _ in delivered.append(stamp) })
    try flushes.submit({ second.signal(); return stamp }, created: { delivered.append($0) })
    guard second.wait(timeout: .now() + 2) == .success, delivered.isEmpty else {
        throw fault("两次刷盘未重叠或工作线程直接发布了回执")
    }
    blocked.signal()
    do {
        try flushes.drain()
        throw fault("刷盘失败未阻止发布")
    } catch where error.localizedDescription.contains("模拟 SMB 刷盘失败") {}
    guard delivered == [stamp] else { throw fault("错误后未等待所有文件关闭") }
    let batch = UploadFlushes()
    var inOrder = [Int]()
    for n in 0..<6 {
        try batch.submit({ stamp }, created: { _ in inOrder.append(n) })
        guard inOrder.count == max(0, n - 1) else { throw fault("超出两份待确认文件") }
    }
    try batch.drain()
    guard inOrder == Array(0..<6) else { throw fault("刷盘回执乱序") }
    print("PASS · SMB 刷盘可与后续写入重叠，最多两份待确认文件，失败时排空并阻止校验")
    var scans = 0
    let cache = TransferListing { _ in
        scans += 1
        return (0..<5000).map { "Photo.\($0).JPG" } + ["photo.42.xmp"]
    }
    for i in 0..<5000 {
        let names = try cache.members(in: root, stem: "PHOTO.\(i)")
        guard names.count == (i == 42 ? 2 : 1) else { throw fault("预检分组错误") }
    }
    guard scans == 1 else { throw fault("重复遍历目录") }
    let policy = NASWorkload()
    policy.startTransfer()
    for poll in ["jobs.overview", "status", "ratings.sync", "protection.check"] {
        try policy.request(poll) { seconds in
            guard !policy.shouldYield, seconds == 24 else { throw fault("轮询触发传输限速或缩短超时") }
        }
    }
    try policy.request("ratings.watch") { seconds in
        guard !policy.shouldYield, seconds == 12 else { throw fault("长轮询不应占用前台优先级") }
    }
    try policy.request("faces.groups") { seconds in
        guard policy.shouldYield, seconds == 24 else { throw fault("人脸请求未获优先级") }
    }
    policy.endTransfer()
    let pacing = NASPacing(last: 0)
    guard !policy.shouldYield, !policy.transferring,
          pacing.delay(bytes: 1_000_000, now: 0, limit: 0, interactive: false) == 0,
          pacing.delay(bytes: 1_000_000, now: 0, limit: 0, interactive: true) == 0.04,
          pacing.delay(bytes: 1_000_000, now: 0, limit: 10, interactive: true) == 0.1,
          pacing.delay(bytes: 1_000_000, now: 1, limit: 10, interactive: false) == 0
    else { throw fault("空闲全速或限速计算异常") }

    for mode in ["verified", "stale", "extra", "replaced"] {
        let target = root.appendingPathComponent("readback-" + mode)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let peer = BackupPeer(target)
        peer.stale = mode == "stale"
        let input = BatchInput(photo: photo, rating: 0, catalogDate: "2025-12-31")
        let stage = try StagedGroup(input, base: target, nas: true, direct: true)
        stage.server = BackupReadback(root: target.path, device: peer)
        let writes = UploadFlushes()
        try stage.write(editRating: false, listing: TransferListing(), flushes: writes) { _, _ in }
        try writes.drain()
        do {
            let proofs = try stage.verify(beforePublish: {
                if mode == "extra" {
                    try Data([1]).write(to: stage.folder.appendingPathComponent("A.NEF"))
                }
                if mode == "replaced" {
                    try Data([1]).write(to: stage.parts[0].target, options: .atomic)
                }
            }) { _, _ in }
            guard mode != "extra", mode != "replaced", proofs.count == photo.files.count,
                  stage.serverVerified == (mode == "verified") else { throw fault("回读或回退错误") }
        } catch is ImportConflict where mode == "extra" {}
          catch is MemberMismatch where mode == "replaced" {}
        guard peer.calls == 1 else { throw fault("应按组核验一次") }
    }
    print("PASS · 5000 组预检只列目录一次，交互让速，NAS 整组校验、旧应答回退和发布前增件检查")
    let folder = root.appendingPathComponent("batch-server")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let peer = BackupPeer(folder)
    peer.failOnce = true
    let service = BackupReadback(root: folder.path, device: peer)
    var stages = [StagedGroup]()
    for index in 0..<5 {
        let item = BatchInput(photo: photo, rating: 0, catalogDate: "2025-12-31", outputStem: "Test\(index)")
        let stage = try StagedGroup(item, base: folder, nas: true, direct: true)
        stage.server = service
        try stage.write(editRating: false) { _,_ in }
        stages.append(stage)
    }
    service.prepare(stages[0..<4])
    for stage in stages { _ = try stage.verify { _, _ in } }
    guard peer.batches == [4, 1], stages.last?.serverVerified == true,
          stages.prefix(4).allSatisfy({ !$0.serverVerified && !$0.readbackReason.isEmpty }) else {
        throw fault("单次连接中断导致整批退回 SMB")
    }
    print("PASS · 同盘先写后验，四组一次请求，短暂失败不影响后续 NAS 端校验")
    try checkParallelBackup(root: root, photo: photo)
    try checkAdaptiveBackup(root: root, photo: photo)
    try checkReceiptRecheck(root: root)
}

private func checkReceiptRecheck(root: URL) throws {
    let marker = root.appendingPathComponent(TransferReceipt.name("marker-fixture"))
    guard let writer = try TransferReceipt(files: ["marker-fixture.JPG"]).begin(at: marker, existing: [:]) else {
        throw fault("缺少测试回执")
    }
    try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_001)], ofItemAtPath: marker.path)
    guard !writer.owns(marker) else { throw fault("时间戳漂移不得放宽回滚") }
    try writer.confirm(marker, file: "marker-fixture.JPG", onNAS: true)
    // A competing writer can change only the UUID with an in-place edit.
    let original = try JSONDecoder().decode(TransferReceipt.self, from: writer.data)
    let changed = String(decoding: writer.data, as: UTF8.self)
        .replacingOccurrences(of: original.attempt!.uuidString, with: UUID().uuidString)
    let file = try FileHandle(forWritingTo: marker)
    try file.write(contentsOf: Data(changed.utf8))
    try file.close()
    do {
        try writer.confirm(marker, file: "marker-fixture.JPG", onNAS: true)
        throw fault("不同写入批次被当作时间戳漂移")
    } catch let error as TransferReceipt.OwnershipChanged where error.reason.contains("内容") {}
    try writer.data.write(to: marker, options: .atomic)
    do {
        try writer.confirm(marker, file: "marker-fixture.JPG", onNAS: true)
        throw fault("替换回执复用了原有身份")
    } catch let error as TransferReceipt.OwnershipChanged where error.reason.contains("身份") {}
    print("PASS · SMB 回执只允许同一文件且逐字节相同的时间漂移，替换、竞争批次和回滚仍受保护")
}

private func checkAdaptiveBackup(root: URL, photo: Shot) throws {
    let base = root.appendingPathComponent("adaptive")
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    let peer = BackupPeer(base)
    var clock: TimeInterval = 0
    peer.onBatch = { if clock < 200 { clock += 5 } }
    let service = BackupReadback(root: base.path, device: peer, now: { clock })
    var scans = [String: Int]()
    let checks = TransferDirectoryChecks { path in
        scans[path, default: 0] += 1
        return try fm.contentsOfDirectory(atPath: path)
    }
    let stages = try (0..<25).map { index -> StagedGroup in
        let input = BatchInput(photo: photo, rating: 0, catalogDate: "2025-12-31", outputStem: "R\(index)")
        let target = try StagedGroup.directory(input, base: base)
        let first = try StagedGroup(input, base: base, nas: true, direct: true,
                                    plan: TransferDestination(item: input, folder: target))
        try first.write(editRating: false) { _,_ in }
        var stage = first
        if index.isMultiple(of: 2) {
            let marker = first.folder.appendingPathComponent(TransferReceipt.name(input.destinationStem))
            guard let pending = try TransferReceipt.read(marker) else { throw fault("缺少待恢复记录") }
            let plan = TransferDestination(item: input, folder: first.folder, pending: pending)
            stage = try StagedGroup(input, base: base, nas: true, direct: true, plan: plan)
            try stage.write(editRating: false) { _,_ in }
        }
        stage.server = service
        stage.directoryChecks = checks
        return stage
    }
    let folder = stages[0].folder
    for (i, time) in [0.0, 15, 70, 130, 200, 210].enumerated() {
        clock = time
        let window = stages[(i * 4)..<(i * 4 + 4)]
        service.prepare(window)
        for (offset, stage) in window.enumerated() {
            let proofs = try stage.verify { _,_ in }
            let expected = i == 0 || i == 5 || ((i == 2 || i == 4) && offset == 0)
            guard stage.serverVerified == expected, proofs.count == photo.files.count,
                  expected || stage.readbackReason == "NAS 端较慢" else { throw fault("慢速切换或试探错误") }
        }
    }
    guard scans[folder.path] == 1, scans[photo.folder] == 1, peer.batches == [4, 1, 1, 4] else {
        throw fault("完成回执或恢复任务导致重复扫描，或探测退避错误 · \(scans) · \(peer.batches)")
    }
    // An external addition before reacquiring a pending marker must not be
    // masked by the writer's own atomic marker replacement.
    try Data([1]).write(to: folder.appendingPathComponent("R24.NEF"))
    try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: folder.path)
    do {
        _ = try stages[24].verify { _,_ in }
        throw fault("恢复时漏掉新增成员")
    } catch is ImportConflict {}
    guard scans[folder.path] == 2 else { throw fault("目录发生外部变化后未重新读取") }
    print("PASS · 24 组含断点恢复仅列一次 NAS 目录，外部增件拒绝发布，慢速切换 SMB 并按退避时间单组试探恢复")
}

private func checkParallelBackup(root: URL, photo: Shot) throws {
    let base = root.appendingPathComponent("parallel")
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    let stages = try (0..<UploadWriters.width).map { index in
        let item = BatchInput(photo: photo, rating: 0, catalogDate: "2025-12-31", outputStem: "P\(index)")
        return try StagedGroup(item, base: base, nas: true, direct: true)
    }
    let meter = TransferMeter(StopFlag()) { _, _, _ in }
    let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    var arrivals = 0
    var loads = 0
    let listing = TransferListing { path in
        loads += 1
        return try fm.contentsOfDirectory(atPath: path)
    }
    let results = try UploadWriters.write(stages, listing: listing, meter: meter) {
        let order = lock.withLock { arrivals += 1; return arrivals }
        if order == 1 {
            guard gate.wait(timeout: .now() + 5) == .success else { throw fault("多个照片组没有重叠写入") }
        } else if order == 2 {
            gate.signal()
            throw ImportConflict(message: "模拟一组冲突")
        }
    }
    var failed = 0, size: Int64 = 0
    for (original, result) in zip(stages, results) {
        do {
            let stage = try result.get()
            guard stage === original else { throw fault("并发写入组次序错误") }
            let proofs = try stage.verify { _, _ in }
            size += proofs.reduce(0) { $0 + $1.copy.size }
            guard proofs.count == photo.files.count else { throw fault("刷盘前提前发布了组") }
        } catch let conflict as ImportConflict where conflict.message == "模拟一组冲突" {
            failed += 1
        }
    }
    guard failed == 1, loads == 2, size == meter.bytes, size > 0 else {
        throw fault("并发冲突隔离、目录缓存或总字节计量错误")
    }
    print("PASS · 状态轮询不限速，多组并行写入共享目录清单和总限速，单组冲突独立处理")
}
