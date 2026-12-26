import AppKit

// An empty wall is a valid result. Each scenario decides whether a day or
// particular group is required after the session has finished loading.
func openPhotoSets(in browser: Browser) throws -> PhotoSetSession {
    browser.showPhotoSets()
    guard let session = browser.workspace?.tool as? PhotoSetSession else { throw fault("套图入口未打开") }
    let deadline = Date().addingTimeInterval(3)
    while session.groups == nil && session.issue.isEmpty && Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.001))
    }
    guard session.issue.isEmpty else { throw fault("套图未加载 · " + session.issue) }
    guard session.groups != nil else { throw fault("等待套图加载超时") }
    return session
}
