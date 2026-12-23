import AppKit

// One isolated Mac process per phase. No Lightroom discovery or application launch.
@main
enum LocalRoundTrip {
    static func main() {
        do { try run() }
        catch {
            print(error.localizedDescription)
            exit(1)
        }
    }

    static func wait(_ finished: () -> Bool) throws {
        let end = Date().addingTimeInterval(20)
        while !finished() {
            guard Date() < end else { throw fault("等待主照片对账超时") }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    static func run() throws {
        let args = CommandLine.arguments
        let root = home.resolvingSymlinksInPath()
        let expected = root.appendingPathComponent("test/test.lrcat")
        var info = stat()
        guard args.count == 4, args[3] == applicationFolder, bridgeName == applicationFolder + "Bridge",
              root.path.range(of: #"^/tmp/luma38-test\.[a-z0-9_]{8}$"#, options: .regularExpression) != nil,
              dir(fm.currentDirectoryPath).resolvingSymlinksInPath() == root,
              lstat(root.path, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              support.resolvingSymlinksInPath().path == root.path + "/Library/Application Support/" + applicationFolder,
              Lightroom.folder.resolvingSymlinksInPath().path == support.path + "/Bridge",
              fm.temporaryDirectory.resolvingSymlinksInPath().path == root.path + "/tmp",
              args[2] == expected.path || args[2] == "/private" + expected.path
        else { throw fault("需要独立的测试主目录") }

        let local = root.appendingPathComponent("Mac")
        let original = local.appendingPathComponent("2026/2026-01-05/A.JPG")
        let phase = args[1]
        if phase == "fixture" {
            guard lstat(local.path, &info) != 0, errno == ENOENT else { throw fault("需要全新的合成原片目录") }
            try fm.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
            let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 640, pixelsHigh: 480,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            image.bitmapData!.initialize(repeating: 140, count: image.bytesPerPlane)
            try image.representation(using: .jpeg, properties: [:])!.write(to: original, options: .withoutOverwriting)
            return
        }
        let catalog = file(args[2])
        let library = root.appendingPathComponent("library.sqlite")
        guard catalog.resolvingSymlinksInPath().path == expected.path,
              original.resolvingSymlinksInPath().path == original.path else { throw fault("测试路径已更改") }
        for path in [original.path] + [catalog, library].flatMap({ db in
            ["", "-wal", "-shm", "-journal"].map { db.path + $0 }
        }) {
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT, path != original.path, path != catalog.path,
                   phase == "import" || path != library.path { continue }
                throw fault("无法核实临时数据库或原片")
            }
            if phase == "import", path.hasPrefix(library.path) { throw fault("本机评分库必须从空白开始") }
            guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
            else { throw fault("临时数据库或原片链接异常") }
        }
        // loadMac also scans folders listed by a catalog. Refuse every unrelated folder first.
        let rows = try LocalIndex.catalogInfo(catalog)
        let key = original.deletingLastPathComponent().path + "/a"
        guard phase == "import" ? rows.isEmpty : (rows.count == 1 && rows[key]?.originals.map(\.name) == ["A.JPG"])
        else { throw fault("测试目录主照片范围不符") }
        let db = try Ratings(library)
        let browser = Browser(db)
        browser.sharedDevice = { nil }
        browser.target = local
        #if LUMA2
        prefs.set(local.path, forKey: "target")
        #endif
        browser.loadMac(catalog: catalog, roots: [local])
        try wait { !browser.macLoading }
        guard browser.mac.catalog == catalog, browser.mac.photos.count == 1,
              let a = browser.mac.photos.first, a.path(a.main) == original.path else { throw fault("测试图库不符") }
        let store = TestPreferences()
        Lightroom.selectCatalog(catalog, store: store)
        let stopped = phase == "offline" || phase == "wrong"
        let sync = CatalogSync(store: store, folder: Lightroom.folder, timeout: stopped ? 1 : 8)
        func pending() throws -> [PendingRating] {
            let panel = CatalogQueuePanel(sync, browser)
            panel.refresh()
            try wait { !panel.loading }
            guard panel.message.isEmpty else { throw fault("清单不可用") }
            return panel.rows
        }
        func reconcile(manual: Bool = false) throws -> [PendingRating] {
            sync.run(browser, manual: manual)
            guard sync.running else { throw fault("没有开始对账") }
            try wait { !sync.running }
            guard sync.checked != nil else { throw fault("未执行对账") }
            return try pending()
        }
        if phase == "import" {
            try db.set(a, 3)
            #if LUMA2
            // As in the transfer action, identify the selected copy after the initial browse rating.
            guard a.needsIdentity, db.value(a) == 3 else { throw fault("未保存浏览评分") }
            var checked: [Shot]?
            browser.withIdentified([a]) { checked = $0 }
            try wait { checked != nil }
            guard let verified = checked?.first, verified.id == a.id, verified.evidence != nil,
                  verified.frameVersion != nil, try db.history(verified).map({ $0.after.stars }) == [3]
            else { throw fault("核验照片身份后评分历史有误") }
            let a = verified
            #endif
            try sync.configure(.automatic, browser)
            let queue = try reconcile()
            guard queue.count == 1, queue.first?.reason == .missing, db.knownStars(a) == 3
            else { throw fault("未导入时丢失待处理评分") }
            let request = [ImportItem(shot: a, folder: dir(a.folder), rating: db.value(a))]
            #if LUMA2
            let denied = Result { try Lightroom.enqueue(request, catalog: catalog) }
            guard case let .failure(reason) = denied, reason.localizedDescription.contains("指定"),
                  try fm.contentsOfDirectory(atPath: Lightroom.folder.path).allSatisfy({ !$0.hasSuffix(".job") })
            else { throw fault("未指定评分目录时必须拒绝投递") }
            Lightroom.selectCatalog(catalog)
            print("PASS · Luma 2 核验身份后保留一笔历史，未指定目录时拒绝投递")
            #endif
            _ = try Lightroom.enqueue(request, catalog: catalog)
            print("PASS · 未导入时保留 3 星，手动投递一张主照片")
            return
        }
        if stopped {
            let other = root.appendingPathComponent("unopened.lrcat")
            if phase == "offline" {
                let review = try browser.catalogReview()
                guard review.rows.count == 1, review.rows.first?.status == .equal, db.knownStars(a) == 3
                else { throw fault("主照片首次合并不一致") }
                try browser.acceptCatalog(review)
                try db.set(a, 4)
            } else {
                // Exercise a stale last-reported catalog without opening or probing another one.
                try Data(other.path.utf8).write(to: Lightroom.folder.appendingPathComponent("active"), options: .atomic)
            }
            try sync.configure(.automatic, browser)
            let queue = try reconcile()
            guard queue.count == 1, let row = queue.first, row.path == original.path,
                  row.common == 3, row.local?.stars == 4, row.lightroom == 3,
                  row.bridge == (phase == "offline" ? .timeout : .differentCatalog(other.path)),
                  try db.history(a).map({ $0.after.stars }) == [3, 4] else { throw fault("插件离线时对账异常") }
            print("PASS ·", phase == "offline" ? "插件暂停" : "模拟上报其他目录", "待同步 1，上一共同值 3，Luma 4，主照片 3")
            return
        }
        if phase == "off" {
            try sync.configure(.automatic, browser)
            try sync.configure(.off, browser)
            try db.set(a, 2)
            sync.run(browser)
            sync.run(browser, manual: true)
            guard !sync.running, sync.checked == nil, let row = try pending().first, row.reason == .send,
                  row.common == 0, row.local?.stars == 2, row.lightroom == 0 else { throw fault("关闭后仍在写入") }
            print("PASS · 关闭后自动与手动同步均不写入，Luma 保留 2 星")
            return
        }
        if phase == "recover" || phase == "resume" {
            let common = phase == "recover" ? 3 : 0
            let wanted = phase == "recover" ? 4 : 2
            let queue = try pending()
            let history = try db.history(a)
            guard queue.count == 1, let row = queue.first, row.common == common,
                  row.local?.stars == wanted, row.lightroom == common,
                  history.map({ $0.after.stars }) == (phase == "recover" ? [3, 4] : [3, 4, 0, 2])
            else { throw fault("重开丢失待同步评分") }
            try sync.configure(.automatic, browser)
            guard try reconcile().isEmpty, try reconcile().isEmpty, db.catalogStars[a.id] == wanted,
                  db.knownStars(a) == wanted, try db.history(a) == history else { throw fault("自动对账异常或有回声") }
            print("PASS · 冷重开后自动写入 \(wanted) 星，重复对账无新增历史")
            return
        }
        if phase == "manual" {
            try sync.configure(.manual, browser)
            try db.set(a, 0)
            sync.run(browser)
            guard !sync.running, sync.checked == nil, let row = try pending().first, row.reason == .clear,
                  row.common == 4, row.local?.stars == 0, row.lightroom == 4 else { throw fault("手动模式提前写入") }
            let history = try db.history(a)
            guard history.map({ $0.after.stars }) == [3, 4, 0], try reconcile(manual: true).isEmpty,
                  try reconcile(manual: true).isEmpty, db.catalogStars[a.id] == 0,
                  db.knownStars(a) == 0, try db.history(a) == history else { throw fault("手动清分异常或有回声") }
            print("PASS · 手动模式等到确认才清分，主照片 0 星，重复对账无新增历史")
            return
        }
        if phase == "receive" {
            try sync.configure(.off, browser)
            sync.run(browser, manual: true)
            guard !sync.running, sync.checked == nil, let row = try pending().first, row.reason == .readback,
                  row.common == 2, row.local?.stars == 2, row.lightroom == 0, db.knownStars(a) == 2
            else { throw fault("关闭后接收了目录清分") }
            try sync.configure(.automatic, browser)
            guard try reconcile().isEmpty, db.knownStars(a) == 0, db.catalogStars[a.id] == 0
            else { throw fault("没有收到目录清分") }
            let history = try db.history(a)
            guard history.map({ $0.after.stars }) == [3, 4, 0, 2, 0], history.last?.source.hasPrefix("LrC") == true,
                  try reconcile().isEmpty, try db.history(a) == history else { throw fault("目录清分重复") }
            print("PASS · 恢复后收到主照片清分，历史仅 3 → 4 → 0 → 2 → 0，无回声")
            return
        }
        throw fault("未知阶段")
    }
}
