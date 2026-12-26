import AppKit

func checkPhotoSetPages(_ temporary: URL, jpeg: Data) throws {
    let base = temporary.appendingPathComponent("套图分页")
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let person = try db.saveProfile(ModelProfile(cn: "棚拍"))
    let folder = base.appendingPathComponent("拍摄")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    for i in 0...SourceFolder.pageSize {
        let name = String(format: "p%02d.jpg", i)
        try (jpeg + Data([UInt8(i)])).write(to: folder.appendingPathComponent(name))
        var shot = assemble([["", name]], root: folder.path)[0].identified(nil)
        shot.evidence?.capture = Capture(captured: String(format: "2025:10:06 10:00:%02d", i))
        try db.index([shot], receipts: [:])
        _ = try db.savePerson(.init(frame: db.annotationFrame(shot)!, box: [0,0,1,1], role: .primary,
                                    model: person.id.uuidString, look: "红裙"), on: shot)
    }
    let browser = Browser(db)
    browser.root = folder.path
    browser.sourceFolder = try SourceFolder(root: folder.path, relative: "", flag: StopFlag(), cached: db.identities.cached)
    func open() throws -> PhotoSetSession {
        browser.showPhotoSets()
        guard let session = browser.workspace?.tool as? PhotoSetSession else { throw fault("分页套图未打开") }
        let deadline = Date().addingTimeInterval(3)
        while session.groups == nil && session.issue.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return session
    }
    var firstID: String?
    for page in 0...1 {
        try browser.openSourcePage(page)
        waitForPhotos(browser)
        let session = try open()
        guard let groups = session.groups, groups.count == 1, let group = groups.first,
              !group.isPending, group.photos.count == SourceFolder.pageSize + 1,
              firstID == nil || firstID == group.id else {
            throw fault("翻页只决定列出的套图，须显示同一整套全部照片 · " + session.issue)
        }
        firstID = group.id
        if page == 1 {
            session.activate(0)
            browser.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: 123)!)
            waitForPhotos(browser)
            expect(browser.currentSource?.page == page && browser.list.count == SourceFolder.pageSize + 1,
                   "套内按住 Option 切图不切换来源分页")
            browser.returnToPhotoSets()
            waitForPhotos(browser)
        }
        session.leave()
    }
    let active = try open()
    guard let group = active.groups?.first, let member = group.photos.first(where: { $0.id != group.cover.id }) else {
        throw fault("测试套图应有封面之外的成员")
    }
    let bin = db.directory.appendingPathComponent("Recycle")
    let entry = try BinEntry.deletion([member], expected: [:])
    try entry.store(in: bin)
    active.checkAccess()
    guard active.groups == nil else { throw fault("已回收的非封面成员不能继续显示") }
    active.leave()
    let after = try open()
    guard after.groups?.first?.photos.count == SourceFolder.pageSize else { throw fault("重开后应隐藏已回收成员") }
    after.leave()
    try entry.restore(in: bin)
    browser.singlePhoto = true
    let one = try open()
    guard one.groups?.flatMap(\.photos).count == 1 else { throw fault("单张授权不能扩大到同目录其他照片") }
    one.leave()
    browser.singlePhoto = false
    browser.sharedCheckpoint = LibraryCheckpoint(root: folder.path, cursor: "1", total: 33, complete: true, lastSync: nil,
                                                  excluded: [], aiExcluded: [], ratingService: "shared")
    let shared = try open()
    browser.sharedCheckpoint?.revoked = true
    shared.checkAccess()
    guard shared.groups == nil, shared.catalog == nil else { throw fault("撤销浏览授权后须停用已打开的套图") }
    shared.leave()
    let revoked = try open()
    guard revoked.groups?.isEmpty == true else { throw fault("不能经旧分页记录展示已撤销授权的照片") }
    revoked.leave()
    try checkPhotoSetPeople(temporary.appendingPathComponent("套图与人脸组"), jpeg: jpeg)
    print("PASS · 不同分页均可回到整套已核验成员")
}

