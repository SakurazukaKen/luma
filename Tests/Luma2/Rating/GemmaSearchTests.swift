import AppKit

// Synthetic Gemma process speaks the production binary stdin/stdout protocol.
// The network boundary sees only what a paired NAS would receive.
private final class SearchPeer: MacRatingDevice {
    let source = StarPeer()
    var serviceID: String { source.serviceID }
    var pairingID: String { source.pairingID }
    private let lock = NSLock()
    private var requests = [[String: Any]]()
    var sent: [[String: Any]] { lock.withLock { requests } }
    var online = true
    var canEncode = false
    var delayWhite: DispatchSemaphore?
    let white = [Float(1), 0].withUnsafeBytes { Data($0) } + Data(count: 3064)
    let rain = [Float(0), 1].withUnsafeBytes { Data($0) } + Data(count: 3064)

    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        guard operation.hasPrefix("semantic.") else { return try source.call(operation, payload) }
        lock.withLock { requests.append(payload) }
        guard online else { throw DeviceFailure.connection }
        var reply: [String: Any] = ["state": "ok", "profile": SemanticProfile.sharedID,
                                   "token": source.page.token, "dimensions": 768]
        if operation == "semantic.encoder" { return canEncode ? reply : ["state": "disabled"] }
        if operation == "semantic.encode", canEncode, payload["text"] as? String == "雨夜" {
            reply["vector"] = rain.base64EncodedString()
            return reply
        }
        guard operation == "semantic.search", let revisions = payload["revisions"] as? [String],
              let query = payload["vector"] as? String else { throw DeviceFailure.incompatible }
        let first = query == white.base64EncodedString()
        if first { _ = delayWhite?.wait(timeout: .now() + 6) }
        var hits = [[String: Any]]()
        for revision in revisions {
            let files = source.groups[Int(revision)! - 1]["files"] as! [[String: String]]
            let frame = files[0]["sha256"]!
            hits.append(["photo": frame, "frame": frame, "revision": revision,
                         "score": first == (revision == "1") ? 1.0 : 0.0])
        }
        reply["eligible"] = hits.count
        reply["coverage"] = hits.count
        reply["hits"] = hits
        return reply
    }
}

