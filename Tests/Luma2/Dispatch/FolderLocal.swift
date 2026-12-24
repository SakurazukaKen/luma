import AppKit

func checkLocalFolderAnalysis() throws {
    let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let db = try Ratings(directory.appendingPathComponent("ratings.sqlite"))
    let browser = Browser(db)
    var shot = assemble([["album", "A.jpg"]], root: directory.path)[0]
    shot.evidence = PhotoEvidence(digest: "a", stamp: nil, changeSeconds: 0, changeNanos: 0)
    let modules = ["gemma", "face", "pose", "gemma"]
    func trigger(_ nas: Set<String> = []) {
        browser.runFolderLocalAI([shot], modules: modules, title: "album", nasFrames: nas)
    }

    trigger()
    guard browser.folderLocalAI == nil else { throw fault("不能分析未受管理的本机路径") }
    browser.mac.photos = [shot]
    browser.localAIExcluded = [shot.folder]
    trigger()
    guard browser.folderLocalAI == nil else { throw fault("未跳过 AI 排除副本") }
    browser.localAIExcluded = []
    trigger(["a"])
    guard browser.folderLocalAI == nil else { throw fault("NAS 同画面重复入队") }

    browser.holds.set(true, queue: nil, id: nil)
    trigger()
    guard let work = browser.folderLocalAI, work.tasks.map(\.queue) == [.gemma, .face, .pose],
          browser.localTasks().filter({ $0.id.hasPrefix("local:folder") && $0.state == .held }).count == 3
    else { throw fault("后台任务未显示三个已暂停的本机模块") }
    trigger()
    guard work === browser.folderLocalAI else { throw fault("不应替换尚未执行完的任务") }
    browser.cancelFolderLocalAI()
    try waitUntil { browser.folderLocalAI == nil }
    guard browser.notice.contains("已停止") else { throw fault(browser.notice) }

    trigger()
    browser.localAIExcluded = [shot.folder]
    browser.holds.set(false, queue: nil, id: nil)
    try waitUntil { browser.folderLocalAI == nil }
    guard browser.notice.contains("变化") else { throw fault(browser.notice) }
    print("PASS · 文件夹本机分析核验授权、共享去重、后台进度、暂停与取消")
}
