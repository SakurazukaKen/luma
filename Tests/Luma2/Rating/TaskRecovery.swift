import AppKit
import SwiftUI

func checkTaskRecovery(_ base: URL) throws {
    let src = base.appendingPathComponent("input"), nas = base.appendingPathComponent("nas")
    for folder in [src, nas] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let names = ["A.ARW","A.JPG","B.JPG","C.JPG"]
    for name in names { try Data(name.utf8).write(to: src.appendingPathComponent(name)) }
    let jpg = src.appendingPathComponent("A.JPG")
    let old = Date(timeIntervalSince1970: 1_700_000_000)
    try fm.setAttributes([.modificationDate: old], ofItemAtPath: jpg.path)
    let shots = assemble([[""] + names], root: src.path)
    let view = try Browser(Ratings(base.appendingPathComponent("recovery.sqlite")))
    let photo = shots[0], listing = photo.browsed(nil)
    let verified = photo.identified(nil, checkGroup: true)
    try view.db.index([verified], receipts: [:])
    let prior = RatingSnapshot(view.db)
    try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: jpg.path)
    let now = photo.browsed(nil)
    expect(now.browseID != listing.browseID && now.browseVersion?.jpeg?.stamp == listing.browseVersion?.jpeg?.stamp,
           "只改 ctime 的测试条件")
    let validation = FrameValidation(), access = AnalysisAccess(folders: [])
    for _ in 0..<10 { try validation.check(verified, access: access) }
    expect(validation.bytesRead == Int64("A.JPG".utf8.count), "10 次核对只读一次属性变化的 JPG")
    let accepted = (try? listing.identifiedForAction(previous: prior))?.frameVersion == verified.frameVersion
    view.mac.photos = [verified]
    let scope = SharedAnalysisScope(view)
    view.macGeneration = UUID()
    let refreshed = scope.matches(view, root: view.root)
    view.mac.photos = []
    view.macGeneration = UUID()
    expect(!scope.matches(view, root: view.root), "不能沿用已撤下的本机组")
    var task = TransferJob(route: .backup, source: src.path, destination: nas.path,
                           items: shots.map { BatchInput(photo: $0, rating: 0, catalogDate: "2025-04-01") })
    var published = [String]()
    do {
        try task.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 4096, records: base,
                         volumes: TransferVolumes(writableNAS: { dir($0) }), beforePublish: { item, _ in
            if item.photo.stem == "A" { try Data("new content".utf8).write(to: src.appendingPathComponent("B.JPG")) }
        }, validate: { _ in }, accepted: { item, _ in published.append(item.photo.stem) })
    } catch { print("任务中断", error.localizedDescription) }
    print("属性漂移复核", accepted, "无关刷新", refreshed, "完成组", published)
    expect(accepted && refreshed && task.finished && published == ["A","C"] &&
           task.failures.count == 1 && task.proofs[shots[1].id] == nil, "元数据误报、无关刷新或单组阻塞")
    let marker = nas.appendingPathComponent("2025/2025-04-01/" + TransferReceipt.name("B"))
    expect(try TransferReceipt.read(marker)?.complete == false, "来源改变时未核验组保持隐藏")
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: jpg.path)
    let original = try FileStamp.read(jpg)
    try Data("x.JPG".utf8).write(to: jpg)
    try fm.setAttributes([.modificationDate: old], ofItemAtPath: jpg.path)
    expect(try FileStamp.read(jpg) == original, "同大小、同 mtime 测试条件")
    expect((try? listing.identifiedForAction(previous: prior)) == nil, "同大小改写不得放行")
    expect((try? validation.check(verified, access: access)) == nil, "同大小改写不能沿用刚才的验证结果")
    let m = view.transfers
    let flag = StopFlag()
    let reservation = ArchiveReservation([.init(shot: verified, retained: verified, job: nil,
        group: [], version: [], cursor: nil, catalog: nil, catalogGroup: nil)], flag: flag)
    m.archiveSlot = reservation
    m.archiving = true
    m.busy = true
    view.copying = flag
    reservation.park(view)
    let conflict = TransferJob(route: .card, source: src.path, destination: nas.path, items: [task.items[0]])
    var other = conflict
    other.items = [task.items[2]]
    m.waiting = [task, conflict, other]
    expect(view.nextRunnableTransfer() == 2, "归档等待只让出给不冲突的本地导入")
    m.active = other.id
    let resumed = DispatchSemaphore(value: 0)
    reservation.requestSlot(view, signal: resumed)
    expect(resumed.wait(timeout: .now()) == .timedOut, "不能抢占正在写入的任务")
    m.active = nil
    reservation.returnSlot(view)
    expect(resumed.wait(timeout: .now()) == .success && view.nextRunnableTransfer() == nil, "归档收回执行权")
    m.waiting = []
    m.archiveSlot = nil
    m.archiving = false
    m.busy = false
    view.copying = nil
    view.singlePhoto = true
    m.show()
    let page = view.workspace?.tool as? TaskWorkspace
    expect(page?.category == .files && page?.transferTab == .history && m.window == nil, "传输历史必须嵌在统一任务页")
    page?.showTransfers()
    expect(page?.transferTab == .queues && view.workspace?.tool === page, "切换队列复用任务页")
    guard let page, let host = view.workspace?.content else { throw fault("缺少任务页") }
    try checkBinGallery(base, m, page, host)
    view.closeWorkspace()
    print("PASS · 断线让出串行队列，重连后等当前写入完成，文件任务统一入口")
    print("PASS · 仅属性变化时核对原摘要，无关刷新不中断，中间组失败后两侧各发布一次")
}

