import Foundation

// Every invocation simulates a new Mac launch with the same disposable library.
@main
enum RoundTrip {
    static func wait(_ done: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(20)
        while !done() {
            guard Date() < deadline else { throw fault("等待超时") }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    static func main() {
        do { try run(CommandLine.arguments) }
        catch {
            print(error.localizedDescription)
            exit(1)
        }
    }

    static func run(_ args: [String]) throws {
        let phase = args[1], root = dir(args[2])
        guard root.path.hasPrefix("/var/folders/"), root.lastPathComponent.hasPrefix("luma57-test."),
              home.resolvingSymlinksInPath().path == root.path,
              support.resolvingSymlinksInPath().path.hasPrefix(root.path + "/")
        else { throw fault("测试目录未隔离") }
        let local = root.appendingPathComponent("Mac")
        let mounted = args.contains("--mounted-smb")
        let nas = try mounted ? mountedTarget(args, drill: "roundtrip") : root.appendingPathComponent("originals")
        let card = root.appendingPathComponent("Card/DCIM")
        let expected = root.appendingPathComponent("test/test.lrcat")
        let catalog = file(ProcessInfo.processInfo.environment["WEB_TEST_CATALOG"] ?? expected.path)
        guard catalog.path == expected.path || catalog.path == "/private" + expected.path,
              catalog.resolvingSymlinksInPath().path == expected.path
        else { throw fault("测试目录未隔离") }
        let volumes = TransferVolumes(identifyCard: { $0.path == card.deletingLastPathComponent().path ? "card" : nil },
                                      outsideCard: { _, path in path.path.hasPrefix(local.path) },
                                      writableNAS: { path in
            if mounted {
                var info = stat()
                guard try mountedTarget(args, drill: "roundtrip") == nas, try requireNAS(path).path == nas.path,
                      lstat(nas.appendingPathComponent("260105").path, &info) != 0, errno == ENOENT
                else { throw fault("需要空白 SMB 测试目标") }
            }
            return nas
        })
        func copy(_ job: TransferJob) throws {
            var job = job
            try job.execute(TransferMeter(StopFlag()) { _, _, _ in }, limit: 100000,
                            volumes: volumes, validate: { _ in }, accepted: { _, _ in })
            guard job.complete, job.proofs.count == 2 else { throw fault("复制核验失败 \(job.failures)") }
        }
        if phase == "import" {
            let rows = try scan(card.path, progress: { _ in }, cancelled: { false })
            let items = assemble(rows, root: card.path).map { BatchInput(photo: $0, rating: 0, catalogDate: "260105") }
            try copy(TransferJob(route: .card, source: card.path, destination: local.path, items: items, cardID: "card"))
            print("PASS · 存储卡导入并回读 2 组")
            return
        }
        let db = try Ratings(root.appendingPathComponent("library.sqlite"))
        let browser = Browser(db)
        browser.target = local
        browser.root = nas.path
        browser.onMac = true
        browser.transfers.jobs = TransferJob.history()
        browser.loadMac(catalog: catalog, roots: [local])
        try wait { !browser.macLoading }
        guard browser.mac.photos.map(\.stem) == ["A", "B"] else { throw fault("本机图库不完整") }
        let a = browser.mac.photos[0], b = browser.mac.photos[1]
        let photos = Set([db.identity(a), db.identity(b)])
        func pending(_ expected: Int) throws {
            let counts = try db.identities.ratingCounts(photos)
            guard counts.pending == expected, counts.missing.isEmpty else { throw fault("待提交异常 \(counts)") }
        }
        if phase == "offline" {
            browser.index = browser.list.firstIndex { $0.id == a.id }!
            browser.rate(3)
            guard db.value(a) == 3, db.unrated(b) else { throw fault("离线评分未保存") }
            let items = browser.mac.photos.map { BatchInput(photo: $0, rating: db.value($0), catalogDate: $0.date) }
            try copy(TransferJob(route: .backup, source: local.path, destination: nas.path,
                                 items: items, catalog: catalog))
            _ = try Lightroom.enqueue([ImportItem(shot: a, folder: dir(a.folder), rating: db.value(a))],
                                      catalog: catalog)
            print("PASS · 离线 3 星，已评分及未评分均已备份")
            return
        }
        let credential = root.appendingPathComponent("device")
        let device: MacDevice
        if phase == "pair" {
            guard db.value(a) == 3, db.unrated(b) else { throw fault("重启丢分") }
            device = try MacDevice.pair(host: "127.0.0.1", port: UInt16(args[3])!,
                                        code: readLine()!, name: "三端往返")
            try JSONEncoder().encode(device).write(to: credential, options: .withoutOverwriting)
        } else {
            device = try JSONDecoder().decode(MacDevice.self, from: Data(contentsOf: credential))
        }
        browser.sharedDevice = { device }
        func sync() throws {
            browser.syncShared(using: device, showReport: false)
            try wait { browser.scanning == nil && !browser.checkingProtection }
            guard !browser.notice.contains("同步中断"), browser.sharedCheckpoint?.ratingsReconciled == true,
                  browser.library.count == 2,
                  browser.sharedReport.unknown.isEmpty, browser.transferReview().downloads.isEmpty
            else { throw fault("共享图库对账失败 " + browser.notice) }
            try pending(0)
        }
        if phase == "manual" {
            browser.load()
            try wait { browser.scanning == nil && !browser.checkingProtection }
            guard browser.sharedRatingMode == .manual, db.knownStars(a) == 3 else {
                throw fault("未启用后台同步时收到了 Web 评分")
            }
            try browser.configureSharedRatings(.automatic)
            browser.root = root.appendingPathComponent("other-source").path
            browser.pollProtection()
            try wait { !browser.checkingProtection }
            guard browser.sharedRatingMode == .manual, db.knownStars(a) == 3 else {
                throw fault("切换根目录后继承了原范围的评分同步")
            }
            browser.root = nas.path
            var replacement = try JSONSerialization.jsonObject(with: JSONEncoder().encode(device)) as! [String: Any]
            replacement["pin"] = String(repeating: "0", count: 64)
            let other = try JSONDecoder().decode(MacDevice.self, from: JSONSerialization.data(withJSONObject: replacement))
            browser.sharedDevice = { other }
            browser.pollProtection()
            try wait { !browser.checkingProtection }
            guard browser.sharedRatingStatus.contains("服务已更改"), db.knownStars(a) == 3 else {
                throw fault("未能区分相同地址的不同设备服务")
            }
            try db.saveView(SavedView(name: "等手动同步", search: PhotoSearch()))
            print("PASS · 未选择自动同步时保持手动，本机仍为 3 星")
            return
        }
        if phase == "off" {
            browser.load()
            let inflight = root.appendingPathComponent("inflight")
            try wait { fm.fileExists(atPath: inflight.path) }
            try db.mark(a, "favorite", true)
            browser.pollProtection()
            try browser.configureSharedRatings(.off)
            try fm.removeItem(at: inflight)
            try wait { !browser.checkingProtection }
            guard db.collections(a) == ["favorite"] else { throw fault("关闭后合并了迟到的 Web 标签") }
            try pending(1)
            browser.syncShared(using: device, showReport: false)
            try wait { browser.scanning == nil && !browser.checkingProtection }
            guard browser.sharedRatingMode == .off, browser.sharedCheckpoint?.ratingsReconciled != true,
                  db.collections(a).contains("favorite") else { throw fault("关闭共享评分后状态异常") }
            try pending(1)
            print("PASS · 关闭后手动更新图库保留本机收藏，待提交 1 条")
            return
        }
        if phase == "resume" {
            browser.load()
            try wait { browser.scanning == nil && !browser.checkingProtection }
            guard browser.sharedRatingMode == .off else { throw fault("重启丢失关闭设置") }
            try browser.configureSharedRatings(.automatic)
            try sync()
            guard db.collections(a) == ["favorite", "tag:Web"] else { throw fault("重连未合并双方修改") }
            try db.mark(a, "tag:同步", true)
            try db.mark(b, "favorite", true)
            try pending(2)
            return
        }
        if phase == "protect" || phase == "revoked" {
            browser.load()
            try wait { browser.scanning == nil && browser.sharedSync == nil && !browser.checkingProtection }
            guard browser.library.map(\.stem) == ["A"], db.collections(b).contains("favorite"),
                  browser.aiExclusion(browser.library[0].folder) != nil else { throw fault("删除或 AI 排除未生效") }
            if phase == "protect" {
                try pending(1)
                try db.mark(a, "tag:撤销后", true)
                print("PASS · 先应用删除与 AI 排除，保留离线收藏，其余标签已送达")
            } else {
                try pending(2)
                guard browser.sharedRatingStatus.contains("撤销") else { throw fault("未显示授权撤销状态") }
                print("PASS · 设备授权已撤销，保留两条本机编辑")
            }
            return
        }
        if phase == "stopped" || phase == "conflict" {
            browser.load()
            try wait { browser.scanning == nil && !browser.checkingProtection }
            let choices = browser.transferReview().releases
            guard choices.map({ $0.shot.id }) == [b.id], db.unrated(a), db.unrated(b) else {
                throw fault("仅未评分备份应可核对释放")
            }
            // Confirm the cached selection while only the files are reachable,
            // then again with a newer remote rating before the first reconciliation.
            var result: Result<Int, Error>?
            DispatchQueue.global().async {
                let attempt = Result { try browser.release(choices, device: device, catalog: catalog) }
                DispatchQueue.main.async { result = attempt }
            }
            try wait { result != nil }
            guard case let .failure(reason) = result else { throw fault("误释放本机原片") }
            if phase == "stopped" {
                guard reason.localizedDescription.contains("服务不可用") else { throw reason }
                browser.index = browser.list.firstIndex { $0.id == b.id }!
                browser.rate(0)
                browser.pollProtection()
                try wait { !browser.checkingProtection }
                guard browser.sharedRatingStatus.contains("服务不可用"),
                      browser.sharedRatingSummary.contains("待提交 1 条") else {
                    throw fault("离线待提交状态缺失")
                }
                browser.syncShared(using: device, showReport: false)
                try wait { browser.scanning == nil }
                guard browser.notice.contains("同步中断") else { throw fault("未提示设备中断") }
                try pending(1)
                try browser.configureSharedRatings(.manual)
                print("PASS · 仅文件可达，禁止释放，离线清分待提交 1 条")
                return
            }
            guard reason.localizedDescription.contains("先同步") else { throw reason }
            try pending(1)
            try browser.configureSharedRatings(.automatic)
            browser.pollProtection()
            let inflight = root.appendingPathComponent("inflight")
            try wait { fm.fileExists(atPath: inflight.path) }
            browser.index = browser.list.firstIndex { $0.id == b.id }!
            browser.rate(1)
            browser.rate(0)
            browser.setFilter(.ratingConflict)
            try fm.removeItem(at: inflight)
            try wait { !browser.checkingProtection }
            try pending(0)
            guard browser.list.map(\.id) == [b.id], browser.macEligibleCount == 1,
                  browser.combined.eligible == 1, browser.sharedRatingStatus.contains("冲突 1"),
                  browser.sharedRatingSummary.contains("待提交 0 条") else { throw fault("并发评分冲突未在当前筛选中显示") }
            guard db.conflict(b) == ["Mac": 0, "Web": 5], browser.transferReview().releases.isEmpty,
                  db.unrated(a), try db.history(a).count == 3 else { throw fault("并发评分未保护") }
            print("PASS · 服务恢复，保留 Mac 清分和 Web 5 星，冲突未释放")
            return
        }
        if phase == "reconnect" {
            let index = try SharedLibrary(db.url).checkpoint()
            browser.setFilter(.four)
            browser.load()
            try wait { browser.scanning == nil && !browser.checkingProtection }
            let updated = try SharedLibrary(db.url).checkpoint()
            guard updated?.cursor == index?.cursor, updated?.lastSync == index?.lastSync else {
                throw fault("后台评分不应刷新图库索引")
            }
            guard browser.list.map(\.id) == [a.id] else { throw fault("Web 4 星未进入 Mac 当前筛选") }
            guard browser.sharedRatingStatus.contains("已核对") else { throw fault("后台同步结果缺失") }
            if ProcessInfo.processInfo.environment["WEB_TEST_BROWSER"] == "pwa" {
                guard db.collections(b).contains("tag:断网") else { throw fault("Web 离线标签未收到") }
            }
        } else { try sync() }
        let history = try db.history(a)
        if phase == "pair" {
            guard history.map({ $0.after.stars }) == [3] else { throw fault("首次合并异常") }
            let review = try browser.catalogReview()
            guard review.rows.filter({ $0.status == .equal }).count == 1 else { throw fault("主照片未匹配") }
            try browser.acceptCatalog(review)
            print("PASS · Mac 直连同步 2 组，待提交 0 条")
            return
        }
        guard db.knownStars(a) == 4, history.map({ $0.after.stars }) == [3, 4] else {
            throw fault("Web 评分未同步或重复")
        }
        let store = TestPreferences()
        Lightroom.selectCatalog(catalog, store: store)
        let bridge = CatalogSync(store: store, folder: Lightroom.folder, timeout: phase == "reconnect" ? 1 : 5)
        try bridge.configure(.automatic, browser)
        func reconcile() throws {
            bridge.run(browser)
            try wait { !bridge.running }
        }
        try reconcile()
        let queue = CatalogQueuePanel(bridge, browser)
        queue.refresh()
        try wait { !queue.loading }
        guard queue.message.isEmpty, queue.checked != nil else { throw fault("主照片评分清单不可用 " + queue.message) }
        if phase == "reconnect" {
            guard bridge.status.contains("待同步 1"), db.catalogStars[a.id] == 3,
                  queue.total == 1, let row = queue.rows.first, row.path == a.path(a.main),
                  row.bridge == .timeout, row.common == 3, row.local?.stars == 4, row.lightroom == 3,
                  try db.history(a) == history else { throw fault("插件停止时没有展示待同步的主照片及两端评分") }
            print("PASS · Web → Mac 4 星，插件停止，A.JPG 待同步，上次共同 3 星，目录 3 星")
            return
        }
        guard queue.total == 0, bridge.status.contains("待同步 0") else { throw fault(bridge.status) }
        if phase == "recover" {
            guard db.catalogStars[a.id] == 4, try db.history(a) == history else { throw fault("插件回读异常") }
            print("PASS · 主照片 4 星，无重复评分")
            return
        }
        try pending(1)
        guard browser.sharedRatingStatus.contains("待提交") else { throw fault("LrC 新评分未提示待提交") }
        try wait { !browser.checkingProtection && browser.sharedRatingStatus.contains("已核对") }
        try pending(0)
        try reconcile()
        browser.pollProtection()
        try wait { !browser.checkingProtection }
        try pending(0)
        let edits = try db.history(a)
        guard db.knownStars(a) == 0, db.catalogStars[a.id] == 0, edits.map({ $0.after.stars }) == [3, 4, 0],
              edits.last?.source.hasPrefix("LrC") == true else { throw fault("清分或回声异常") }
        print("PASS · LrC 主照片清分，待提交 1 → 0，无重复评分")
    }
}
