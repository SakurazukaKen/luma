import AppKit

func checkFolderTree(_ parent: URL, jpeg: Data) throws {
    do {
        let nas = "/Volumes/media/photos", mac = "/Mac/ImportPhotos"
        let day = "2026/2026-03-08"
        let remote = assemble([[day, "A.jpg"]], root: nas)[0]
        let different = assemble([["260308", "A.jpg"]], root: mac)[0]
        let copy = assemble([["legacy", "renamed.jpg"]], root: mac)[0]
        let local = assemble([[day, "other.jpg"]], root: mac)[0]
        var library = UnifiedLibrary()
        library.source.photos = [remote]
        library.source.first = ["a": 0]
        library.local.photos = [different, copy, local]
        library.local.first = ["b": 0, "a": 1, "c": 2]
        var folders = Set(library.photos.map(\.folder))
        let locations = FolderLocations(source: nas, target: mac, library: library, folders: &folders)
        var tree = FolderTree(folders: folders, locations: locations)
        for (shot, id) in [(remote, "a"), (different, "b"), (copy, "a"), (local, "c")] {
            tree.include(shot, id: id, stars: 0)
        }
        expect(tree.rows(folded: []).map(\.title) == ["全部", "2026", "2026-03-08"] &&
               tree.label(day) == "0 / 3" && tree.label("") == "0 / 3", "新旧日期共用目录，同名异图不合并")
        tree.update([copy, remote], id: "a", rated: true)
        expect(tree.label("2026") == "1 / 3" && tree.label(day) == "1 / 3" &&
               tree.rows(folded: ["2026"]).count == 2, "跨端改星只计一次，按合并年份折叠")
        expect(locations.directories(day) == [mac + "/260308", mac + "/" + day, nas + "/" + day] &&
               locations.directories("2026") == [mac + "/2026", nas + "/2026"], "排除菜单只接收实际目录")
        print("PASS · NAS 和 ImportPhotos 共用年份日期，保留同名异图与物理目录边界")

        let extra: Set<String> = [mac + "/260308", mac + "/legacy"]
        expect(locations.aiScope(day) == FolderAIScope(nas: day, paths: extra.union([nas + "/" + day, mac + "/" + day])) &&
               locations.aiScope("2026")?.paths == extra.union([nas + "/2026", mac + "/2026"]),
               "日期和年份的 AI 规则同时覆盖本机、归档、旧日期和已确认改名的副本")
        expect(locations.aiAliases()[day] == extra.sorted() &&
               extra.union([nas + "/" + day, mac + "/" + day]).allSatisfy { locations.aiKey(for: $0) == day },
               "双端同步按逻辑日期识别每个物理目录，附加映射只保存非标准位置")
        let other = "2026/2026-03-08 补拍"
        expect(locations.aiScope(other)?.paths == [nas + "/" + other, mac + "/" + other],
               "同名前缀互不影响，未接收的副本也受对应目录规则保护")
        let unpaired = FolderLocations()
        expect(unpaired.aiScope(day) == nil && unpaired.aiScope(nas + "/" + day) == FolderAIScope(nas: nil, paths: [nas + "/" + day]) &&
               locations.aiScope("/Other/2026") == FolderAIScope(nas: nil, paths: ["/Other/2026"]) &&
               locations.aiKey(for: mac + "-other/" + day) == nil, "独立图库不得联动 NAS")
        expect(["", "/", ".", "../x", "a/../b", "a//b", "a/", nas, mac, nas + "/" + day, mac + "/260308"]
            .allSatisfy { locations.aiScope($0) == nil }, "不允许整个图库、越界路径或绝对路径绕过联动")
        let maxName = String(repeating: "相", count: 85)
        let maxPath = String(repeating: maxName + "/", count: 15) + maxName
        expect(locations.aiScope(maxPath)?.nas == maxPath &&
               ["260308", "a/.hidden", "a:b", "a\\b", "a\nb", "a\u{200B}b", maxName + "x", maxPath + "/x"]
            .allSatisfy { locations.aiScope($0) == nil },
            "与 NAS 使用相同的可打印目录名和 UTF-8 长度限制，旧六位目录不得覆盖另一分支")

        // One unrelated shot in a child directory prevents a folder-wide rule
        // on the redirected parent, even when that child is filtered out.
        let unrelated = assemble([["legacy/另一场", "photo.jpg"]], root: mac)[0]
        library.local.first["d"] = library.local.photos.count
        library.local.photos.append(unrelated)
        folders = Set((library.local.photos + library.source.photos).map(\.folder))
        let mixed = FolderLocations(source: nas, target: mac, library: library, folders: &folders)
        expect(mixed.aiScope(day) == nil && mixed.aiScope("2026") == nil &&
               mixed.aiKey(for: mac + "/legacy") == nil && mixed.aiAliases()[day] == nil &&
               mixed.aiScope("legacy/另一场")?.paths == [nas + "/legacy/另一场", mac + "/legacy/另一场"],
               "混合旧目录不得连带排除无关照片，明确的子目录仍可独立操作")
        var imports = UnifiedLibrary()
        imports.local.photos = assemble([["260308/夜场", "A.jpg"]], root: mac)
        imports.local.first = ["a": 0]
        folders = Set(imports.local.photos.map(\.folder))
        let nested = FolderLocations(source: nas, target: mac, library: imports, folders: &folders)
        expect(nested.aiScope(day + "/夜场")?.paths == [nas + "/" + day + "/夜场", mac + "/" + day + "/夜场", mac + "/260308/夜场"] &&
               nested.aiScope("2026")?.paths == [nas + "/2026", mac + "/2026", mac + "/260308"] &&
               nested.aiKey(for: mac + "/260308/夜场") == day + "/夜场",
               "仅本机存在旧日期子目录时年份规则不扩大到接收根，子目录独立联动")
        print("PASS · 联合目录 AI 规则按完整路径和原片身份映射，拒绝跨分支扩大范围")
    }
    try fm.createDirectory(at: parent.appendingPathComponent("路径浏览"), withIntermediateDirectories: true)
    let root = parent.appendingPathComponent("路径浏览").standardizedFileURL.resolvingSymlinksInPath()
    let database = parent.appendingPathComponent("路径索引")
    try fm.createDirectory(at: database, withIntermediateDirectories: true)
    let db = try Ratings(database.appendingPathComponent("tree.sqlite"))
    let left = root.appendingPathComponent("2026-01-01")
    let night = left.appendingPathComponent("外拍/夜场")
    let right = root.appendingPathComponent("2026-01-01 补拍/夜场")
    func photo(_ folder: URL, _ name: String, _ byte: UInt8) throws -> Shot {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try (jpeg + Data([byte])).write(to: folder.appendingPathComponent(name))
        return assemble([["", name]], root: folder.path)[0].identified(nil, checkGroup: true)
    }
    let a = try photo(left, "A.jpg", 1)
    let b = try photo(night, "B.jpg", 2)
    let c = try photo(right, "C.jpg", 3)
    let copy = try photo(right, "B副本.jpg", 2)
    try db.index([a, b, c, copy], receipts: [:])
    try db.set(b, 4)

    var view = Browser(db)
    view.root = ""
    view.onMac = true
    let window = NSWindow(contentRect: R(x: 0, y: 0, width: 1300, height: 940),
                          styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .darkAqua)
    window.contentView = view
    view.loadMac(catalog: nil, roots: [root])
    waitForPhotos(view)
    var drag: NSView?
    func mouse(_ type: NSEvent.EventType, at p: NSPoint) {
        let location = view.convert(p, to: nil)
        let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        if type == .leftMouseDragged { drag?.mouseDragged(with: event) }
        else {
            drag = view.hitTest(location)
            drag?.mouseDown(with: event)
        }
    }
    func paint() {
        view.layoutSubtreeIfNeeded()
        let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: image)
    }
    func click(_ folder: URL?) {
        paint()
        for y in stride(from: 150, to: Int(view.bounds.height), by: 8) {
            let point = view.convert(NSPoint(x: 93, y: y), to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            let menu = view.menu(for: event(.rightMouseDown))
            guard let menu, let row = view.folderRows.first(where: { $0.0.contains(NSPoint(x: 93, y: y)) })?.1,
                  folder.map({ view.folderTree.locations.directories(row.path).contains($0.path) }) ?? row.path.isEmpty
            else { continue }
            if !row.path.isEmpty && !row.path.hasPrefix("/") && view.target == root {
                // B副本 shares a physical folder with unrelated C.
                expect(menu.items.contains { $0.title.contains("目录对应多个日期") } &&
                       !menu.items.contains { $0.title == "提取语义索引" },
                       "同一物理目录混合多个归档分支，不能误排除其他照片 · " + row.path + " " + menu.items.map(\.title).joined())
            } else if !row.path.isEmpty && !row.path.hasPrefix("/") {
                expect(menu.items.filter { $0.title == "排除 AI 分析 · 本机与 NAS" }.count == 1 &&
                       menu.items.contains { $0.title == "提取语义索引" } &&
                       menu.items.contains { $0.title.hasPrefix("保留本机副本") },
                       "同一个日期显示一组联合 AI 和本机副本操作 · " + row.path + " " + menu.items.map(\.title).joined())
            }
            view.mouseDown(with: event(.leftMouseDown))
            waitForPhotos(view)
            return
        }
        expect(false, "左栏未找到 " + (folder?.path ?? "全部"))
    }
    click(left)
    expect(Set(view.list.map(\.id)) == [a.id, b.id], "即使日期前缀相同也只打开指定目录及子目录")
    click(night)
    expect(view.list.map(\.id) == [b.id], "任意层级能独立选中")
    click(right)
    expect(Set(view.list.map(\.id)) == [copy.id, c.id], "同名目录各自返回范围内的副本")
    click(nil)
    expect(view.list.count == 3 && Set(view.list.map(db.identity)) == Set([a, b, c].map(db.identity)),
           "全部恢复全库，跨路径副本只出现一次")
    print("PASS · 按完整路径单选同名目录及子树，全库去重")
    expect(view.accessibilityLabel()?.contains("文件夹 · 全部 · 已评分 1 / 3") == true, "全库按照片身份展示真实已评分数和总数")
    click(left)
    view.select(1)
    view.toggleZoom()
    view.offset = NSPoint(x: 13, y: -17)
    let original = view.current!.id
    let photoWidth = view.width
    paint()
    let checkPhoto = NSPoint(x: view.sidebar + 15, y: view.media.maxY + 28)
    mouse(.leftMouseDown, at: checkPhoto)
    expect(view.accessibilityLabel()!.contains("已勾选 1"), "在单张模式勾选当前照片")
    mouse(.leftMouseDown, at: NSPoint(x: view.searchEntry.midX, y: view.searchEntry.midY))
    expect(view.searchSession != nil, "左栏打开全库搜索")

    expect(view.width == photoWidth, "悬浮搜索不压缩照片区")
    view.searchField.stringValue = "草稿"
    view.closeInspector()
    _ = view.performKeyEquivalent(with: key(3, "f", flags: .command))
    expect(view.searchField.stringValue == "草稿" && view.list.count == 2, "收起搜索后原样打开，保留草稿和浏览范围")
    print("PASS · 收起悬浮搜索保留草稿，不改变照片区宽度")
    view.searchSession!.clear()
    expect(view.list.count == 2 && view.searchField.stringValue.isEmpty,
           "清空只修改草稿，不改变原目录及结果")
    func key(_ code: UInt16, _ text: String, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: code)!
    }
    view.searchField.stringValue = "文件名：jpg，排除文件名：A.jpg，三星以上"
    let enter = key(36, "\r")
    window.firstResponder?.interpretKeyEvents([enter])
    waitForPhotos(view)
    expect(!view.accessibilityLabel()!.contains("已勾选 1"), "提交新查询重置批量勾选范围")
    expect(view.grid && view.list.map(db.identity) == [db.identity(b)] && view.accessibilityLabel()!.contains("全部 · 命中 1"),
           "回车提交一次即可在全库按关键词、排除、最低星级取交集")
    view.search()
    view.searchSession!.clear()
    expect(view.list.map(db.identity) == [db.identity(b)] && view.query != "", "已提交搜索与新草稿独立")
    view.searchSession!.discard()
    let labels = view.accessibilityLabel()!
    expect(labels.contains("排除 文件名 A.jpg") && labels.contains("3 星及以上"), "撤销还原已提交的左栏标签")
    view.search()
    func field() -> NSRect { view.convert(view.searchField.bounds, from: view.searchField) }
    let initial = field()
    mouse(.leftMouseDown, at: NSPoint(x: initial.midX, y: initial.minY - 20))
    mouse(.leftMouseDragged, at: NSPoint(x: initial.midX + 38, y: initial.minY + 10))
    expect(field().origin == NSPoint(x: initial.minX + 38, y: initial.minY + 30), "拖动标题栏移动搜索窗")
    let star3 = NSPoint(x: field().midX, y: field().maxY + 24)
    mouse(.leftMouseDown, at: star3)
    expect(!view.accessibilityLabel()!.contains("3 星及以上") && view.list.count == 1, "再次点击同一颗星只移除草稿条件")
    mouse(.leftMouseDown, at: star3)
    expect(view.accessibilityLabel()!.contains("3 星及以上") && view.list.count == 1, "点击星级设置下限，不改变已提交结果")
    paint()
    // The storage-card entry shifts the tag list below the search button.
    guard let firstTag = view.hits.map(\.0).first(where: {
        $0.minY > view.searchEntry.maxY && $0.maxX < view.sidebar &&
            $0.width == view.sidebar - 28 && $0.height == 23
    }) else { throw fault("未找到左栏搜索标签") }
    mouse(.leftMouseDown, at: NSPoint(x: firstTag.maxX - 13, y: firstTag.midY))
    expect(!view.accessibilityLabel()!.contains("文件名 jpg") && view.list.count == 1 &&
           view.accessibilityLabel()!.contains("排除 文件名 A.jpg"), "逐项移除左栏标签不提交")
    print("PASS · 搜索窗拖动、星级切换、整组提交与撤销草稿")
    view.keyDown(with: key(53, "\u{1b}"))
    waitForPhotos(view)
    expect(view.current?.id == original && !view.grid && view.zoom && view.offset == NSPoint(x: 13, y: -17) &&
           view.query.isEmpty && view.accessibilityLabel()!.contains(left.path), "Esc 回到搜索前目录、照片、视图和缩放")
    expect(view.accessibilityLabel()!.contains("已勾选 1"), "Esc 恢复原有勾选")
    paint()
    mouse(.leftMouseDown, at: checkPhoto)
    expect(!view.accessibilityLabel()!.contains("已勾选 1"), "恢复的勾选仍指向原来的照片")
    print("PASS · Esc 恢复原目录、照片、缩放、平移及勾选")
    view.search()
    view.searchField.stringValue = "C.jpg"
    window.firstResponder?.interpretKeyEvents([enter])
    expect(view.current?.id == c.id && view.list.count == 1, "单个关键词提交后看到其他目录的命中")
    view.search()
    view.searchField.stringValue = "未提交"
    view.searchSession!.discard()
    view.search()
    expect(view.searchField.stringValue == "C.jpg" && view.current?.id == c.id, "撤销关键词后可在原输入框继续编辑")
    view.keyDown(with: key(53, "\u{1b}"))
    view.applySearch(PhotoSearch(include: [.filename("B")]))
    view.search()
    view.searchField.stringValue = "未提交"
    click(left)
    expect(view.list.map(\.id) == [b.id] && view.accessibilityLabel()?.contains(left.path + " · 命中 1") == true,
           "切换目录只限定已提交条件的命中，输入草稿不生效")
    click(right)
    expect(view.list.map(\.id) == [copy.id], "跨目录搜索可查看同一照片另一份匹配的副本")
    click(nil)
    expect(view.list.count == 1 && view.searchField.stringValue == "未提交", "根部仅恢复已提交结果，草稿仍可用")
    view.applySearch(PhotoSearch(include: [.filename("副本")]))
    click(left)
    expect(view.list.isEmpty, "同一身份的其他路径不能代替实际匹配路径")
    click(nil)
    expect(view.list.map(\.id) == [copy.id], "切回全部不丢其他目录的命中")
    click(night)
    view.applySearch(PhotoSearch(include: [.filename("C.jpg")]))
    expect(view.list.map(\.id) == [c.id] && view.accessibilityLabel()?.contains("文件夹 · 全部 · 命中 1") == true,
           "提交下一次搜索恢复根部，无须手动清除目录范围")
    print("PASS · 在已提交结果中切换范围，保留搜索草稿和匹配的副本")

    let nas = parent.appendingPathComponent("离线目录")
    let shared = try SharedLibrary(db.url)
    _ = try shared.receive(TreeDevice(digest: b.evidence!.digest), root: nas.path)
    view = Browser(try Ratings(db.url))
    view.root = nas.path
    window.contentView = view
    view.load(checkShared: false)
    waitForPhotos(view)
    view.loadMac(catalog: nil, roots: [root])
    waitForPhotos(view)
    click(nil)
    expect(view.list.count == 3 && view.offlineCount == 0, "配对图库优先展示可读本地副本，跨端去重")
    click(nas.appendingPathComponent("1999-11-10"))
    expect(view.current?.capture?.day == "2026-01-01" && view.offlineCount == 1 && view.list.count == 1,
           "真实路径与相机日期独立，离线副本可浏览")
    // Only the designated receiving directory shares the paired outline.
    let previousTarget = view.target
    view.target = root
    view.recount()
    click(nil)
    let outline = view.folderTree.rows(folded: [])
    expect(!outline.contains { $0.path == nas.path || $0.path == root.path } &&
           outline.filter { $0.title == "夜场" }.count == 2,
           "同一张的两个本机副本都跟随归档目录，其他照片保留自己的子目录")
    click(nas.appendingPathComponent("1999-11-10/夜场"))
    expect(view.list.count == 1 && view.offlineCount == 0 && view.current?.folder.hasPrefix(root.path) == true &&
           view.folderTree.label("1999-11-10/夜场") == "1 / 1", "归档子目录去重并优先使用可读本机原片")
    view.applySearch(PhotoSearch(include: [.filename("副本")]))
    waitForPhotos(view)
    click(nas.appendingPathComponent("1999-11-10"))
    expect(view.list.map(\.id) == [copy.id] && view.folderMatches?.counts["1999-11-10"] == 1,
           "搜索按合并后的目录投影，名称匹配仍指向真实副本")
    view.target = previousTarget
    view.recount()
    print("PASS · 配对归档与接收目录共用一棵树，改名后副本、评分和搜索仍合并")
    view.applySearch(PhotoSearch(include: [.path("1999-11-10"), .day("2026-01-01", "2026-01-01")]))
    waitForPhotos(view)
    let coverage = view.accessibilityLabel() ?? ""
    expect(coverage.contains("命中 1 · 原片可用 0 · 可迁移 0") && coverage.contains("1 / 7") && coverage.contains("14%"),
           "离线相册命中、原片可用和迁移资格独立统计，显示已同步的覆盖率")
    view.applySearch(PhotoSearch(include: [.filename("不存在")]))
    click(nil)
    let summary = view.accessibilityLabel() ?? ""
    expect(summary.contains("暂无匹配结果 · 索引未完成") && summary.contains("1 / 7") && !summary.contains("命中 0"),
           "未同步完整时说明范围，不把未知内容计为零命中")
    print("PASS · 配对图库跨端去重，错误日期目录按路径单选，索引覆盖与原片离线分别提示")

    let location = "1999-11-10/夜场/"
    let aKey = a.evidence!.digest, bKey = b.evidence!.digest, cKey = c.evidence!.digest
    func group(_ name: String, _ digest: String) -> [String: Any] {
        ["location": location + name, "revision": 1,
         "files": [["path": location + name + ".jpg", "sha256": digest]], "capture": ["day": "2026-01-01"]]
    }
    let device = TreeDevice(digest: bKey, extra: [group("a", aKey), group("c", cKey)])
    _ = try shared.receive(device, root: nas.path)
    let index = try SemanticIndex(directory: db.directory)
    let state = MirrorState(service: device.serviceID, root: nas.path, profile: SemanticProfile.gemma560.remoteID,
                            policy: "tree", folders: [], cursor: "1", complete: true)
    func row(_ name: String, _ key: String, _ x: Float, _ y: Float) -> MirrorPage.Row {
        var bytes = [x, y].withUnsafeBytes { Data($0) }
        bytes.append(Data(count: SemanticProfile.gemma560.byteCount - bytes.count))
        return .init(location: location + name, frame: key, vector: bytes)
    }
    let rows = [row("a", aKey, -1, 0), row("b", bKey, 1, 0), row("c", cKey, 0, 1)]
    try index.apply(MirrorPage(token: "tree", profile: state.profile, reset: true, complete: true, cursor: "1", rows: rows),
                    state: state, replacing: nil,
                    allowed: Dictionary(uniqueKeysWithValues: rows.map { (nas.path + "/" + $0.location, $0.frame!) }))
    func reopen() throws {
        view = Browser(try Ratings(db.url))
        view.root = nas.path
        window.contentView = view
        view.load(checkShared: false)
        waitForPhotos(view)
    }
    try reopen()
    view.applySearch(PhotoSearch(include: [.filename("B.jpg")]))
    waitForPhotos(view)
    view.search()
    guard let session = view.searchSession else { throw fault("无法打开以图搜图") }
    session.clear()
    session.useCurrent()
    session.order = .filenameAscending
    session.draft.rows = [SearchDraft.Row(.filename("B.jpg"), excluded: true)]
    session.parse(applyNow: true)
    waitForPhotos(view)
    expect(view.list.map(\.stem) == ["c", "a"], "排除最相似的参考图后再按相似度排序，不受文件名顺序影响")
    view.showSavedViews()
    guard let album = view.albums, var candidate = album.current else { throw fault("无法保存参考图智能相册") }
    candidate.name = "同场参考"
    candidate.photo = nil
    try album.store(candidate, sharePoseTerms: false)
    waitForPhotos(view)
    try reopen()
    view.showSavedViews()
    guard let saved = view.albums?.saved.first(where: { $0.name == "同场参考" }) else { throw fault("无法重开参考图相册") }
    view.albums?.choose(saved)
    waitForPhotos(view)
    expect(view.list.map(\.stem) == ["c", "a"], "离线重开相册仍按图库参考图的相似度排列")
    print("PASS · 配对图库离线以图搜图严格筛选，重开智能相册恢复相似度排序")

    view.loadMac(catalog: nil, roots: [root])
    waitForPhotos(view)
    view.applySearch(PhotoSearch(include: [.stars(4, nil)]), semantic: .reference(id: nas.path + "/" + location + "b", frame: bKey))
    waitForPhotos(view)
    expect(view.list.count == 1 && view.current?.folder.hasPrefix(root.path) == true && view.offlineCount == 0,
           "共享画面已有语义索引时，断开来源也能从符合条件的本地副本打开原片")
    view.sharedSourceConnected()
    view.checkedPhotos = [view.current!.cacheID]
    view.zoom = true
    view.offset = NSPoint(x: 3, y: 4)
    view.sourceUnavailable("模拟断开")
    waitForPhotos(view)
    expect(view.zoom && view.offset == NSPoint(x: 3, y: 4) && view.checkedPhotos == [view.current!.cacheID],
           "搜索中来源断开后，保留当前画面的缩放和勾选")
    view.applySearch(PhotoSearch(include: [.path("1999-11-10")]), semantic: .reference(id: nas.path + "/" + location + "b", frame: bKey))
    waitForPhotos(view)
    expect(view.list.count == 3 && view.offlineCount == 3, "不能换到不符合已提交路径的本机副本")
    print("PASS · 语义检索按画面切换离线副本且遵守严格范围")
}

private struct TreeDevice: LibraryDevice {
    let serviceID = "tree-fixture"
    let digest: String
    var extra: [[String: Any]] = []
    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        switch operation {
        case "protection.sync":
            return ["epoch": 1, "token": "tree", "folders": [], "history": [:], "cleared": 0, "deletions": []]
        case "protection.ack": return ["accepted": true]
        case "library.sync":
            let group: [String: Any] = ["location": "1999-11-10/夜场/b", "revision": 1,
                "files": [["path": "1999-11-10/夜场/B.jpg", "sha256": digest]], "capture": ["day": "2026-01-01"]]
            return ["online": true, "reset": true, "groups": [group] + extra, "count": 7, "complete": false,
                    "cursor": "1", "excluded": [], "aiExcluded": [], "invalidate": []]
        default: throw TestError("未预期的设备请求 " + operation)
        }
    }
}
