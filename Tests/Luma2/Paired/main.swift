import AppKit
import SwiftUI
import WebKit

#if !LUMA_TESTING || !LUMA2
#error("Only run via the isolated Luma 2 build")
#endif

let env = ProcessInfo.processInfo.environment
guard let home = env["HOME"], home == env["CFFIXED_USER_HOME"],
      home.hasPrefix("/private/tmp/luma-paired."), home.hasSuffix("/home"),
      [support, cacheBase, defaultTarget].allSatisfy({ $0.path.hasPrefix(home + "/") || ("/private" + $0.path).hasPrefix(home + "/") }),
      let port = UInt16(CommandLine.arguments[1]), let code = readLine() else { exit(2) }
let scratch = dir(home).deletingLastPathComponent()
let originals = scratch.appendingPathComponent("originals").standardizedFileURL
NSApplication.shared.setActivationPolicy(.prohibited)
let clock = ProcessInfo.processInfo
let start = clock.systemUptime
func log(_ message: String) {
    print(String(format: "%7.3f", clock.systemUptime - start), message)
    fflush(stdout)
}
func check(_ ok: Bool, _ message: String) {
    if !ok { log("FAIL " + message); exit(1) }
}
func wait(_ message: String, seconds: Double = 12, until ready: () -> Bool) {
    let deadline = clock.systemUptime + seconds
    while !ready() && clock.systemUptime < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    check(ready(), message)
}
func pause(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

// Forward every operation over TLS. Originals live in the fixture directory, not on an SMB mount.
final class Peer: MacRatingDevice {
    let device: MacDevice
    var serviceID: String { device.serviceID }
    var pairingID: String { device.pairingID }
    init(_ device: MacDevice) { self.device = device }
    typealias JSON = [String: Any]
    private let lock = NSLock()
    private var events = [String]()
    func count(_ name: String) -> Int { lock.withLock { events.filter { $0 == name }.count } }
    func call(_ operation: String, _ payload: JSON) throws -> JSON {
        // Isolate the periodic exchange from long-poll wakeups on the single-session test database.
        if operation == "ratings.watch" { throw CancellationError() }
        let checkInventory = operation == "protection.check" && payload["checkInventory"] != nil
        let name = checkInventory ? "inventory" : payload["action"] as? String ?? operation
        if operation == "library.sync" { log("library.sync start") }
        let result = try device.call(operation, payload)
        lock.withLock { events.append(name) }
        if checkInventory {
            log("inventory current=\(result["current"] ?? "-") same=\(result["inventoryCurrent"] ?? "-") people=\(result["peopleVersion"] != nil)")
        } else if operation == "faces.groups" || operation == "library.sync" {
            let rows = result[name == "search" ? "matches" : "groups"] as? [JSON]
            log("\(name) rows=\(rows?.count ?? 0) total=\(result["total"] ?? "-")")
        }
        return result
    }
}

let device = try MacDevice.pair(host: "127.0.0.1", port: port, code: code, name: "Test Mac")
MacDevice.loopbackPairing = device
let peer = Peer(device)
let status = try device.call("status")
check(status["role"] as? String == "mac", "配对身份")
var settings = LibrarySettings()
settings.singlePhoto = false
settings.receiveRated = false
settings.source = originals.path
settings.save()
let browser = Browser(try Ratings(support.appendingPathComponent("ratings.sqlite")))
browser.root = originals.path
browser.unified = true
browser.firstOpen = false
browser.sharedDevice = { device }
browser.ratingPeer = { peer }
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 800),
                      styleMask: [.titled], backing: .buffered, defer: false)
window.contentView = browser
browser.holds.set(true, queue: .manual, id: nil)
browser.configureMacRatings(.automatic, pairing: peer.pairingID)
browser.resumePairedLibrary()
func idle() -> Bool {
    !browser.checkingProtection && !browser.checkingPeopleInventory && browser.scanning == nil && !browser.searching
}
wait("首次同步") { idle() && browser.sharedCheckpoint?.complete == true }
log("TLS role=mac photos=\(browser.list.count)")
check(browser.list.count == 82 && browser.list.allSatisfy { $0.sharedRevision != nil && $0.sharedDigests?.isEmpty == false }, "合成清单")
browser.search()
let draft = browser.searchSession!.people
draft.start()
wait("首次找人") { !draft.busy && draft.hasDirectory }
draft.query = "同"
wait("查询") { !draft.busy && draft.hasDirectory }
check(draft.groups.count == 48 && draft.total == 49, "第一页 " + draft.issue)
draft.more()
wait("翻页") { !draft.busy }
check(draft.groups.count == 49, "第二页")
draft.toggle(draft.groups[0])
draft.toggle(draft.groups[10])
draft.mode = .any
let pane = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 260),
                    styleMask: [.titled], backing: .buffered, defer: false)
