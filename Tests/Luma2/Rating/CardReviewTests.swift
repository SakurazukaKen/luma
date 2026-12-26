import AppKit
import ImageIO

func checkCardReview(_ base: URL) throws {
    let volume = base.appendingPathComponent("Card")
    let source = volume.appendingPathComponent("DCIM/CAMERA")
    let mac = base.appendingPathComponent("Mac")
    for folder in [source, mac] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let volumes = TransferVolumes(identifyCard: { _ in "fixture" }, outsideCard: { _, _ in true })
    for name in ["A.ARW", "A.JPG", "B.ARW", "B.JPG", "C.JPG"] {
        let data = Data(name.utf8)
        try data.write(to: source.appendingPathComponent(name))
        if name != "B.JPG" && name != "C.JPG" {
            try data.write(to: mac.appendingPathComponent(name.replacingOccurrences(of: "A.", with: "Changed.")))
        }
    }
    let review = try CardReview.scan(volume, roots: [mac.path], volumes: volumes)
    let states = Dictionary(uniqueKeysWithValues: review.rows.map { ($0.shot.stem, $0.status) })
    guard states == ["A": .mac, "B": .partial, "C": .fresh] else { throw fault("历史副本、缺 JPG 或新照片判定错误") }
    print("PASS · 识别无记录且改名的副本，跳过只有 RAW 的组")
    let all = Set(review.rows.map(\.id))
    let changes = try review.importJob(selected: all, destination: mac.path, volumes: volumes)
    guard changes.items.map({ $0.photo.main }) == ["C.JPG"] else { throw fault("重复组或缺件组进入了导入队列") }
    try Data("D.JPG".utf8).write(to: source.appendingPathComponent("D.JPG"))
    try Data("D.JPG".utf8).write(to: mac.appendingPathComponent("D.JPG"))
    let more = try CardReview.scan(volume, roots: [mac.path], volumes: volumes)
    try Data("other".utf8).write(to: mac.appendingPathComponent("Changed.JPG"))
    let result = try more.clear(selected: Set(more.rows.map(\.id)), volumes: volumes)
    let kept = try Set(fm.contentsOfDirectory(atPath: source.path))
    guard result.removed == 1, result.skipped == 1, kept == ["A.ARW", "A.JPG", "B.ARW", "B.JPG", "C.JPG"]
    else { throw fault("清卡未保留变化、缺件或未导入的照片组 · \(result)") }
    print("PASS · 仅清理已确认的完整组，其他组不受影响")
    try cardImportFixtures(base)
}

