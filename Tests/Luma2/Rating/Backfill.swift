import AppKit

func testLocalBackfill(_ temporary: URL, jpeg: Data) throws {
    let base = temporary.appendingPathComponent("Backfill")
    let local = base.appendingPathComponent("Mac"), nas = base.appendingPathComponent("NAS")
    for folder in [local, nas] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    for i in 0..<3000 {
        try (jpeg + Data(String(i).utf8)).write(to: local.appendingPathComponent("photo-\(i).jpg"))
    }
    var settings = LibrarySettings()
    settings.source = nas.path
    settings.destination = local.path
    settings.save()
    defer { LibrarySettings.reset() }
    let peer = StarPeer()
    let client = try Browser(Ratings(base.appendingPathComponent("paired.sqlite")))
    client.ratingPeer = { peer }
    client.transfers.volumes.writableNAS = { dir($0) }
    client.configureMacRatings(.automatic, pairing: peer.pairingID)
    client.startLibrary()
    waitForPhotos(client)
    expect(client.mac.managedPhotos.count == 3000, "未载入三千组未评分原片")
    try client.semantic.configure(SemanticSettings(runtime: base, allowBattery: true))
    defer { client.semantic.cancel() }
    client.scheduleSemanticAnalysis()
    client.semantic.queue.sync {}
    let jobs = client.localTasks().filter { [.gemma, .upload, .pose, .face].contains($0.queue) }
    let files = try fm.contentsOfDirectory(atPath: nas.path)
    expect((try? client.semantic.progress()) == nil && jobs.isEmpty && files.isEmpty && peer.earlyFrames.isEmpty,
           "全库补齐不得为本机独有的三千组照片上传、推理或排队")
    print("PASS · 3,000 组未评分本机原片，0 项等待、0 上传、0 本机推理")
}