let host = NSHostingView(rootView: PeopleSearchSection(session: draft).frame(width: 360))
pane.contentView = host
host.layoutSubtreeIfNeeded()
pause(0.25)
func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
guard let wall = descendants(host).compactMap({ $0 as? NSScrollView }).first(where: { ($0.documentView?.frame.width ?? 0) > 1000 }) else { exit(3) }
wall.contentView.scroll(to: NSPoint(x: 733, y: 0))
wall.reflectScrolledClipView(wall.contentView)
pause(0.2)
func focusName() -> NSTextView {
    let fields = descendants(host).compactMap { $0 as? NSTextField }.filter { $0.isEditable }
    guard let field = fields.first(where: { $0.stringValue == "同" }),
          pane.makeFirstResponder(field), let editor = pane.firstResponder as? NSTextView,
          editor.string == "同" else {
        log("FAIL 人物输入框焦点 fields=\(fields.count)")
        exit(3)
    }
    return editor
}
var focus = focusName()
let x = wall.documentVisibleRect.minX
let selected = draft.selection.groups.map(\.id)
log("x=\(x) selected=\(selected.count) focus=\(focus.string == "同")")
check(x > 700 && selected.count == 2 && focus.string == "同", "非首屏勾选和输入焦点")

func action(_ name: String) {
    let path = scratch.appendingPathComponent(name)
    check(fm.createFile(atPath: path.path, contents: Data()), "发起测试操作")
    wait(name) { !fm.fileExists(atPath: path.path) }
    log("NAS " + name)
}

let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
    log("timer")
    browser.pollProtection()
    if !browser.singlePhoto { browser.catalogSync.run(browser) }
}
func cycle(_ verify: () -> Void) {
    let before = peer.count("inventory")
    verify()
    wait("定时检查开始", seconds: 35) { browser.checkingProtection || peer.count("inventory") > before }
    log("checking")
    verify()
    wait("定时检查结束") { idle() }
    pause(0.4)
    verify()
    check(peer.count("inventory") == before + 1, "应有真实清单检查")
    log("settled")
}
var sizes = [Int](), problems = [String]()
let observers = [
    draft.$groups.dropFirst().sink { sizes.append($0.count) },
    draft.$progress.dropFirst().sink { if !$0.isEmpty { problems.append($0) } },
    draft.$issue.dropFirst().sink { if !$0.isEmpty { problems.append($0) } },
    draft.$notice.dropFirst().sink { if !$0.isEmpty { problems.append($0) } }
]
let initial = draft.groups
func verifyPeople() {
    let offset = wall.documentVisibleRect.minX
    log("rows=\(draft.groups.count) x=\(offset) selected=\(draft.selection.groups.count) focus=\(pane.firstResponder === focus && focus.string == "同")")
    check(draft.groups.map(\.id) == initial.map(\.id) && draft.selection.groups.map(\.id) == selected &&
        draft.query == "同" && draft.mode == .any && abs(offset-x) < 1 && pane.firstResponder === focus && focus.string == "同" &&
        problems.isEmpty && browser.notice.isEmpty, "找人被打断 · " + problems.joined() + browser.notice)
}
let control = browser.library.first { $0.main == "other.png" }!
func rating(_ expected: Int) {
    let stars = browser.db.value(control)
    log("Mac control stars=\(stars)")
    check(stars == expected, "对照图评分未到达 Mac")
}
rating(0)
let beforeLists = peer.count("list")
cycle(verifyPeople)
action("rate")
cycle(verifyPeople)
rating(4)
check(peer.count("list") == beforeLists && peer.count("references") == 0 && sizes.isEmpty, "无变化或无关评分重载")
browser.searchSession!.parse(applyNow: true)
wait("提交找人") { !draft.busy && idle() }
let expected = Set((Array(1...33) + [43]).map { String(format: "%03d.png", $0) })
check(browser.list.count == 34 && Set(browser.list.map(\.main)) == expected && peer.count("search") == 1, "任意一人应有 34 张")
check(problems.allSatisfy { $0 == "正在查找照片…" }, "提交期间出现其他提示")
problems.removeAll()
log("submitted 34")
browser.search()
pause(0.2)
focus = focusName()
check(focus.string == "同", "重新输入焦点")
action("rename")
cycle(verifyPeople)
var names = initial.map(\.name)
names[10] = "同场 已改"
check(sizes == [49] && draft.groups.map(\.name) == names &&
      draft.selection.groups.last?.name == "同场 已改" && browser.list.count == 34 &&
      peer.count("search") == 1, "改名应局部更新")
observers.forEach { $0.cancel() }
action("restore")
browser.pollProtection()
wait("评分恢复") { idle() && browser.db.value(control) == 0 }
rating(0)
log("PASS people")
try checkPose()
