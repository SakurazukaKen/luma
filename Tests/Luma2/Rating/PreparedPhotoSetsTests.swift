import Foundation

func checkPreparedPhotoSets(_ temporary: URL, jpeg: Data) throws {
    let service = "sets-peer", token = "sets-policy", library = UUID()
    let scope = Ratings.sharedSetLibrary(service: service, id: library)
    let flag = StopFlag()
    let face = FaceDetection(box: [0.1,0.1,0.3,0.3], eyes: [[0.15,0.2],[0.25,0.2]], confidence: 0.98,
                             vector: [1] + Array(repeating: Float(0), count: FaceDetection.dimensions - 1))
    var saved = [String: [String: Any]](), sends = 0, fetches = 0
    func server(_ op: String, _ payload: [String: Any]) throws -> [String: Any] {
        guard op == "sets.suggestions", payload["token"] as? String == token,
              payload["library"] as? String == library.uuidString.lowercased() else { throw fault("套图库错误") }
        if payload["manifest"] as? Bool == true { return ["state":"ok", "signatures":Array(saved.keys)] }
        let key = payload["signature"] as! String
        if let result = payload["result"] as? [String: Any] {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
            guard !text.contains("jpg"), !text.contains("vector"), !text.contains("folder"),
                  !text.contains("box"), saved[key] == nil else { throw fault("自动套图携带了原始资料或重复发送") }
            saved[key] = result
            sends += 1
            return ["state":"ok", "accepted":true]
        }
        fetches += 1
        return ["state":"ok", "result":saved[key]!]
    }
    for mac in ["A", "B"] {
        let dir = temporary.standardizedFileURL.appendingPathComponent("自动分套-" + mac)
        let db = try Ratings(dir.appendingPathComponent("ratings.sqlite"))
        let index = try SemanticIndex(directory: dir)
        var photos = [Shot]()
        for i in 1...4 {
            let name = "\(i).jpg"
            let folder = dir.appendingPathComponent(i == 4 ? "new" : "indexed")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try (jpeg + Data([UInt8(i)])).write(to: folder.appendingPathComponent(name))
            var shot = assemble([["", name]], root: folder.path)[0].identified(nil)
            shot.evidence?.capture = Capture(captured: "2026:07:01 12:00:0\(i)")
            try db.index([shot], receipts: [:])
            try index.analyzeFaces(shot, access: .init(folders: []), detect: { _ in [face] }, authorized: { true })
            if i == (mac == "A" ? 2 : 3) { try db.set(shot, 5) }
            shot.sharedRevision = i
            shot.sharedDigests = [name:shot.frameVersion!]
            photos.append(shot)
        }
        try index.commitPolicy(token, epoch: 1)
        let access = AnalysisAccess(folders: [], token: token, shared: SharedRead(root: dir.path, service: service))
        let state = LibraryCheckpoint(root: dir.path, cursor: mac, total: 4, complete: true, lastSync: nil,
                                      excluded: [], aiExcluded: [], protected: true, ratingService: service)
        let snapshot = SharedSnapshot(state: state, photos: photos)
        func mirror(_ count: Int) throws {
            let name = SemanticProfile.gemma560.remoteID
            let stored = MirrorState(service: service, root: dir.path, profile: name, policy: token,
                                     folders: [], cursor: mac, complete: true)
            let vector = ([Float(1)] + Array(repeating: Float(0), count: SemanticEncoder.bytes / 4 - 1))
                .withUnsafeBytes { Data($0) }
            let rows: [MirrorPage.Row] = photos.prefix(count).map {
                .init(location: String($0.id.dropFirst(dir.path.count + 1)), frame: $0.frameVersion, vector: vector)
            }
            try index.apply(MirrorPage(token: token, profile: name, reset: true, complete: true, cursor: mac, rows: rows),
                            state: stored, replacing: index.mirrorState(),
                            allowed: Dictionary(uniqueKeysWithValues: photos.map { ($0.id, $0.frameVersion!) }))
        }
        func sync() throws -> Bool {
            try db.exchangeAutomaticSets(snapshot: snapshot, library: library, service: service,
                                         token: token, access: access, flag: flag, check: {}, call: server)
        }
        func catalog() throws -> PhotoSetCatalog {
            let current = try Ratings(db.url)
            let groups = try current.photoSetCatalog(photos, matching: photos, libraryID: scope, access: access, flag: flag)
            return try current.selectingCovers(in: groups, libraryID: scope, using: RatingSnapshot(current), flag: flag)
        }
        try mirror(0)
        guard try !sync(), try catalog().groups.isEmpty else { throw fault("仅有人脸不能创建待整理") }
        try mirror(3)
        guard try sync(), try !sync(), sends == 1, fetches == (mac == "A" ? 0 : 1) else {
            throw fault("已有索引应按日生成一次，第二台 Mac 直接复用")
        }
        // A normal inventory scan repeatedly reconciles excluded frames.
        // It must not evict a different day's already synchronized result.
        let other = PreparedPhotoSetDay(day: "2026-07-02", signature: "other", frames: ["old-frame"],
                                       decisions: [:], covers: [:])
        try index.storePreparedDay(other, policy: token, generation: index.analysisGeneration())
        try index.remove(frames: ["old-frame"], missing: [dir.path + "/missing"])
        guard try index.preparedDay(other.day, signature: other.signature) == nil,
              try !sync(), sends == 1, fetches == (mac == "A" ? 0 : 1) else {
            throw fault("清理另一日的旧画面不应清空已同步的套图或触发重新下载")
        }
        let result = try catalog()
        guard result.groups.count == 1, let group = result.groups.first, group.photos.count == 3,
              group.cover.stem == "2", group.suggestedCover == db.identity(photos[1]),
              try db.photoSetRevision(scope) == 0 else { throw fault("未提取特征的第四张不应参与分套，高星封面应跨设备固定") }
        let page = ProtectionPage(epoch: 1, token: token, folders: [], history: [:], cleared: 0, deletions: [])
        let policy = SharedProtection(root: dir.path, service: service, page: page, pending: false)
        try JSONEncoder().encode(policy).write(to: SharedLibrary(db.url).policyURL)
        try db.identities.prepareSharing([], legacy: [:])
        try db.identities.selectRatingService(service)
        try db.identities.calibrate(library, offset: 0)
        let browser = Browser(db)
        browser.root = dir.path
        browser.sharedCheckpoint = state
        browser.online = true
        browser.unified = true
        browser.library = photos
        browser.recount()
        let folder = browser.folderTree.locations.paths(photos[3])[0]
        browser.folderPath = folder
        browser.rebuild()
        waitForPhotos(browser)
        expect(browser.list.map(\.id) == [photos[3].id], "上次浏览的目录中只有未提取搜索特征的照片")
        let wall = try openPhotoSets(in: browser)
        expect(wall.visible == 3 && wall.wall?.cards.first?.cover.id == photos[1].id && wall.catalog == nil,
               "从未索引的目录打开顶部套图，应显示其他目录已同步的封面")
        func waitFor(_ ready: () -> Bool) throws {
            let limit = Date().addingTimeInterval(4)
            while !ready(), Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
            guard ready() else { throw fault("等待套图分页或成员超时 " + wall.issue + wall.notice) }
        }
        wall.activate(0)
        try waitFor { browser.setPicker != nil }
        expect(browser.grid && browser.list.count == 3, "套内选片不受外层未索引目录限制")
        browser.returnToPhotoSets()
        waitForPhotos(browser)
        wall.organize(wall.days[0])
        try waitFor { wall.organizer != nil }
        expect(wall.organizer?.day.total == 3, "只在点分组线时读取当天成员")
        wall.backToWall()
        wall.leave()
        expect(browser.folderPath == folder && browser.current?.id == photos[3].id, "退出套图恢复原目录")
        let scoped = try openPhotoSets(in: browser, entry: .search)
        expect(scoped.days.isEmpty, "按套图检索不应展示搜索范围外的照片")
        scoped.leave()
        if mac == "A" {
            // Seed a materialized gallery independent of the three indexed
            // inputs. Re-running full recognition on first open fails here.
            var sets = [SemanticPhotoSet]()
            for d in 1...14 {
                var members = [Shot]()
                for i in 1...5 {
                    let name = "day-\(d)-\(i).jpg"
                    try (jpeg + Data([UInt8(d), UInt8(i)])).write(to: dir.appendingPathComponent(name))
                    var photo = assemble([["", name]], root: dir.path)[0].identified(nil)
                    photo.evidence?.capture = Capture(captured: String(format: "2026:05:%02d 12:00:%02d", d, i))
                    members.append(photo)
                }
                var set = SemanticPhotoSet(id: "set-\(d)", day: String(format: "2026-05-%02d", d),
                                           photos: members, isPending: false, number: 1,
                                           coverIdentity: db.identity(members[0]))
                set.displayCover(members[0])
                sets.append(set)
            }
            browser.library += sets.flatMap(\.photos)
            browser.recount()
            let projection = PhotoSetCatalog(allGroups: sets, matching: Set(sets.map(\.id)), matched: [], records: .init())
            let source = SetPageSource(browser, access: try browser.browsingAnalysisAccess())
            let version = try source.version(db)
            try index.saveSetList(PhotoSetWall(projection, focusing: nil), groups: sets, version: version,
                                  generation: index.setListGeneration(), access: access,
                                  corrections: db.identities.corrections, flag: flag)
            browser.day = "2026-07-01"
            let session = try openPhotoSets(in: browser)
            expect(session.days.count == 6 && session.wall?.cards.count == 6 && session.visible == 70 &&
                   session.wall?.cards.first?.previews.count == 4 && session.catalog == nil &&
                   session.wall?.cursor == "2026-05-09", "日期独立，首屏仅读六日摘要和全库总数")
            browser.list = []
            session.checkAccess()
            session.nextPage()
            session.nextPage()
            try waitFor { session.days.count == 12 }
            session.nextPage()
            try waitFor { session.days.count == 14 }
            expect(session.wall?.cursor == nil && session.wall?.cards.map(\.id) == sets.reversed().map(\.id) &&
                   session.catalog == nil, "连续翻页去重，直到末页均未读取全库成员")
            session.organize(session.days.last!)
            try waitFor { session.organizer != nil }
            expect(session.catalog?.allGroups.count == 1 && session.organizer?.day.total == 5, "仅展开点中的一天")
            session.toggle(session.organizer!.current.photos.last!)
            session.setCover()
            expect(session.wall?.cards.last?.cover.id == sets[0].photos.last?.id, "改封面保留之前加载的所有页")
            session.backToWall()
            session.activate(13)
            try waitFor { browser.setPicker != nil }
            expect(browser.list.map(\.id) == sets[0].photos.map(\.id), "末页直接进入该套选图")
            browser.returnToPhotoSets()
            waitForPhotos(browser)
            expect(session.days.count == 14 && session.coverIndex == 13, "退出选图保留分页和焦点")
            session.leave()
            let restored = try source.page(version: source.version(db), limit: 14)
            expect(restored.cards.last?.cover.id == sets[0].photos.last?.id, "分页数据库记录手选封面")
            try index.commitPolicy("replaced", epoch: 2)
            do {
                _ = try source.page(version: source.version(db))
                throw fault("撤销授权后不应继续展示旧摘要")
            } catch where error.localizedDescription.contains("授权") && !error.localizedDescription.contains("不应") {}
            print("PASS · 套图数据库首页、连续翻页、按需选片与整理、原位返回、封面持久化及撤权")
        }
        if mac == "B" {
            var pin = PhotoSetOperation(moved: [], offset: nil)
            pin.chooseCover(db.identity(photos[0]), for: group, in: result.records)
            try db.commitPhotoSet(pin, library: scope)
            try mirror(4)
            let offline = try db.exchangeAutomaticSets(snapshot: snapshot, library: library, service: service,
                token: token, access: access, flag: flag, check: {}, call: { _, _ in ["state": "inventory"] })
            guard offline, try catalog().groups.first?.photos.count == 4, sends == 1 else {
                throw fault("清单落后时也应从已核验的索引生成本机结果")
            }
            _ = try sync()
            guard sends == 2, try catalog().groups.first?.cover.stem == "1" else {
                throw fault("补齐新特征不能覆盖手选主图")
            }
        }
    }
    print("PASS · 两台 Mac 自动同步已索引成员和高星封面，避免重复上传并保留手选主图")
}