private func cardImportFixtures(_ base: URL) throws {
    let volume = base.appendingPathComponent("Second")
    let camera = volume.appendingPathComponent("DCIM/100")
    let clip = volume.appendingPathComponent("M4ROOT/CLIP")
    let mac = base.resolvingSymlinksInPath().appendingPathComponent("Target")
    let day = mac.appendingPathComponent("2026/2026-10-10")
    let nas = base.appendingPathComponent("Shared")
    for folder in [camera, clip, day, nas] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let id = "second-card"
    let mount = OriginalMount.smb(host: "unit", root: "photos")
    let network = CardReview.Network(root: nas.path, service: "card-test")
    let key = OriginalMount.key(network.service, path: nas.path)
    prefs.set(mount.identifier, forKey: key)
    defer { prefs.removeObject(forKey: key) }
    var volumes = TransferVolumes(identifyCard: { _ in id }, outsideCard: { _, _ in true })
    volumes.mount = { $0.hasPrefix(nas.path) ? mount : .local }
    let name = "Camera.JPG"
    let original = camera.appendingPathComponent(name)
    let image = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let output = CGImageDestinationCreateWithURL(original as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(output, image.makeImage()!, [kCGImagePropertyExifDictionary:
        [kCGImagePropertyExifDateTimeOriginal: "2026:10:10 10:10:10"]] as CFDictionary)
    guard CGImageDestinationFinalize(output) else { throw fault("照片创建失败") }
    let data = try Data(contentsOf: original)
    try data.write(to: nas.appendingPathComponent(name))
    try Data("Sony".utf8).write(to: clip.appendingPathComponent("C0123.MP4"))
    let occupied = day.appendingPathComponent(name)
    try Data("keep".utf8).write(to: occupied)
    var shared = assemble([["", name]], root: nas.path)[0]
    shared.evidence = PhotoEvidence(digest: "", stamp: nil, changeSeconds: 0, changeNanos: 0,
                                    capture: Capture(day: "2026-10-10"), sharedSize: Int64(data.count))
    let offline = try CardReview.scan(volume, roots: [mac.path], remote: [shared], volumes: volumes)
    guard offline.rows.first?.status == .offline, offline.movies.count == 1 else { throw fault("离线索引应待核验，独立列出原视频") }
    let live = try CardReview.scan(volume, roots: [mac.path], remote: [shared], network: network, volumes: volumes)
    let ids = Set(live.rows.map(\.id))
    guard live.rows.first?.status == .nas else { throw fault("未识别在线 NAS 副本") }
    let localName = "Local.JPG"
    try Data("local".utf8).write(to: camera.appendingPathComponent(localName))
    try Data("local".utf8).write(to: mac.appendingPathComponent(localName))
    let mixed = try CardReview.scan(volume, roots: [mac.path], remote: [shared], network: network, volumes: volumes)
    volumes.mount = { $0.hasPrefix(nas.path) ? nil : .local }
    let cleared = try mixed.clear(selected: Set(mixed.rows.map(\.id)), volumes: volumes, delays: [0,0])
    expect(cleared.removed == 1 && cleared.skipped == 1 && fm.fileExists(atPath: original.path) &&
           !fm.fileExists(atPath: camera.appendingPathComponent(localName).path), "NAS 离线时仅清理本机有副本的组")
    let stop = StopFlag()
    let stopped = try live.clear(selected: ids, volumes: volumes, flag: stop, delays:[1], waiting:{ _ in stop.stop() })
    expect(stopped.removed == 0 && stop.value && fm.fileExists(atPath: original.path), "停止重连保留原卡")
    print("PASS · 断线先处理本地组，离线重试和停止均不误删")
    let current = try CardReview.scan(volume, roots: [mac.path], volumes: volumes)
    guard current.rows.first?.day == "2026-10-10", current.rows.first?.status == .fresh else { throw fault("拍摄日或冲突识别失败") }
    var job = try current.importJob(selected: ids, destination: mac.path, volumes: volumes)
    try job.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 1024, records: base, volumes: volumes,
                    validate: { _ in }, accepted: { _,_ in })
    guard job.complete, let saved = job.proofs.values.first?.first?.destination,
          saved.deletingLastPathComponent().path == day.path, saved.lastPathComponent.hasPrefix("Camera-"),
          try Data(contentsOf: saved) == data, try Data(contentsOf: occupied) == Data("keep".utf8) else { throw fault("同日同名没有安全另存") }
    let again = try CardReview.scan(volume, roots: [mac.path], volumes: volumes)
    guard again.rows.first?.status == .mac else { throw fault("再次插卡未识别改名副本") }
    volumes.identifyCard = { _ in "different" }
    var failed = false
    do { _ = try again.clear(selected: ids, volumes: volumes) } catch { failed = true }
    guard failed, fm.fileExists(atPath: original.path) else { throw fault("未拦截换卡") }
    volumes.identifyCard = { _ in id }
    let lock = NSLock()
    var retries = 0
    volumes.mount = { _ in lock.withLock { retries >= 2 ? mount : nil } }
    let swapped = StopFlag()
    volumes.identifyCard = { _ in swapped.value ? "different" : id }
    let mismatch = try? live.clear(selected: ids, volumes: volumes, delays: [0], waiting: { _ in swapped.stop() })
    expect(mismatch == nil && fm.fileExists(atPath: original.path), "等待重连期间换卡必须停止")
    volumes.identifyCard = { _ in id }
    let resumed = try live.clear(selected: ids, volumes: volumes, delays:[0,0], waiting: { _ in lock.withLock { retries += 1 } })
    expect(resumed.removed == 1 && resumed.skipped == 0 && retries == 2 && !fm.fileExists(atPath: original.path),
           "重连后仅复核并处理原先选中的 NAS 组")
    print("PASS · NAS 在线与离线、同路径异片另存、复插查重、换卡保护和重连补查")
}
