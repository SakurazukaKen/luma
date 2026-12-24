import AppKit

func checkFolderAI(_ directory: URL) throws {
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let browser = Browser(db)
    let device = DispatchDevice()
    let library = try SharedLibrary(db.url)
    browser.root = device.root
    let state = try library.receive(device, root: device.root)
    browser.sharedCheckpoint = state
    browser.library = try library.snapshot(root: device.root)!.photos
    try db.index(browser.library, receipts: [:])
    browser.recount()
    guard let rules = browser.folderRules, let saved = try library.protection() else { throw fault("未配对") }
    let generation = browser.peopleAccessGeneration
    browser.sharedCheckpoint = state
    guard generation == browser.peopleAccessGeneration else { throw fault("相同共享规则重复同步不应中断人物搜索") }
    let target = browser.target.path
    func items(_ key: String) -> [String] {
        let menu = NSMenu()
        browser.addFolderAIItems(to: menu, key: key)
        return menu.items.map(\.title)
    }
    guard items("album").contains("提取语义索引"), items("album").contains("识别人脸"),
          items("album").contains("分析人体与姿势"), items("album").contains("执行全部 AI 分析"),
          items("private").contains("取消 AI 排除 · 本机与 NAS"),
          !items("private/nested").contains("提取语义索引"),
          !items("private/nested").contains("取消 AI 排除 · 本机与 NAS"),
          saved.access(local: []).exclusion(LibrarySettings().destination + "/private/child") != nil
    else { throw fault("未将侧栏菜单和共享 AI 排除同步到本机目录") }
    let alias = target + "/260420"
    rules.remember(["2026/2026-04-20": [alias]], target: target)
    let projected = rules.projected(["2026/2026-04-20"], target: target)
    guard projected.contains(alias), !projected.contains(target + "/2026"),
          !projected.contains(target + "/2026/2026-04-21"),
          rules.projected([], target: target).isEmpty else { throw fault("额外路径不得扩大到父目录或跨日期保留") }
    let menu = NSMenu()
    browser.addFolderAIItems(to: menu, key: "album")
    guard let deny = menu.items.first, let action = deny.action else { throw fault("缺少 AI 排除") }
    _ = browser.perform(action, with: deny)
    let restarted = FolderAIRules(root: device.root, service: device.serviceID)
    guard restarted.pending == ["album"], browser.folderAIBlocked("album/sub"),
          !browser.folderAIBlocked("album2"), !items("album").contains("提取语义索引"),
          saved.access(local: []).exclusion(device.root + "/album") != nil,
          restarted.projected([], target: target).contains(target + "/album"),
          FolderAIRules(root: device.root, service: "other").pending.isEmpty,
          try rules.publishNext(device, state: state, saved: saved) == "ok",
          let (op, fields) = device.requests.last, op == "folder.ai", fields.count == 4,
          fields["token"] as? String == "approved", fields["folder"] as? String == "album",
          fields["inventory"] as? String == "catalog", fields["action"] as? String == "exclude"
    else { throw fault("排除未持久化或发送了本机路径") }
    rules.acknowledge(["private"])
    guard rules.pending == ["album"] else { throw fault("未确认前不得解除本机保护") }
    rules.acknowledge(["album"])
    guard rules.pending.isEmpty else { throw fault("共享规则确认失败") }
    print("PASS · 日期右键独立于选中项，排除离线保留、双端生效，按配对身份与 NAS 相对路径同步")
}