private func checkBinGallery(_ base: URL, _ manager: Manager, _ page: TaskWorkspace, _ host: NSView) throws {
    let folder = base.appendingPathComponent("bin-fixtures")
    let records = base.appendingPathComponent("records")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let context = CGContext(data: nil, width: 48, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let data = compressPreview(context.makeImage()!, 0.8)!
    var entries = [BinEntry]()
    for name in ["one", "two", "three"] {
        let url = folder.appendingPathComponent(name + ".JPG")
        try data.write(to: url)
        let member = try BinMember(original: url, stamp: FileStamp.read(url), digest: streamHash(url))
        let entry = BinEntry(members: [member], retained: [])
        try entry.store(in: records)
        try Data("same name, different bytes".utf8).write(to: url)
        entries.append(entry)
    }
    let first = entries[0], second = entries[1], last = entries[2]
    expect(BinReader.preview(first, limit: 48)?.width == 48 &&
           BinReader.preview(second, limit: 12)?.width == 12, "缩略图、大图必须来自回收位置")
    expect((try? first.restore(in: records)) == nil, "不能覆盖原位置的同名照片")
    let plan = base.appendingPathComponent("plan.json")
    try PendingCleanup.record([first, second], in: entries, at: plan)
    let remaining = try PendingCleanup.remaining(in: [second, last], at: plan)
    expect(remaining.count == 1 && remaining[0].total == 2 && remaining[0].targets(entries).map(\.id) == [second.id],
           "中断后只恢复原清理范围中仍在回收站的组")
    try PendingCleanup.record([second], in: [second, last], at: plan)
    expect(try PendingCleanup.remaining(in: [last], at: plan).isEmpty, "完成后不重复清理，也不勾选新照片")
    let state = page.bin
    state.choose(first.id, in: entries)
    state.choose(second.id, in: entries, modifiers: .shift)
    expect(state.targets(entries).map(\.id) == [first.id, second.id], "连续选择只处理选中范围")
    state.large = true
    state.step(1, in: entries)
    expect(state.targets(entries).map(\.id) == [last.id], "大图只处理当前组")
    state.large = false
    state.selectAll([first, second])
    state.reconcile(entries.map(\.id))
    expect(state.targets(entries).count == 2, "新回收照片不能自动加入清理范围")
    state.large = true
    state.reconcile([first.id, second.id])
    expect(!state.large && state.focus != last.id, "清理当前组后回到网格")
    manager.trash = entries
    host.frame = R(x: 0, y: 0, width: 1010, height: 586)
    for tab in TransferTab.allCases {
        page.transferTab = tab
        host.layoutSubtreeIfNeeded()
        expect(page.showingBin == (tab == .bin), "任务页导航与快捷键路由一致")
    }
    let gallery = NSHostingView(rootView: BinGallery(model: manager, selection: state).environment(\.colorScheme, .dark))
    let window = NSWindow(contentRect: host.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = gallery
    gallery.layoutSubtreeIfNeeded()
    manager.status = "清理回收站 · 处理结束"
    manager.details = "已清理 3 组照片"
    manager.trash = []
    for (width, height) in [(800, 510), (1518, 1030)] {
        window.setContentSize(NSSize(width: width, height: height))
        gallery.layoutSubtreeIfNeeded()
        guard let image = gallery.bitmapImageRepForCachingDisplay(in: gallery.bounds) else {
            throw fault("回收站未生成布局")
        }
        gallery.cacheDisplay(in: gallery.bounds, to: image)
        // Sample in points, allowing for Retina displays and font differences.
        func hasContent(_ xs: Range<Int>, _ ys: Range<Int>) -> Bool {
            for y in ys {
                for x in stride(from: xs.lowerBound, to: xs.upperBound, by: 3) {
                    let color = image.colorAt(x: x * image.pixelsWide / width, y: y * image.pixelsHigh / height)
                    if let rgb = color?.usingColorSpace(.sRGB), rgb.greenComponent > 0.48 { return true }
                }
            }
            return false
        }
        expect(hasContent(15..<100, 12..<60), "空回收站标题固定在左上角")
        expect(hasContent((width/2-40)..<(width/2+40), (height/2-45)..<(height/2+90)), "空状态在内容区居中")
        expect(!hasContent(15..<185, 100..<(height-10)), "空回收站左侧不残留工具栏和选片提示")
    }
    let archived = BinEntry(members: first.members, retained: first.members)
    expect(!archived.title.contains("仅 Mac") && archived.title.contains("归档时已核验 NAS"), "明确回收的是 Mac 副本")
    print("PASS · 回收站按组浏览、独立选择、隔离同名文件，新增组不扩大操作范围")
}
