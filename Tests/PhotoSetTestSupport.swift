import AppKit

// Commit on a second connection after the request has begun. Use the same
// location write as the transfer manager, without touching an actual share.
func checkConcurrentPhotoSearch(_ db: Ratings, photos: [Shot], library: String) throws {
    let transfer = try Ratings(db.url)
    func duringTransfer(_ read: (StopFlag) throws -> Void) throws {
        let flag = StopFlag()
        var checkpoints = 0, written = false
        flag.pausedByTask = {
            checkpoints += 1
            if checkpoints == 2 {
                do {
                    try transfer.link("transfer-" + UUID().uuidString, "destination")
                    written = true
                } catch { return false }
            }
            return false
        }
        try read(flag)
        guard written else { throw fault("检索期间后台传输应能独立提交") }
    }
    try duringTransfer { flag in
        let catalog = try db.photoSetCatalog(photos, matching: photos, libraryID: library,
                                            access: AnalysisAccess(folders: []), flag: flag)
        guard catalog.groups.count == 2, catalog.groups.flatMap(\.photos).count == photos.count else {
            throw fault("传输回执不能打断或改变按造型分套")
        }
    }
    try duringTransfer { flag in
        _ = try ColorSearch(db.url).index(from: db.url, flag: flag)
    }
}

// An empty wall is a valid result. Each scenario decides whether a day or
// particular group is required after the session has finished loading.
func openPhotoSets(in browser: Browser, entry: PhotoSetSession.Entry = .library) throws -> PhotoSetSession {
    browser.showPhotoSets(entry)
    guard let session = browser.workspace?.tool as? PhotoSetSession else { throw fault("套图入口未打开") }
    let deadline = Date().addingTimeInterval(3)
    while session.groups == nil && session.issue.isEmpty && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.001))
    }
    guard session.issue.isEmpty else { throw fault("套图未加载 · " + session.issue) }
    guard session.groups != nil else { throw fault("等待套图加载超时") }
    return session
}
