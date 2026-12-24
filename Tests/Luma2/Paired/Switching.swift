import AppKit
import WebKit

func checkSwitchAndReplacement(open: () -> NSWindow, loaded: (WKWebView) -> Void, pending: URL,
                               launches: () -> Int, presentations: () -> Int) throws {
    func select(_ name: String) {
        guard let index = browser.list.firstIndex(where: { $0.main == name }) else { exit(4) }
        browser.select(index)
    }
    let returned = pending.deletingLastPathComponent().appendingPathComponent("returned")
    try fm.removeItem(at: returned)
    select("002.png")
    let cancelled = open()
    wait("切图前未在生成中") { fm.fileExists(atPath: pending.path) }
    log("switch during generation")
    select("local.png")
    wait("切图未结束旧窗口") { cancelled.contentView == nil }
    select("002.png")
    pause(0.5)
    check(cancelled.contentView == nil && !PoseWindow.shared.isPresenting &&
          browser.current?.main == "002.png" && !browser.convertingPose && browser.notice.isEmpty,
          "切回原图后旧请求复活")
    log("returned to generating photo without reopening")
    select("local.png")
    let current = open()
    guard let page = current.contentView as? WKWebView else { exit(4) }
    try fm.removeItem(at: pending)
    loaded(page)
    pause(0.6)
    check(current.contentView === page && launches() == 3 && presentations() == 5 && browser.notice.isEmpty &&
          !fm.fileExists(atPath: returned.path), "旧生成覆盖新窗口或重复启动")
    log("switched back, old worker stopped")
    let file = scratch.appendingPathComponent("local/local.png")
    let bytes = try Data(contentsOf: file)
    try Data(contentsOf: originals.appendingPathComponent("album/002.png")).write(to: file, options: .atomic)
    log("original replaced")
    wait("替换后仍展示旧页面") { current.contentView !== page }
    let cover = current.contentView!
    let labels = cover.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
    check(labels.count == 1 && labels[0].contains("原片已变化") && labels[0].contains("重新选择"), "替换提示 " + labels.joined())
    try bytes.write(to: file, options: .atomic)
    pause(2.5)
    let restored = try Data(contentsOf: file)
    check(cover === current.contentView && restored == bytes && browser.notice.isEmpty &&
          presentations() == 5 && launches() == 3, "提示重复或还原后旧页面复活")
    current.close()
    log("PASS one replacement notice, original restored")
}
