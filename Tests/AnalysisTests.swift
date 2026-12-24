import AppKit

func checkEncoderFrames() throws {
    let rgba = CGImageAlphaInfo.premultipliedLast.rawValue
    let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 16,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: rgba)!
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 1, width: 2, height: 1))
    context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 2, height: 1))
    let opaque = context.makeImage()!
    let frame = try OfflineEncoder.imageFrame(opaque, bgr: true)
    precondition(frame.kind == 66 && frame.data == Data([
        0,2, 0,2, 0,0,255, 0,0,255, 255,0,0, 255,0,0
    ]), "仅发送正向画面，不传行尾填充")
    let legacy = try OfflineEncoder.imageFrame(opaque, bgr: false)
    precondition(legacy.kind == 73 && legacy.data.starts(with: [137,80,78,71]))
    context.setBlendMode(.copy)
    context.setFillColor(red: 0.6, green: 0.4, blue: 0.2, alpha: 0.5)
    context.fill(CGRect(x: 1, y: 0, width: 1, height: 1))
    let transparent = context.makeImage()!
    let fallback = try OfflineEncoder.imageFrame(transparent, bgr: true)
    let original = try OfflineEncoder.imageFrame(transparent, bgr: false)
    precondition(fallback.kind == 73 && fallback.data == original.data)
    let other = opaque.copy(colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!)!
    let p3 = try OfflineEncoder.imageFrame(other, bgr: true)
    precondition(p3.kind == 73)
}