func testGemmaSearch(_ parent: URL, jpeg: Data) throws {
    let root = parent.appendingPathComponent("Gemma检索")
    let remote = root.appendingPathComponent("NAS")
    let local = root.appendingPathComponent("Mac")
    let runtime = root.appendingPathComponent("runtime")
    let python = runtime.appendingPathComponent(".venv/bin/python")
    for folder in [local, runtime.appendingPathComponent("model"), python.deletingLastPathComponent()] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let script = #"""
    #!/usr/bin/python3
    import struct,sys
    def reply(data):
        sys.stdout.buffer.write(struct.pack(">I",len(data))+data)
        sys.stdout.buffer.flush()
    reply(b"ready")
    while header:=sys.stdin.buffer.read(5):
        kind,size=struct.unpack(">BI",header)
        query=sys.stdin.buffer.read(size)
        first=kind!=84 or query.decode()=="逆光下穿白裙的女孩"
        reply(struct.pack("<ff",first,not first)+bytes(3064))
    """#
    try Data(script.utf8).write(to: python)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
    let peer = SearchPeer()
    let db = try Ratings(root.appendingPathComponent("检索.sqlite"))
    let library = try SharedLibrary(db.url)
    for n in 1...3 {
        let photo = local.appendingPathComponent("图\(n).jpg")
        try (jpeg + Data([UInt8(n)])).write(to: photo)
        let digest = try PhotoEvidence.read(photo, cached: nil).digest
        peer.source.groups.append(["location": "图\(n)", "revision": n,
                                    "files": [["path": photo.lastPathComponent, "sha256": digest]]])
        if n != 1 { try fm.removeItem(at: photo) }
    }
    _ = try library.receive(peer, root: remote.path)
    _ = try library.receive(peer, root: remote.path)
    let browser = Browser(try Ratings(db.url))
    browser.root = remote.path
    browser.ratingPeer = { peer }
    browser.load(checkShared: false)
    waitForPhotos(browser)
    browser.loadMac(catalog: nil, roots: [local])
    waitForPhotos(browser)
    try browser.semantic.configure(SemanticSettings(runtime: runtime))
    browser.search()
    let editor = browser.searchSession!
    editor.clear()
    editor.draft.rows = [SearchDraft.Row(.filename("图3"), excluded: true)]
    browser.searchField.stringValue = "逆光下穿白裙的女孩"
    expect(peer.sent.isEmpty, "编辑描述和排除项时不查询")
    editor.parse(applyNow: true)
    waitForPhotos(browser)
    let expected: Set<String> = ["vector", "revisions", "profile", "dimensions", "token", "inventory"]
    let sent = peer.sent.last ?? [:]
    expect(Set(sent.keys) == expected && sent["vector"] as? String == peer.white.base64EncodedString() &&
           Set(sent["revisions"] as? [String] ?? []) == ["1", "2"], "本机编码后仅传向量、版本和严格筛选后的清单版本")
    expect(browser.list.map(\.stem) == ["图1", "图2"] && browser.offlineCount == 1, "NAS 先排序，同一照片优先可用副本")
    print("PASS · 本机提交中文描述，NAS 只收到向量和合格清单版本")

    func submit(_ text: String) {
        browser.search()
        browser.searchField.stringValue = text
        editor.parse(applyNow: true)
    }
    let screenshot = root.appendingPathComponent("私人参考.jpg")
    try jpeg.write(to: screenshot)
    let temporary = screenshot.standardizedFileURL
    let before = peer.sent.count
    browser.search()
    browser.searchField.stringValue = ""
    editor.reference = .temporary(temporary)
    editor.parse(applyNow: true)
    waitForPhotos(browser)
    expect(peer.sent.count > before && peer.sent.allSatisfy { Set($0.keys) == expected } &&
           peer.sent.last?["vector"] as? String == peer.white.base64EncodedString(), "临时参考图只传向量")
    try browser.semantic.configure(nil)
    browser.search()
    editor.update()
    editor.reference = nil
    peer.canEncode = true
    submit("雨夜")
    waitForPhotos(browser)
    expect(browser.list.map(\.stem) == ["图2", "图1"] && browser.searchSummary.contains("由 NAS 编码") &&
           peer.sent.compactMap { $0["text"] as? String } == ["雨夜"], "本机无法编码时，兼容性核对后只回退当前文本")
    peer.canEncode = false
    submit("图")
    waitForPhotos(browser)
    expect(browser.searchSummary.contains("已改用普通文字") && Set(browser.list.map(\.stem)) == ["图1", "图2"] &&
           peer.sent.compactMap { $0["text"] as? String } == ["雨夜"], "模型不可用自动按文字查找，保留排除条件")
    browser.search()
    editor.reference = .temporary(temporary)
    browser.searchField.stringValue = ""
    let count = peer.sent.count
    editor.parse(applyNow: true)
    waitForPhotos(browser)
    expect(peer.sent.count == count && browser.searchSummary.contains("语义搜索暂不可用"), "临时图片无法在本机编码也绝不回退")
    print("PASS · 临时图片不外传，兼容性探测、显式文本回退和不可用提示")
    try browser.semantic.configure(SemanticSettings(runtime: runtime))
    browser.search()
    editor.update()
    editor.reference = nil
    let start = peer.sent.count
    let gate = DispatchSemaphore(value: 0)
    peer.delayWhite = gate
    submit("逆光下穿白裙的女孩")
    let deadline = Date().addingTimeInterval(3)
    while peer.sent.count == start && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    expect(peer.sent.count > start, "已提交的白裙查询应到达 NAS")
    submit("雨夜")
    let end = Date().addingTimeInterval(3)
    while browser.searching && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    gate.signal()
    expect(browser.current?.stem == "图2", "新查询无需等待迟到的旧结果")
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    expect(browser.current?.stem == "图2", "迟到的白裙结果不能覆盖雨夜")
    peer.delayWhite = nil
    print("PASS · 新提交不受迟到的旧查询阻塞或覆盖")

    peer.online = false
    submit("雨夜")
    waitForPhotos(browser)
    expect(browser.searchSummary.contains("索引未完成") && browser.searchSummary.contains("0 / 2"), "断线后零覆盖不等于零命中")

    // Add an indexed Mac original and a local-only hit while the shared
    // index still lacks both vectors. The same query should survive reconnect.
    let macFolder = local.standardizedFileURL
    try (jpeg + Data([4])).write(to: macFolder.appendingPathComponent("图4.jpg"))
    let index = try SemanticIndex(directory: db.directory)
    let access = try browser.currentAnalysisAccess()
    let encoder = SemanticEncoder(runtime: runtime, resources: root)
    for name in ["图1.jpg", "图4.jpg"] {
        let shot = assemble([["", name]], root: macFolder.path)[0].identified(nil, checkGroup: true)
        try index.analyze(shot, access: access, encoder: encoder, authorized: { true })
    }
    browser.loadMac(catalog: nil, roots: [local])
    waitForPhotos(browser)
    expect(Set(browser.list.map(\.stem)) == ["图1", "图4"] && browser.searchSummary.contains("2 / 3") &&
           browser.searchSummary.contains("离线检索"), "断线时使用本机索引，并显示实际覆盖率 \(browser.list.map(\.stem)) · \(browser.searchSummary) · \(browser.notice)")
    browser.select(browser.list.firstIndex { $0.stem == "图4" }!)
    browser.checkedPhotos = [browser.current!.cacheID]
    browser.zoom = true
    browser.offset = NSPoint(x: 7, y: 12)
    browser.gridY = 22
    browser.stripX = 15
    // Losing the local encoder during refresh must never turn a successfully
    // encoded description into a plaintext upload.
    try browser.semantic.configure(nil)
    peer.canEncode = true
    peer.online = true
    browser.search()
    browser.searchField.stringValue = "未提交的草稿"
    browser.hideSearch()
    browser.load(checkShared: false)
    waitForPhotos(browser)
    expect(browser.list.first?.stem == "图2" && browser.list.count == 3 &&
           browser.current?.stem == "图4" && browser.checkedPhotos == [browser.current!.cacheID] &&
           browser.zoom && browser.offset == NSPoint(x: 7, y: 12) && browser.gridY == 22 && browser.stripX == 15,
           "重连按雨夜刷新，合并本机独有照片且不改变查看位置和勾选")
    expect(peer.sent.compactMap { $0["text"] as? String } == ["雨夜"], "已在本机编码的语义查询重连后也不得发送原文")
    print("PASS · 断线覆盖、重连合并、原文保留与查看位置")

    browser.search()
    browser.searchField.stringValue = "图1.jpg"
    let sentBeforeKeyword = peer.sent.count
    editor.parse(applyNow: true)
    waitForPhotos(browser)
    expect(browser.list.map(\.stem) == ["图1"] && peer.sent.count == sentBeforeKeyword,
           "普通文字叠加已有排除条件，原文不交给编码服务")
    submit("图1")
    waitForPhotos(browser)
    expect(browser.list.map(\.stem) == ["图1"] && peer.sent.count == sentBeforeKeyword &&
           SearchSession.isFilename("dsc08023", in: browser) &&
           SearchSession.isFilename("IMG_0172.HEIC", in: browser) &&
           !SearchSession.isFilename("85mm 逆光人像", in: browser), "文件名、相机编号与自然语言应自动区分")
    submit("85mm 逆光人像")
    waitForPhotos(browser)
    expect(browser.semanticQuery?.text == "85mm 逆光人像" && editor.draft.rows.count == 1,
           "默认整句描述搜索，不自动拆出焦距")
    print("PASS · 默认描述检索，文件名直查，编码失败自动退回文字匹配")
}
