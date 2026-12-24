import AppKit
import SQLite3
import WebKit

#if !LUMA_TESTING
#error("Use the test script to build with isolated preferences and credentials")
#endif

let env = ProcessInfo.processInfo.environment
guard let path = env["CFFIXED_USER_HOME"], env["HOME"] == path, path.hasPrefix("/var/folders/"),
      env["TMPDIR"] == dir(path).deletingLastPathComponent().appendingPathComponent("tmp").path + "/",
      [support, cacheBase, defaultTarget].allSatisfy({ url in
          url.path.hasPrefix(path + "/") || url.path.hasPrefix("/private" + path + "/")
      })
else { exit(2) }
NSApplication.shared.setActivationPolicy(.prohibited)

func expect(_ result: Bool, _ message: String) {
    guard result else { print("FAIL · " + message); exit(1) }
}

let folder = dir(env["TMPDIR"]!).appendingPathComponent("260101")
try fm.createDirectory(at: folder, withIntermediateDirectories: true)
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 512, bitsPerSample: 8,
    samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let jpg = bitmap.representation(using: .jpeg, properties: [:])!
let original = folder.appendingPathComponent("A.JPG")
let reopening = CommandLine.arguments.last == "--reopen"
if !reopening { try jpg.write(to: original) }
let shot = try SourceFolder(root: folder.path, relative: "", flag: StopFlag()).photos[0]
let db = try Ratings(support.appendingPathComponent("ratings.sqlite"))
let browser = Browser(db)
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1010, height: 640),
                      styleMask: [.titled], backing: .buffered, defer: true)
window.contentView = browser
browser.list = [shot]
expect(shot.needsIdentity && shot.frameVersion == nil, "目录初次打开时只有浏览版本")

if reopening {
    browser.target = folder
    browser.mac.previousOnly = [shot.id]
    try checkReopenedPhoto(browser)
    exit(0)
}

