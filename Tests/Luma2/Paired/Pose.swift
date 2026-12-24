import AppKit
import WebKit

func checkPose() throws {
    browser.hideSearch()
    let model = scratch.appendingPathComponent("worker/model")
    let pending = model.appendingPathComponent("generating")
    var launches: Int {
        (try? String(contentsOf: model.appendingPathComponent("launches"), encoding: .utf8)
             .split(separator: "\n").count) ?? 0
    }
    browser.applySearch(PhotoSearch())
    wait("回到全部照片") { idle() && browser.list.count == 82 }
    let a = browser.list.firstIndex { $0.main == "001.png" }!
    browser.select(a)
    var selection = browser.current!.cacheID
    let frame = NSRect(x: -4000, y: -4000, width: 980, height: 700)
    var panels = [NSWindow]()
    func open() -> NSWindow {
        let count = panels.count
        browser.showPhotoPose(present: {
            guard let panel = PoseWindow.shared.makePanel(frame: frame, db: browser.db, photo: $0) else { exit(4) }
            panel.orderBack(nil)
            panels.append(panel)
            log("present=\(panels.count)")
        })
        wait("打开预览") { !browser.convertingPose }
        check(panels.count == count + 1 && browser.notice.isEmpty, "单次展示 " + browser.notice)
        return panels.last!
    }
    func js(_ page: WKWebView, _ code: String) -> String {
        var output: String?
        page.evaluateJavaScript(code) { value, error in
            output = value as? String ?? error?.localizedDescription ?? ""
        }
        wait("WebKit") { output != nil }
        return output!
    }
    func loaded(_ page: WKWebView) {
        pause(0.8)
        log("viewer " + js(page, "document.querySelector('#surface-status')?.textContent") + " launches=\(launches)")
        wait("页面显示网格") {
            js(page, "String(document.querySelector('#surface-gaze')?.hidden)") == "false"
        }
        pause(0.4)
    }
    action("append")
    let cold = open()
    guard let page = cold.contentView as? WKWebView else { exit(4) }
    pause(1)
    log("cold status " + js(page, "document.querySelector('#surface-status')?.textContent"))
    wait("未收到生成请求") { fm.fileExists(atPath: pending.path) }
    log("cold generating launches=\(launches)")
    let before = peer.count("inventory"), replays = peer.count("library.sync")
    wait("生成时未观察到真实清单重发", seconds: 35) { browser.sharedSync != nil }
    check(fm.fileExists(atPath: pending.path) && launches == 1, "生成必须与核对重叠")
    try fm.removeItem(at: pending)
    wait("冷网格返回") { fm.fileExists(atPath: model.appendingPathComponent("returned").path) }
    check(browser.sharedSync != nil, "网格回包必须落在清单核对内")
    log("cold returned during sync")
    wait("清单更新完成") { idle() && browser.library.count == 83 }
    loaded(page)
    check(peer.count("inventory") == before + 1 && peer.count("library.sync") > replays &&
          panels.count == 1 && launches == 1 && browser.current?.cacheID == selection &&
          cold.contentView === page && browser.notice.isEmpty, "冷预览中断 " + browser.notice)
    log("cold ready")
    cold.close()
    // Shared copies intentionally never populate the local SAM cache.
    let local = originals.deletingLastPathComponent().appendingPathComponent("local")
    try fm.createDirectory(at: local, withIntermediateDirectories: false)
    let localImage = local.appendingPathComponent("local.png")
    try fm.copyItem(at: originals.appendingPathComponent("album/001.png"), to: localImage)
    var shot = assemble([["", "local.png"]], root: local.path)[0]
    shot.evidence = try PhotoEvidence.read(localImage, cached: nil)
    browser.mac.photos = [shot]
    browser.db.present = [shot.id]
    browser.recount()
    browser.rebuild()
    wait("本机副本可选") { idle() && browser.list.contains { $0.id == shot.id } }
    browser.select(browser.list.firstIndex { $0.id == shot.id }!)
    selection = shot.cacheID
    let localPreview = open()
    wait("本机副本首次生成") { fm.fileExists(atPath: pending.path) }
    try fm.removeItem(at: pending)
    guard let localPage = localPreview.contentView as? WKWebView else { exit(4) }
    loaded(localPage)
    check(launches == 2, "本机预热")
    localPreview.close()
    log("local cached")
    let hot = open()
    guard let web = hot.contentView as? WKWebView else { exit(4) }
    loaded(web)
    check(launches == 2, "热缓存重复生成")
    log("hot ready")
    let script = try String(contentsOf: scratch.appendingPathComponent("inspect.js"), encoding: .utf8)
    func capture(_ step: String) -> [String] {
        var result: [String]?
        web.callAsyncJavaScript(script, arguments: ["step":step], in: nil, in: .page) { value in
            switch value {
            case .success(let response): result = response as? [String]
            case .failure(let error): log("JS " + error.localizedDescription); result = []
            }
        }
        wait("渲染 " + step) { result != nil }
        guard let result, result.count == 6 else { exit(4) }
        log("\(step) \(result[0].prefix(12)) \(result.dropFirst().joined(separator: " "))")
        return result
    }
    let baseline = capture("style")
    let tracking = capture("toggle")
    let pitch = capture("pitch")
    let side = capture("side")
    let back = capture("back")
    let returned = capture("return")
    check(Set([baseline, tracking, pitch, side, back].map { $0[0] }).count == 5 &&
          returned == tracking && tracking[1] == "true" && tracking[2] == "lady" && tracking[3] == "twin" &&
          baseline[1] == "false" && tracking[4] == "true" && tracking[5].contains("85"), "视角、造型和跟随")
    cycle {
        check(hot.contentView === web && launches == 2 && panels.count == 3 &&
              browser.current?.cacheID == selection && browser.notice.isEmpty, "热缓存预览中断")
    }
    check(capture("hold") == tracking && capture("toggle") == baseline, "核对后画面应保持，关闭跟随后应恢复")
    hot.close()
    log("PASS pose")
    try checkSwitchAndReplacement(open: open, loaded: loaded, pending: pending,
                                  launches: { launches }, presentations: { panels.count })
}
