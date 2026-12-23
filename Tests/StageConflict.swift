import Foundation

func checkStageConflict(_ root: URL) throws {
    let first = root.appendingPathComponent("first")
    let second = root.appendingPathComponent("second")
    let share = root.appendingPathComponent("share")
    for folder in [first, second, share] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let bytes = Data("first".utf8)
    try bytes.write(to: first.appendingPathComponent("A.ARW"))
    try Data("other".utf8).write(to: second.appendingPathComponent("A.ARW"))
    try Data("photo".utf8).write(to: second.appendingPathComponent("A.JPG"))

    func stage(_ source: URL, _ files: [String], direct: Bool = true) throws -> StagedGroup {
        let photo = assemble([[""] + files], root: source.path)[0]
        return try StagedGroup(BatchInput(photo: photo, rating: 0, catalogDate: "260101"),
                               base: share, nas: true, direct: direct)
    }
    func visible() throws -> [[String]] {
        let rows = try scan(share.path, progress: { _ in }, cancelled: { false })
        return assemble(rows, root: share.path).map(\.files)
    }

    let old = try stage(first, ["A.ARW"])
    try old.write(editRating: false) { _, _ in }
    let proof = try old.verify { _, _ in }
    let marker = old.folder.appendingPathComponent(TransferReceipt.name("A"))
    let original = try Data(contentsOf: marker)
    guard try visible() == [["A.ARW"]] else { throw fault("旧照片组未完成") }

    for direct in [true, false] {
        let other = try stage(second, ["A.ARW", "A.JPG"], direct: direct)
        try other.write(editRating: false) { _, _ in }
        guard try visible().isEmpty else { throw fault("回读前暴露了混合照片组") }
        do {
            _ = try other.verify { _, _ in }
            throw fault("同名异内容的 RAW 通过了回读")
        } catch is ImportConflict {}
        guard try visible() == [["A.ARW"]], try Data(contentsOf: proof[0].destination) == bytes,
              try Data(contentsOf: marker) == original else { throw fault("同名冲突后原片或旧完成记录丢失") }
    }
    let retry = try stage(first, ["A.ARW"])
    try retry.write(editRating: false) { _, _ in }
    guard try retry.verify(traffic: { _, _ in }) == proof else { throw fault("旧原片不能重新核验") }
    print("PASS · conflicting NAS supplement preserves the complete group and permits exact retry")

    try bytes.write(to: second.appendingPathComponent("A.ARW"))
    let jpeg = old.folder.appendingPathComponent("A.JPG")
    do {
        let supplement = try stage(second, ["A.ARW", "A.JPG"])
        try supplement.write(editRating: false) { _, _ in }
        try Data("photo".utf8).write(to: jpeg, options: .atomic)
        do {
            _ = try supplement.verify { _, _ in }
            throw fault("新增件在回读前被同内容文件替换，仍签发了完成记录")
        } catch is ImportConflict {}
    }
    guard try visible().isEmpty, try Data(contentsOf: jpeg) == Data("photo".utf8)
    else { throw fault("替换件被清理或混合照片组被公开") }
    let resumed = try stage(second, ["A.ARW", "A.JPG"])
    try resumed.write(editRating: false) { _, _ in }
    _ = try resumed.verify { _, _ in }
    guard try visible() == [["A.ARW", "A.JPG"]] else { throw fault("未能完整重试被中断的补同步") }
    print("PASS · a substituted supplement stays pending until a fresh whole-group retry")

    try Data("xmp".utf8).write(to: second.appendingPathComponent("A.xmp"))
    let expanded = ["A.ARW", "A.JPG", "A.xmp"]
    do {
        let supplement = try stage(second, expanded)
        try supplement.write(editRating: false) { _, _ in }
        try bytes.write(to: proof[0].destination, options: .atomic)
        do {
            _ = try supplement.verify { _, _ in }
            throw fault("复用的原片在回读前已被替换，仍签发了完成记录")
        } catch is ImportConflict {}
    }
    guard try visible().isEmpty, !fm.fileExists(atPath: old.folder.appendingPathComponent("A.xmp").path)
    else { throw fault("替换后的原片沿用了旧完成记录或遗漏补件") }
    print("PASS · a substituted original cannot inherit a previous receipt")

    do {
        let delayed = try stage(second, expanded)
        try delayed.write(editRating: false) { _, _ in }
        let winner = try stage(second, expanded)
        try winner.write(editRating: false) { _, _ in }
        _ = try winner.verify { _, _ in }
        withExtendedLifetime(delayed) {}
    }
    guard try visible() == [expanded] else { throw fault("迟到的回滚破坏了另一笔已核验的补同步") }
    print("PASS · a superseded attempt does not clean up another writer's verified group")

    try fm.removeItem(at: jpeg)
    let sourceJPEG = second.appendingPathComponent("A.JPG")
    try Data("other".utf8).write(to: sourceJPEG)
    for _ in 0..<2 {
        let mixed = try stage(second, expanded)
        try mixed.write(editRating: false) { _, _ in }
        do {
            _ = try mixed.verify { _, _ in }
            throw fault("用不同内容的 JPG 补齐了已知缺件，覆盖了原有摘要")
        } catch is ImportConflict {}
        guard try visible().isEmpty, !fm.fileExists(atPath: jpeg.path)
        else { throw fault("恢复了本来就有缺件的旧组") }
    }
    try Data("xmp".utf8).write(to: first.appendingPathComponent("A.xmp"))
    let subset = try stage(first, ["A.ARW", "A.xmp"])
    do {
        try subset.write(editRating: false) { _, _ in }
        throw fault("只重试已存在的成员就绕过了待核验清单")
    } catch is ImportConflict {}
    guard try visible().isEmpty else { throw fault("缺件的上次传输不应公开") }
    try Data("photo".utf8).write(to: sourceJPEG)
    let repaired = try stage(second, expanded)
    try repaired.write(editRating: false) { _, _ in }
    _ = try repaired.verify { _, _ in }
    guard try visible() == [expanded] else { throw fault("原件补齐后仍不可见") }
    print("PASS · missing originals retain their expected digests through interrupted retries")

    try Data("photo".utf8).write(to: first.appendingPathComponent("A.JPG"))
    try Data("extra".utf8).write(to: first.appendingPathComponent("A.acr"))
    do {
        let reuse = try stage(second, expanded)
        try reuse.write(editRating: false) { _, _ in }
        let next = try stage(first, expanded + ["A.acr"], direct: false)
        try next.write(editRating: false) { _, _ in }
        try withExtendedLifetime(next) {
            do {
                _ = try reuse.verify { _, _ in }
                throw fault("已有补件待核验，旧清单仍通过了回读")
            } catch is ImportConflict {}
            guard try visible().isEmpty else { throw fault("暂存补件尚未核验，旧清单提前公开") }
        }
    }
    guard try visible() == [expanded] else { throw fault("暂存补件已完整清理，旧清单仍被隐藏") }
    print("PASS · a concurrent staged supplement blocks read-only reuse until rollback")

    let verifiedPair = try Data(contentsOf: marker)
    try Data("extra".utf8).write(to: second.appendingPathComponent("A.acr"))
    let interrupted = try stage(second, expanded + ["A.acr"])
    do {
        try interrupted.write(editRating: false) { _, written in
            if written > 0 { throw CancellationError() }
        }
        throw fault("忽略了补件中断")
    } catch is CancellationError {}
    try withExtendedLifetime(interrupted) {
        guard try visible() == [expanded], try Data(contentsOf: marker) == verifiedPair
        else { throw fault("补件已完整回滚，旧组仍被长批次持有的任务隐藏") }
    }
    print("PASS · a cancelled write restores an unchanged whole group immediately")

    let superseded = try stage(second, expanded + ["A.acr"])
    try superseded.write(editRating: false) { _, _ in }
    let stamp = try FileStamp.read(marker)
    let competing = try String(contentsOf: marker, encoding: .utf8)
        .replacingOccurrences(of: "A.acr", with: "A.dng")
    let handle = try FileHandle(forWritingTo: marker)
    try handle.write(contentsOf: Data(competing.utf8))
    try handle.close()
    var times = [timespec(), timespec(tv_sec: stamp.seconds, tv_nsec: stamp.nanos)]
    guard utimensat(AT_FDCWD, marker.path, &times, 0) == 0, try FileStamp.read(marker) == stamp
    else { throw fault("无法模拟同尺寸同时间的竞争写入") }
    var accepted = false
    do { _ = try superseded.verify { _, _ in }; accepted = true } catch {}
    guard !accepted, try visible().isEmpty, try Data(contentsOf: marker) == Data(competing.utf8)
    else { throw fault("旧任务覆盖了另一笔待核验记录") }
    print("PASS · receipt ownership requires unchanged contents even with identical file metadata")
}