func checkAnalysis(_ base: URL, image: CGImage) throws {
    try checkEncoderFrames()
    let hidden = base.appendingPathComponent("Private")
    let nested = hidden.appendingPathComponent("260101")
    let allowed = base.appendingPathComponent("Private2/260101")
    for folder in [nested, allowed] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }

    let store = TestPreferences()
    var settings = LibrarySettings(store)
    settings.exclusions = [hidden.path]
    settings.includeExistingExclusions()
    settings.exclusions = [allowed.path]
    settings.save(store)
    let saved = LibrarySettings(store)
    precondition(saved.aiExclusions == [hidden.path] && saved.exclusions == [allowed.path])
    let policy = AnalysisAccess(folders: Set(saved.aiExclusions))
    precondition(policy.exclusion(nested.path) == hidden.path && policy.exclusion(allowed.path) == nil)
    LibrarySettings.reset(store)
    precondition(LibrarySettings(store).aiExclusions == [hidden.path])

    func jpeg(_ image: CGImage, rotation: Int, keyword: String = "") -> Data {
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        let props: [CFString: Any] = [kCGImagePropertyOrientation: rotation,
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCKeywords: [keyword]]]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        precondition(CGImageDestinationFinalize(dest))
        return data as Data
    }

    let raw = allowed.appendingPathComponent("A.ARW")
    let jpg = allowed.appendingPathComponent("A.JPG")
    let shot = assemble([["", "A.ARW", "A.JPG"]], root: allowed.path)[0]
    try jpeg(image, rotation: 1).write(to: raw)
    let portrait = jpeg(image, rotation: 6)
    try portrait.write(to: jpg)
    let initialPair = shot.identified(nil)
    let db = try Ratings(base.appendingPathComponent("frame.sqlite"))
    let annotation = Occurrence(frame: db.annotationFrame(initialPair)!, box: [0, 0, 1, 1], role: .primary)
    let marked = try db.savePerson(annotation, on: initialPair)
    let original = try policy.input(initialPair)
    let history = base.appendingPathComponent("versions")
    let first = try original.record(for: shot, in: history)
    precondition(first == nil)
    precondition(original.version.source == .jpeg && original.image.width == 100 && original.image.height == 200)
    try jpeg(image, rotation: 6, keyword: "漫展").write(to: jpg)
    try ratedXMP(nil, 5).write(to: allowed.appendingPathComponent("A.xmp"))
    let keywords = shot.identified(initialPair.evidence)
    let people = try db.people(on: keywords)
    guard keywords.pairedDigest != initialPair.pairedDigest, people == [marked] else {
        throw fault("仅修改关键词后，配对 JPG 的人物标注丢失")
    }
    let edited = try policy.input(shot)
    let stable = try edited.record(for: shot, in: history)
    precondition(edited.version == original.version && stable == edited.version)
    try jpeg(image, rotation: 8).write(to: jpg)
    let changed = try db.people(on: shot.identified(keywords.evidence))
    precondition(changed.isEmpty)
    let rotated = try policy.input(shot)
    precondition(rotated.version != original.version)
    let crop = image.cropping(to: CGRect(x: 10, y: 0, width: 90, height: 85))!
    try jpeg(crop, rotation: 6).write(to: jpg)
    let updatedPair = shot.identified(initialPair.evidence)
    precondition(initialPair.evidence != nil && initialPair.evidence?.digest == updatedPair.evidence?.digest,
                 "同一 RAW 更换配对 JPG 后仍使用原评分身份")
    precondition(initialPair.frameVersion != nil && updatedPair.frameVersion != nil &&
                 initialPair.frameVersion != updatedPair.frameVersion, "裁剪后的配对 JPG 不得复用原坐标")
    let replaced = try policy.input(updatedPair)
    let prior = try replaced.record(for: shot, in: history)
    precondition(replaced.version != original.version && prior == original.version)

    // Sony-style little endian TIFF with a rotated JPEG interchange stream.
    let full = CGContext(data: nil, width: 1400, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let embedded = jpeg(full.makeImage()!, rotation: 1)
    var arw = Data([73,73,42,0,8,0,0,0,3,0,
                    18,1,3,0,1,0,0,0,6,0,0,0,
                    1,2,4,0,1,0,0,0,50,0,0,0,
                    2,2,4,0,1,0,0,0])
    withUnsafeBytes(of: UInt32(embedded.count).littleEndian) { arw.append(contentsOf: $0) }
    arw.append(contentsOf: [0,0,0,0])
    arw.append(embedded)
    try arw.write(to: raw)
    try Data("broken".utf8).write(to: jpg)
    precondition((try? policy.input(shot)) == nil, "配对 JPG 损坏时不解码 RAW")
    try fm.removeItem(at: jpg)
    precondition((try? policy.input(shot)) == nil, "配对 JPG 离线时不切换画面")
    let rawOnly = assemble([["", "A.ARW"]], root: allowed.path)[0]
    let preview = try policy.input(rawOnly)
    precondition(preview.version.source == .embedded && preview.image.width == 900 && preview.image.height == 1400)
    var sharedShot = rawOnly
    sharedShot.sharedDigests = ["A.ARW": try streamHash(raw).base64EncodedString()]
    let sharedPreview = try policy.input(sharedShot)
    precondition(sharedPreview.version == preview.version)
    try portrait.write(to: raw)
    precondition((try? policy.input(sharedShot)) == nil)
    let fallback = try policy.input(rawOnly)
    precondition(fallback.version.source == .decoded && fallback.image.width == 100 && fallback.image.height == 200)
    try portrait.write(to: jpg)
    let paired = try policy.input(shot)
    precondition(paired.version != fallback.version && paired.version == original.version)

    let privateJPG = nested.appendingPathComponent("A.JPG")
    try portrait.write(to: privateJPG)
    let denied = assemble([["", "A.JPG"]], root: nested.path)[0]
    precondition(render(Request(shot: denied, quality: .view)) != nil)
    precondition((try? policy.input(denied)) == nil)
    precondition((try? policy.reference(privateJPG)) == nil)
    let alternate = base.appendingPathComponent("PRIVATE/260101/A.JPG")
    if fm.fileExists(atPath: alternate.path) { precondition((try? policy.reference(alternate)) == nil) }
    let reference = try policy.reference(jpg)
    precondition(reference == portrait)
    let marker = allowed.appendingPathComponent(TransferReceipt.name("a"))
    for data in [try JSONEncoder().encode(TransferReceipt(files: ["A.JPG"])), Data("broken".utf8)] {
        try data.write(to: marker)
        precondition((try? policy.reference(jpg)) == nil, "未核验的照片组不能授权或重读")
    }
    try fm.removeItem(at: marker)
    let link = allowed.appendingPathComponent("redirect")
    try fm.createSymbolicLink(at: link, withDestinationURL: hidden)
    let linked = link.appendingPathComponent("260101/A.JPG")
    precondition((try? policy.reference(linked)) == nil)
    let alias = allowed.appendingPathComponent("link.jpg")
    try fm.createSymbolicLink(at: alias, withDestinationURL: privateJPG)
    precondition((try? policy.reference(alias)) == nil)
    let cached = cacheBase.appendingPathComponent(UUID().uuidString + ".jpg")
    try fm.createDirectory(at: cacheBase, withIntermediateDirectories: true)
    try portrait.write(to: cached)
    defer { try? fm.removeItem(at: cached) }
    precondition((try? policy.reference(cached)) == nil)
    let cachedShot = assemble([["", cached.lastPathComponent]], root: cacheBase.path)[0]
    precondition((try? policy.input(cachedShot)) == nil)

    // A mixed backup may resume. A refusal must leave the existing day intact.
    let destination = base.appendingPathComponent("backup")
    let day = destination.appendingPathComponent("2026/2026-01-01")
    try fm.createDirectory(at: day, withIntermediateDirectories: true)
    let other = day.appendingPathComponent("Other.jpg")
    try portrait.write(to: other)
    var job = TransferJob(route: .backup, source: hidden.path, destination: destination.path,
        items: [BatchInput(photo: denied, rating: 4, catalogDate: "260101")])
    func backup(_ access: AnalysisAccess, confirm: (String, String) -> Bool) throws {
        try job.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 100000, records: base,
            volumes: TransferVolumes(writableNAS: { dir($0) }), access: access, confirmAI: confirm,
            validate: { _ in }, accepted: { _,_ in })
    }
    try backup(policy) { _,_ in false }
    precondition(!job.complete && !fm.fileExists(atPath: day.appendingPathComponent("A.JPG").path))
    job.items = [BatchInput(photo: assemble([["", "A.JPG"]], root: linked.deletingLastPathComponent().path)[0],
        rating: 4, catalogDate: "260101")]
    try backup(policy) { _,_ in false }
    precondition(!job.complete && !fm.fileExists(atPath: day.appendingPathComponent("A.JPG").path))
    job.items = [BatchInput(photo: denied, rating: 4, catalogDate: "260101")]
    try backup(policy) { from, to in from == nested.path && to == day.path }
    let unchanged = try Data(contentsOf: other)
    precondition(job.complete && unchanged == portrait && policy.exclusion(day.path) == nil)
    try backup(AnalysisAccess(folders: [hidden.path, day.path])) { _,_ in false }
    precondition(job.complete)
}