// Paint the hidden window and deliver real toolbar clicks without yielding
// the main queue between them. The worker cannot finish before the stop.
func clickPhotoPose() {
    browser.layoutSubtreeIfNeeded()
    let area = browser.bounds
    let image = browser.bitmapImageRepForCachingDisplay(in: area)!
    browser.cacheDisplay(in: area, to: image)
    let point = NSPoint(x: area.maxX - 70, y: 27)
    expect(browser.hits.contains { $0.0.contains(point) }, "工具栏照片转白模按钮可点击")
    let owner = (browser as AnyObject) as? NSViewToolTipOwner
    let tip = owner?.view(browser, stringForToolTip: 0, point: point, userData: nil) ?? ""
    expect(browser.convertingPose ? tip == "停止" :
        tip.contains("⇧⌘P") && tip.contains("本机") && tip.contains("SAM 原生网格") && !tip.contains("识别方式"),
        "按钮提示直接使用本机 SAM，打开期间只提示停止")
    func event(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: browser.convert(point, to: nil), modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    browser.mouseDown(with: event(.leftMouseDown))
    browser.mouseUp(with: event(.leftMouseUp))
}
browser.notice = ""
browser.sharedSync = StopFlag()
clickPhotoPose()
expect(browser.convertingPose, "点击工具栏应立即启动转换，实际提示「\(browser.notice)」")
clickPhotoPose()
expect(!browser.convertingPose && !PoseWindow.shared.isPresenting, "再次点击同一位置应立即停止识别")
browser.sharedSync = nil
expect(browser.notice.isEmpty, "后台核对期间启动和停止不应提示重试")
print("PASS · 后台核对期间真实工具栏点击启动和停止照片转白模")

func wait(_ finished: () -> Bool) {
    let deadline = Date().addingTimeInterval(10)
    while !finished() && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    expect(finished(), "等待照片转白模超时")
}

browser.showPhotoPose(detect: { _ in [] })
expect(browser.convertingPose, "点击照片转白模应立即开始后台识别，实际提示「\(browser.notice)」")
wait { !browser.convertingPose }
expect(browser.notice.contains("未识别到人物") && browser.notice.contains("失败") && browser.notice.contains("SAM"),
       "空白照片须明确提示 SAM 失败，实际提示「\(browser.notice)」")
print("PASS · 无需刷新或标注即可直接进行照片转白模")

func person(_ image: CGImage) -> [PoseDetection] {
    expect(!Thread.isMainThread && image.width == 512, "后台识别当前照片原片")
    return [PoseDetection(joints: [
        "leftShoulder": PosePoint(x: 0.65, y: 0.3, confidence: 0.96),
        "rightShoulder": PosePoint(x: 0.35, y: 0.3, confidence: 0.93),
        "root": PosePoint(x: 0.5, y: 0.7, confidence: 0.9)
    ])]
}

var bridge: PosePhotoBridge?
// Exercise the read permission through the actual photo request. Quick
// conversion cannot export even while the photo is authorized for display.
let projectionPage = Bundle.main.url(forResource: "pose", withExtension: "html", subdirectory: "Pose")!
let config = WKWebViewConfiguration()
config.websiteDataStore = .nonPersistent()
let projectionView = WKWebView(frame: .zero, configuration: config)
projectionView.loadFileURL(projectionPage, allowingReadAccessTo: projectionPage.deletingLastPathComponent())
wait { projectionView.url != nil && !projectionView.isLoading }

func installProjection(_ onRevoked: @escaping () -> Void) {
    guard let bridge else { return expect(false, "未打开当前照片") }
    let controller = config.userContentController
    controller.removeAllScriptMessageHandlers()
    controller.addScriptMessageHandler(bridge, contentWorld: .page, name: bridge.handlerName)
    bridge.install(page: projectionPage, onRevoked: onRevoked)
}

func photoVisible() -> Bool {
    var visible: Bool?
    projectionView.callAsyncJavaScript("""
        const photo = await webkit.messageHandlers.posePhotoSAM.postMessage(-1);
        return photo.count === 1 && !!photo.jpeg;
        """, arguments: [:], in: nil, in: .page) { result in
            visible = (try? result.get() as? Bool) == true
        }
    wait { visible != nil }
    return visible == true
}

browser.showPhotoPose(detect: person, present: { bridge = $0 })
wait { !browser.convertingPose }
guard let firstBridge = bridge else { throw fault("未打开单图对照 " + browser.notice) }
do {
    let window = PoseWindow()
    guard let panel = window.makePanel(frame: browser.bounds, db: db, photo: firstBridge),
          let view = panel.contentView as? WKWebView else { throw fault("缺少隔离对照页面") }
    defer { panel.close() }
    wait { view.url != nil && !view.isLoading }
    var passed: Bool?
    view.callAsyncJavaScript("""
        const handlers = webkit.messageHandlers;
        return !!handlers.posePhotoSAM &&
            ['posePhoto','poseDemo','customPoses','poseLooks','poseHair','poseExport'].every(name => !handlers[name]) &&
            (await handlers.posePhotoSAM.postMessage(-1)).count === 1;
        """, arguments: [:], in: nil, in: .page) { result in
            passed = (try? result.get() as? Bool) == true
        }
    wait { passed != nil }
    expect(passed == true, "单图对照只开放 SAM 照片桥，不加载编辑、搭配或导出桥")
}
print("PASS · 单图窗口只注册 SAM 照片桥")

bridge = nil
browser.showPhotoPose(detect: person, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge?.handlerName == "posePhotoSAM", "能打开当前画面的对照，实际提示「\(browser.notice)」")
installProjection { expect(false, "原片和当前选择未变，不应停止展示") }
expect(photoVisible() && browser.current?.cacheID == shot.cacheID && !SemanticIndex.exists(in: db.directory),
       "临时对照仍可显示，不改变浏览版本，也不启动分析索引")
browser.scheduleSemanticAnalysis()
expect(photoVisible(), "后台到期清理无关分析时，同一张照片的白模仍可查看")
bridge?.stop()
print("PASS · 后台核验直接接入白模对照，保持浏览和展示授权")

let previousTarget = browser.target
browser.target = folder
browser.mac.previousOnly = [shot.id]
bridge = nil
browser.showPhotoPose(detect: person, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge != nil, "脱机时应就地识别选中的旧版本机原片，实际提示「\(browser.notice)」")
bridge?.stop()
expect(browser.copyStatus(shot) == "本机副本 · 原片只读", "本机副本只限制原片管理")
expect(try !browser.currentAnalysisAccess().allows(shot) && !SemanticIndex.exists(in: db.directory),
       "本次临时分析不能开放常规分析或创建索引")
print("PASS · 脱机旧版原片支持单图临时分析，管理和后台分析权限不变")

try checkSurface(browser, worker: file(CommandLine.arguments[1]))
browser.mac.previousOnly = []
browser.target = previousTarget

let listing = try SourceFolder(root: folder.path, relative: "", flag: StopFlag())
browser.root = folder.path
browser.showSource(SourceSelection(folder: listing, page: nil, firstScreen: true),
                   visible: listing.photos, receipts: [:], preserving: false)
func finishLoading() {
    browser.showSource(SourceSelection(folder: listing, page: nil), visible: listing.photos,
                       receipts: [:], preserving: true)
}
bridge = nil
browser.showPhotoPose(detect: { image in
    DispatchQueue.main.sync {
        finishLoading()
        browser.scheduleSemanticAnalysis()
    }
    return person(image)
}, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge != nil, "首屏补全目录后当前照片未变，仍应打开对照。实际提示「\(browser.notice)」")
installProjection { expect(false, "原片和授权未变，目录刷新不应停止展示") }
finishLoading()
expect(photoVisible(), "已打开的对照也可跨同图刷新")
bridge?.stop()
print("PASS · 目录补全保留当前图的识别和已打开的对照")

var pending = assemble([["", "A.JPG"]], root: folder.path)[0]
pending.unidentified = true
let order = SourceOrder(names: [pending], written: timespec(tv_sec: Int(Date().timeIntervalSince1970) + 2, tv_nsec: 0))
let first = SourceFolder(root: folder.path, relative: "", first: [], order: order)
browser.showSource(SourceSelection(folder: first, page: nil, firstScreen: true),
                   visible: [], receipts: [:], preserving: true)
expect(browser.current?.unidentified == true && browser.current?.browseID == nil, "首屏只显示同目录缓存名称")
bridge = nil
browser.showPhotoPose(detect: { image in
    DispatchQueue.main.sync {
        finishLoading()
        browser.scheduleSemanticAnalysis()
    }
    return person(image)
}, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(browser.current?.browseID == shot.browseID && bridge != nil,
       "仅有名称时应先核对所选原片，刷新为同图浏览版本后完成识别。实际提示「\(browser.notice)」")
bridge?.stop()
print("PASS · 首屏当前名称核实后可升级为同一照片的浏览版本")

let staleOrder = SourceOrder(names: [pending], written: timespec(tv_sec: 0, tv_nsec: 0))
let cachedNames = SourceFolder(root: folder.path, relative: "", first: [], order: staleOrder)
browser.scanning = StopFlag()
browser.showSource(SourceSelection(folder: cachedNames, page: nil, firstScreen: true),
                   visible: [], receipts: [:], preserving: true)
browser.notice = ""
bridge = nil
browser.showPhotoPose(detect: person, present: { bridge = $0 })
RunLoop.main.run(until: Date().addingTimeInterval(0.15))
expect(browser.convertingPose && bridge == nil && browser.notice.isEmpty,
       "首屏只有过期名称，等待当前目录补全时不应提示重试「\(browser.notice)」")
browser.scanning = nil
finishLoading()
wait { !browser.convertingPose }
expect(bridge != nil && browser.notice.isEmpty, "目录补全后自动核验并打开同一副本「\(browser.notice)」")
bridge?.stop()
print("PASS · 首屏名称不足以核实时，等实际目录补全后仅识别当前副本")

// The local inventory can arrive while the first NAS photo is being analyzed.
let loaded = DispatchSemaphore(value: 0)
bridge = nil
browser.showPhotoPose(detect: { image in
    DispatchQueue.main.async {
        browser.loadMac(catalog: nil, roots: []) {
            browser.mac.previousOnly = Set((1...5166).map { "unrelated-\($0)" })
            loaded.signal()
        }
    }
    expect(loaded.wait(timeout: .now() + 5) == .success, "启动时并行读取本机图库")
    return person(image)
}, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge != nil && browser.current?.id == shot.id,
       "启动补全无关副本不能中断当前照片的转换，实际提示「\(browser.notice)」")
installProjection { expect(false, "其他只读副本变化不撤销当前图授权") }
browser.mac.previousOnly = []
expect(photoVisible(), "对照仍只检查涉及的副本及其分析权限")
browser.mac.previousOnly = [shot.id]
expect(photoVisible(), "仅补全本机只读状态不应撤销同一张照片的临时分析")
bridge?.stop()
browser.mac.previousOnly = []
print("PASS · 启动补全只读状态不改变当前照片的临时分析授权")

// A mixed date can show a read-only Mac copy alongside a known NAS original.
// Only the selected file participates in this request.
let root = dir(env["TMPDIR"]!).appendingPathComponent("NAS")
let remote = root.appendingPathComponent("260102")
let mac = dir(env["TMPDIR"]!).appendingPathComponent("Mac")
let local = mac.appendingPathComponent("260102")
for location in [remote, local] { try fm.createDirectory(at: location, withIntermediateDirectories: true) }
let names = ["B.ARW", "B.JPG"]
let legacyLocal = assemble([[""] + names], root: local.path)[0]
let legacyRemote = assemble([[""] + names], root: remote.path)[0]
var job = TransferJob(route: .backup, source: mac.path, destination: root.path,
                      items: [BatchInput(photo: legacyLocal, rating: 4)])
job.proofs[legacyLocal.id] = try names.map { name in
    let from = local.appendingPathComponent(name), to = remote.appendingPathComponent(name)
    try (name == "B.ARW" ? Data("RAW".utf8) : jpg).write(to: from)
    let digest = try streamHash(from, to: to)
    return try Proof(source: from, destination: to, original: FileStamp.read(from),
                     copy: FileStamp.read(to), digest: digest)
}
job.finished = true
let old = db.directory.deletingLastPathComponent().appendingPathComponent("Luma")
try job.save(in: old.appendingPathComponent("Transfers"))
let oldDB = try Ratings(old.appendingPathComponent("ratings.sqlite"))
try oldDB.link(legacyRemote.id, legacyLocal.id)
func checkLegacySnapshot(_ area: URL, walBytes: Int?) throws {
    let prior = area.appendingPathComponent("Luma")
    func files() throws -> [String: Data] {
        var result = [String: Data]()
        for name in try fm.contentsOfDirectory(atPath: prior.path) where name.hasPrefix("ratings.sqlite") {
            result[name] = try Data(contentsOf: prior.appendingPathComponent(name))
        }
        return result
    }
    let before = try files()
    expect(before["ratings.sqlite-wal"]?.count == walBytes, "旧库 WAL 夹具应与指定状态一致")
    var inventory = LocalIndex()
    let copies = inventory.includePreviousCopies(directory: area.appendingPathComponent("Luma2"),
                                                 root: root.path, target: mac.path)
    let state = walBytes.map { $0 > 0 ? "非空" : "空" } ?? "缺失"
    expect(inventory.previousOnly == [legacyLocal.id] && inventory.managedPhotos.isEmpty &&
           inventory.photos.first.flatMap(copies.frameVersion) == legacyLocal.identified(nil).frameVersion,
           "WAL \(state)时仍应按旧回执找到只读副本")
    let after = try files()
    expect(before == after, "不能写入旧库、WAL 或共享内存，也不能在旧库旁新建文件")
}
let oldWAL = old.appendingPathComponent("ratings.sqlite-wal")
let pendingBytes = try FileStamp.read(oldWAL).size
try checkLegacySnapshot(old.deletingLastPathComponent(), walBytes: Int(pendingBytes))
expect(sqlite3_wal_checkpoint_v2(oldDB.db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK,
       "隔离旧库应能把关联提交到主文件")
expect((try? FileStamp.read(oldWAL)) == nil, "空 WAL 不能放宽原片的非空限制")
try checkLegacySnapshot(old.deletingLastPathComponent(), walBytes: 0)
let noWAL = folder.appendingPathComponent("closed-library")
try job.save(in: noWAL.appendingPathComponent("Luma/Transfers"))
try fm.copyItem(at: oldDB.url, to: noWAL.appendingPathComponent("Luma/ratings.sqlite"))
try checkLegacySnapshot(noWAL, walBytes: nil)
print("PASS · 非空、空或缺失 WAL 均从私有快照读取旧回执，原库和旁文件保持不变")
browser.root = root.path
browser.target = mac
let previous = browser.mac.includePreviousCopies(directory: db.directory, root: root.path, target: mac.path)
db.identities.installPreviousCopies(previous)
browser.library = [legacyRemote.browsed(nil)]
browser.recount()
browser.list = browser.mac.photos
expect(browser.current?.id == legacyLocal.id && browser.mac.previousOnly.contains(legacyLocal.id),
       "混合图库当前优先显示旧版只读副本")
func rejectLocalCopy(_ reason: String) {
    browser.notice = ""
    browser.showPhotoPose(detect: { _ in
        expect(false, reason)
        return []
    }, present: { _ in expect(false, reason) })
    wait { !browser.convertingPose }
    expect(!browser.notice.isEmpty, reason)
}
browser.localAIExcluded = [mac.path]
rejectLocalCopy("本机已排除，不得借用 NAS 原片")
expect(browser.notice.contains("排除"), "提示所选副本已排除 AI 分析")
browser.localAIExcluded = [root.path]
bridge = nil
browser.showPhotoPose(detect: person, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge?.handlerName == "posePhotoSAM", "只排除 NAS 时应使用获准的本机原片，实际提示「\(browser.notice)」")
installProjection { expect(false, "本机原片和授权未变，不应停止展示") }
expect(photoVisible() && browser.current?.id == legacyLocal.id && browser.mac.managedPhotos.isEmpty,
       "临时对照不切换副本，也不开放本机原片管理")
bridge?.stop()
browser.localAIExcluded = []
let unavailable = mac.appendingPathComponent("unavailable")
try fm.moveItem(at: local, to: unavailable)
rejectLocalCopy("本机原片缺失时不能切换到仍在线的 NAS 原片")
try fm.moveItem(at: unavailable, to: local)
print("PASS · 混合图库只分析选中的本机原片，按实际副本检查 AI 排除")

let localListing = SourceFolder(root: root.path, relative: "260102", first: browser.mac.photos)
let remoteListing = try SourceFolder(root: root.path, relative: "260102", flag: StopFlag())
try fm.moveItem(at: remote, to: root.appendingPathComponent("offline"))
browser.sourceFolder = localListing
browser.macDays = ["260102": browser.mac.photos]
db.present = [legacyLocal.id]
func showLocalFirst() {
    browser.showSource(SourceSelection(folder: localListing, page: nil, firstScreen: true, localPreview: true),
                       visible: [], receipts: [:], preserving: false)
    expect(browser.current?.id == legacyLocal.id && browser.library.isEmpty, "旧版副本先于 NAS 目录可见")
}
showLocalFirst()
bridge = nil
browser.showPhotoPose(detect: { image in
    DispatchQueue.main.sync {
        browser.showSource(SourceSelection(folder: remoteListing, page: nil),
                           visible: remoteListing.photos, receipts: [:], preserving: true)
    }
    return person(image)
}, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge != nil && browser.current?.id == legacyLocal.id,
       "只有旧版副本时可直接识别，后台补全同图目录也不应中断。实际提示「\(browser.notice)」")
bridge?.stop()
print("PASS · NAS 离线时，本机首屏可独立识别并保留同图结果")

// A missing sidecar affects transfers, never the selected visual frame.
let pair = folder.appendingPathComponent("C.JPG")
let sidecar = folder.appendingPathComponent("C.xmp")
try jpg.write(to: pair)
try Data("raw".utf8).write(to: folder.appendingPathComponent("C.ARW"))
try Data("metadata".utf8).write(to: sidecar)
let paired = try SourceFolder(root: folder.path, relative: "", flag: StopFlag()).photos.last!
try fm.moveItem(at: sidecar, to: folder.appendingPathComponent("moved.xmp"))
browser.list = [paired]
bridge = nil
browser.showPhotoPose(detect: person, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge != nil, "配对照片只核验构成画面的 RAW、JPG，不读取附属文件。实际提示「\(browser.notice)」")
bridge?.stop()
print("PASS · 仅核验当前画面的组成文件")

func overwriteKeepingStamp(_ url: URL, with data: Data = Data([0])) throws {
    var info = stat()
    expect(lstat(url.path, &info) == 0, "读取替换前的时间")
    let before = try FileStamp(info)
    let handle = try FileHandle(forWritingTo: url)
    try handle.write(contentsOf: data)
    try handle.close()
    var times = [info.st_atimespec, info.st_mtimespec]
    expect(utimensat(AT_FDCWD, url.path, &times, 0) == 0, "恢复替换前的时间")
    expect(try FileStamp.read(url) == before, "原片保持路径、大小、修改时间及 inode")
}

bridge = nil
browser.notice = ""
browser.showPhotoPose(detect: { image in
    try overwriteKeepingStamp(pair)
    return person(image)
}, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge == nil && browser.notice.contains("原片已变化") && browser.notice.contains("重新选择") &&
       !browser.notice.contains("授权"),
       "即使原位替换保留修改时间和大小，也不能打开过期对照。实际提示「\(browser.notice)」")
print("PASS · 识别时原片被原位替换会阻止展示旧结果")

browser.list = [shot, paired]
bridge = nil
browser.showPhotoPose(detect: { _ in
    expect(false, "点击停止后不应继续请求识别")
    return []
}, present: { bridge = $0 })
expect(browser.convertingPose, "转换开始后可以停止")
browser.cancelPhotoPose()
expect(!browser.convertingPose, "用户可立即停止转换")
browser.showPhotoPose(detect: { image in
    DispatchQueue.main.sync {
        browser.select(1)
        browser.select(0)
        browser.showPhotoPose(detect: { _ in throw fault("新照片识别失败") })
    }
    return person(image)
}, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge == nil && browser.notice == "新照片识别失败",
       "切走又返回时不能发布先前请求或吞掉新请求的错误，实际提示「\(browser.notice)」")
print("PASS · 停止、换图和新识别失败不会串用旧结果")

browser.notice = ""
browser.showPhotoPose(detect: { image in
    DispatchQueue.main.sync { browser.localAIExcluded = [folder.path] }
    return person(image)
}, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge == nil && browser.notice.contains("排除 AI") && browser.notice.contains("选择"), "识别中排除后不能展示原片，并须提示重新选择")
browser.localAIExcluded = []
browser.showPhotoPose(detect: person)
wait { !browser.convertingPose }
expect(!PoseWindow.shared.isPresenting && browser.notice.contains("回到当前照片"), "无法切入展示窗口时明确提示")
print("PASS · 检测中撤权和展示窗口不可用均有明确反馈")

browser.showPhotoPose(detect: person, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge != nil, "再次识别成功后允许创建对照")
var revoked = false
installProjection { revoked = true }
browser.localAIExcluded = [folder.path]
expect(!photoVisible(), "打开对照后撤权，立即拒绝继续读图并停止展示")
wait { revoked }
bridge?.stop()
print("PASS · 打开对照后撤权会拒绝继续读图并由定时复核停止展示")

// Observe the actual window cover, including periodic checks after opening.
func checkPreviewEndings() throws {
    let temp = dir(env["TMPDIR"]!).appendingPathComponent("preview")
    try fm.createDirectory(at: temp, withIntermediateDirectories: true)
    let file = temp.appendingPathComponent("one.JPG")
    defer { browser.list = [shot, paired] }
    for reason in ["排除 AI", "找不到原片", "原片已变化", "换图"] {
        try jpg.write(to: file, options: .atomic)
        let source = try SourceFolder(root: temp.path, relative: "", flag: StopFlag()).photos[0]
        browser.list = [source, shot]
        browser.notice = ""
        var opened: PosePhotoBridge?
        browser.showPhotoPose(detect: person, present: { opened = $0 })
        wait { !browser.convertingPose }
        let window = PoseWindow()
        guard let opened, let panel = window.makePanel(frame: browser.bounds, db: db, photo: opened),
              let view = panel.contentView as? WKWebView else { throw fault("未打开单图预览 " + browser.notice) }
        defer { if window.isPresenting { panel.close() } }
        wait { view.url != nil && !view.isLoading }
        switch reason {
        case "排除 AI":
            browser.localAIExcluded = [temp.path]
            browser.localAIExcluded = []
        case "找不到原片": try fm.removeItem(at: file)
        case "原片已变化": try overwriteKeepingStamp(file)
        default:
            browser.select(1)
            browser.select(0)
        }
        wait { panel.contentView !== view }
        let notices = panel.contentView?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? []
        expect(browser.notice.isEmpty, "预览结束不再叠加图库提示")
        if reason == "换图" {
            expect(!window.isPresenting && notices.isEmpty, "主动切走再返回应静默结束原预览")
        } else {
            expect(notices.count == 1 && notices[0].contains(reason) && notices[0].contains("请") && !notices[0].contains("授权"),
                   "停止预览时只提示一次具体原因和下一步，期望「\(reason)」，实际「\(notices)」")
        }
    }
}
try checkPreviewEndings()
print("PASS · 排除、删除、原位替换各提示一次，切图再返回静默结束预览")

// A local day remains usable with a saved shared policy and no shared device.
// The synthetic mount is absent and the entire remote copy is AI-excluded.
try fm.moveItem(at: root, to: root.appendingPathExtension("offline"))
let page = ProtectionPage(epoch: 1, token: "offline-test", folders: ["."], history: [:], cleared: 0, deletions: [])
let protection = SharedProtection(root: root.path, service: "offline-test", page: page, pending: false)
try JSONEncoder().encode(protection).write(to: SharedLibrary(db.url).policyURL)
let policyIndex = try SemanticIndex(directory: db.directory)
try policyIndex.commitPolicy(page.token, epoch: page.epoch)
browser.onMac = true
browser.list = browser.mac.photos
browser.localAIExcluded = []
bridge = nil
browser.showPhotoPose(detect: { image in
    try DispatchQueue.main.sync {
        browser.sharedSync = StopFlag()
        let updated = ProtectionPage(epoch: 2, token: "offline-2", folders: ["other"], history: [:], cleared: 0, deletions: [])
        let newPolicy = SharedProtection(root: root.path, service: "offline-test", page: updated, pending: false)
        try JSONEncoder().encode(newPolicy).write(to: SharedLibrary(db.url).policyURL, options: .atomic)
        try policyIndex.commitPolicy(updated.token, epoch: updated.epoch)
        try policyIndex.remove(.semantic, sources: ["other-frame"])
        browser.sharedSync = nil
    }
    return person(image)
}, present: { bridge = $0 })
wait { !browser.convertingPose }
expect(bridge != nil, "本地日期无需连接共享服务，实际提示「\(browser.notice)」")
installProjection {}
expect(photoVisible(), "共享根目录的排除不影响本地日期的临时展示")
let removed = try BinEntry.deletion([legacyLocal.identified(nil)], expected: [:])
try fm.createDirectory(at: BinEntry.directory, withIntermediateDirectories: true)
try JSONEncoder().encode(removed).write(to: removed.manifest(BinEntry.directory))
expect(!photoVisible(), "回收记录生效后必须立即撤销同一副本的临时展示")
bridge?.stop()
rejectLocalCopy("回收记录生效后不得重新分析仍在原位的文件")
expect(browser.notice.contains("删除"), "已删除的本机副本不能使用旧版回执")
print("PASS · 无共享设备时按本地策略离线分析，回收记录阻断展示和再次识别")

try fm.removeItem(at: removed.manifest(BinEntry.directory))
try overwriteKeepingStamp(local.appendingPathComponent("B.ARW"))
browser.list = [legacyLocal.browsed(nil)]
rejectLocalCopy("同路径同时间戳的替换 RAW 不能借配对 JPG 通过旧版回执核验")
expect(browser.notice.contains("变化"), "必须校验旧版回执的完整画面版本，实际提示「\(browser.notice)」")
print("PASS · 本机回执区分同名、同时间戳的 RAW 替换")

browser.withIdentified([browser.current!], unavailable: { expect(false, "应能先查看已替换照片的资料") })
wait { browser.current?.frameVersion != nil }
rejectLocalCopy("查看资料后，替换 RAW 的新摘要不能覆盖旧版回执")
expect(browser.notice.contains("变化"), "查看资料后仍应提示原片变化，实际提示「\(browser.notice)」")
print("PASS · 查看资料后转白模仍核对原有的本机回执")