private func checkPhotoSetPeople(_ root: URL, jpeg: Data) throws {
    let root = root.path.hasPrefix("/private/tmp/") ? dir(String(root.path.dropFirst(8))) : root
    let db = try Ratings(root.appendingPathComponent("ratings.sqlite"))
    let index = try SemanticIndex(directory: root)
    let flag = StopFlag(), access = AnalysisAccess(folders: [])
    let photos = try (1...4).map { i -> Shot in
        let name = "guest-\(i).jpg"
        try (jpeg + Data([UInt8(i)])).write(to: root.appendingPathComponent(name))
        var shot = assemble([["", name]], root: root.path)[0].identified(nil)
        shot.evidence?.capture = Capture(captured: "2025:10:06 10:00:0\(i)")
        try db.index([shot], receipts: [:])
        var vector = [Float](repeating: 0, count: 512)
        vector[0] = 1
        let face = FaceDetection(box: [0.1,0.1,0.5,0.5], eyes: [[0.2,0.2],[0.4,0.2]], confidence: i == 2 ? 0.99 : 0.94, vector: vector)
        var detections = [face]
        if i == 4 {
            vector[0] = 0
            vector[1] = 1
            detections.append(FaceDetection(box: [0.6,0.1,0.9,0.5], eyes: [[0.7,0.2],[0.8,0.2]],
                                            confidence: 0.96, vector: vector))
        }
        try index.analyzeFaces(shot, access: access, detect: { _ in detections }, authorized: { true })
        return shot
    }
    let path = root.appendingPathComponent(SemanticIndex.namespace + ".sqlite").path
    try db.peopleSQL("ATTACH DATABASE ? AS features", [path])
    let bytes = "0000803f" + String(repeating: "00", count: SemanticEncoder.bytes - 4)
    try db.peopleSQL("INSERT INTO features.image_eg2_560 VALUES('view',X'\(bytes)')")
    for photo in photos {
        try db.peopleSQL("INSERT INTO features.frame_eg2_560 VALUES(?,'view',X'00')", [photo.frameVersion])
    }
    try db.peopleSQL("DETACH DATABASE features")
    let browser = Browser(db)
    browser.root = root.path
    browser.library = photos
    browser.recount()
    browser.applySearch(PhotoSearch())
    waitForPhotos(browser)
    func browse() throws -> [SemanticPhotoSet] {
        browser.showPhotoSets()
        guard let session = browser.workspace?.tool as? PhotoSetSession else { throw fault("套图未打开") }
        defer { session.leave() }
        let deadline = Date().addingTimeInterval(3)
        while session.groups == nil && session.issue.isEmpty && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard let groups = session.catalog?.groups else { throw fault("套图未加载 · " + session.issue) }
        return groups.filter { !$0.isPending }
    }
    guard try browse().first?.photos.count == 3 else { throw fault("三张直接命中应可浏览同一自动套图") }
    guard try browse().first?.cover.id == photos[1].id else { throw fault("无星套图优先清晰主体") }
    let people = try LocalPeople(library: PeopleLibrary(url: db.url, root: root.path, checkpoint: nil,
        photos: photos, corrections: db.identities.corrections, access: access, exclusions: []), flag: flag)
    let groups = try people.list(q: "", offset: 0, limit: 20, version: nil, flag: flag)
    guard let group = groups.rows.first(where: { $0.count == 4 }),
          let guest = groups.rows.first(where: { $0.count == 1 }) else { throw fault("未找到直接命中的人脸组") }
    let (next, _) = try people.change(.visibility(group: guest.id, members: nil, ignored: true),
                                      version: groups.version, flag: flag)
    guard try browse().first?.photos.map(\.id) == photos.map(\.id) else {
        throw fault("忽略同框嘉宾后，余下主体仍可归入单人套")
    }
    _ = try people.change(.visibility(group: group.id, members: nil, ignored: true), version: next, flag: flag)
    guard try browse().isEmpty else { throw fault("在人物中忽略的人脸组不得继续用于套图") }
}
