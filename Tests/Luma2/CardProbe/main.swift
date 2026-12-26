// Only inspect the supplied volume. File operations in the fixture suite
// run separately, in a randomly named directory under an isolated HOME.
import SwiftUI
import ImageIO
import SQLite3
#if !LUMA_TESTING
#error("Build with Tests/build-isolated.sh")
#endif
let args = CommandLine.arguments
if args.count == 1 {
    guard safeParentPath(home.path).hasPrefix("/private/tmp/luma-card-test."), safeParentPath(home.path) == ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] else { throw fault("需要隔离目录") }
    let fixture = dir(safeParentPath(home.path)).appendingPathComponent(UUID().uuidString)
    try checkCardReview(fixture)
    NSApplication.shared.setActivationPolicy(.prohibited)
    let client = try Browser(Ratings(fixture.appendingPathComponent("test.sqlite")))
    client.transfers.volumes = TransferVolumes(identifyCard: { _ in "second-card" }, outsideCard: { _,_ in true })
    let model = client.cardPanel
    model.load(fixture.appendingPathComponent("Second"))
    let deadline = Date().addingTimeInterval(10)
    while model.running && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    guard model.review != nil, model.selected.count == 1, model.days == ["2026-10-10"] else { throw fault("导入预览缺失") }
    model.show(day: "2026-10-10")
    guard model.visible.count == 1, model.selected.count == 1 else { throw fault("日期限制失效") }
    let panel = NSHostingView(rootView: CardPanelView(model: model))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 950, height: 675), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = panel
    for mode in [CardPanel.Mode.photos, .movies, .clear] {
        model.change(mode)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        panel.layoutSubtreeIfNeeded()
        guard let image = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) else { throw fault("面板未渲染") }
        panel.cacheDisplay(in: panel.bounds, to: image)
        if mode == .photos {
            try image.representation(using: .png, properties: [:])?.write(to: fixture.appendingPathComponent("preview.png"))
        } else if !model.selected.isEmpty { throw fault("不应默认勾选视频或清卡") }
    }
    print("PASS · 日期筛选、照片默认选择、视频及清卡独立选择、面板离屏渲染")
} else {
    guard args.count == 5, args[1] == "--inspect" else { throw fault("--inspect volume localRoot database") }
    let volume = dir(args[2])
    print("自动发现", CardReview.devices().contains { $0.path == volume.path })
    guard cardIdentity(volume) != nil else { throw fault("未识别存储卡") }
    var remote = [Shot]()
    if args[4] != "-" {
        var db: OpaquePointer?, q: OpaquePointer?
        guard sqlite3_open_v2(args[4], &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "SELECT photo FROM shared_photo", -1, &q, nil) == SQLITE_OK else { throw fault("索引不可读") }
        defer { sqlite3_finalize(q); sqlite3_close(db) }
        let decoder = JSONDecoder()
        while sqlite3_step(q) == SQLITE_ROW {
            try autoreleasepool {
                let data = Data(bytes: sqlite3_column_blob(q, 0), count: Int(sqlite3_column_bytes(q, 0)))
                remote.append(try decoder.decode(Shot.self, from: data))
            }
        }
    }
    let start = ProcessInfo.processInfo.systemUptime
    print("识别成功", volume.lastPathComponent, "NAS 离线索引", remote.count)
    let review = try CardReview.scan(volume, roots: [args[3]], remote: remote)
    for (status, rows) in Dictionary(grouping: review.rows, by: { $0.status }) {
        print(status.rawValue, rows.count, rows.reduce(Int64(0)) { $0 + $1.size })
    }
    print("照片", review.rows.count, "有日期", review.rows.filter { $0.day != nil }.count,
          "视频", review.movies.count, "秒", ProcessInfo.processInfo.systemUptime - start)
}
