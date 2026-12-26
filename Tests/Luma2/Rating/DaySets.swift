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
    print("PASS · 不同分页均可回到整套已核验成员")
}
