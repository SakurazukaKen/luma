import Foundation

func checkIndexedResume(_ root: URL, shots: [Shot]) throws {
    let base = root.appendingPathComponent("续选共享")
    let db = try Ratings(root.appendingPathComponent("position.sqlite"))
    let scope = "2026/2026-05-30"
    let state = LibraryCheckpoint(root: base.path, cursor: "1", total: 3, complete: true,
                                  lastSync: nil, excluded: [], aiExcluded: [])
    let photos = shots.enumerated().map { i, shot in
        let relative = i == 2 ? "2025/其他" : scope + (i == 0 ? "/上午" : "/下午")
        var remote = assemble([[relative, shot.main]], root: base.path)[0]
        remote.sharedRevision = i + 1
        remote.evidence = shot.evidence
        return remote
    }
    let mac = dir("/Mac/ImportPhotos")
    var local = assemble([["legacy", "别名.jpg"]], root: mac.path)[0]
    local.evidence = shots[1].evidence
    func browser() -> Browser {
        let b = Browser(db)
        b.root = base.path
        b.target = mac
        return b
    }
    func publish(_ b: Browser, _ rows: [Shot]) {
        b.showSharedInventory(state, photos: rows, groups: Dictionary(grouping: rows, by: \.date))
    }
    let first = browser()
    prefs.set(photos[1].id, forKey: first.lastKey)
    publish(first, photos)
    expect(first.folderPath == scope + "/下午" && first.current?.id == photos[1].id,
           "旧版只有路径时从已有索引恢复唯一所在目录")
    first.mac.photos = [local]
    db.present = [local.id]
    first.recount()
    first.selectFolder(scope)
    guard let selected = first.list.firstIndex(where: { $0.id == local.id }) else {
        throw TestError("本机副本未映射到原场次，实际为 " + first.list.map(\.id).joined(separator: ","))
    }
    first.select(selected)
    let second = browser()
    second.macLoading = true
    publish(second, photos)
    expect(second.folderPath == scope && second.list.count == 2 && second.current?.id == photos[1].id,
           "共享清单先到，按身份从异名的本机副本恢复同一张 NAS 照片，保留父目录")
    second.macLoading = false
    second.browseAllFolders()
    guard let same = second.list.firstIndex(where: { $0.id == photos[1].id }) else {
        throw TestError("全部范围缺少上次选片")
    }
    second.select(same)
    let all = browser()
    publish(all, photos)
    expect(all.folderPath.isEmpty && all.list.count == 3 && all.current?.id == photos[1].id,
           "明确选择全部时不推断文件夹")
    all.selectFolder(scope)
    guard let missingIndex = all.list.firstIndex(where: { $0.id == photos[1].id }) else {
        throw TestError("原目录缺少上次选片")
    }
    all.select(missingIndex)
    let missing = browser()
    publish(missing, [photos[0], photos[2]])
    expect(missing.folderPath == scope && missing.current?.id == photos[0].id, "当前照片移除后仍在上次目录")
    let removed = browser()
    publish(removed, [photos[2]])
    expect(removed.folderPath.isEmpty && removed.current?.id == photos[2].id, "目录失效后回到可用图库")
    print("PASS · 重启恢复上次父目录和照片身份，区分主动浏览全部和照片或目录已移除")

    let onlyLocal = root.appendingPathComponent("独立本机")
    let subfolder = onlyLocal.appendingPathComponent("晚场")
    try fm.createDirectory(at: subfolder, withIntermediateDirectories: true)
    for shot in shots {
        let folder = shot.id == shots[2].id ? onlyLocal : subfolder
        try fm.copyItem(at: file(shot.path(shot.main)), to: folder.appendingPathComponent(shot.main))
    }
    let localPath = onlyLocal.standardizedFileURL.resolvingSymlinksInPath().appendingPathComponent("晚场").path
    let selection = browser()
    publish(selection, photos)
    selection.loadMac(catalog: nil, roots: [onlyLocal])
    waitForPhotos(selection)
    selection.selectFolder(localPath)
    selection.select(1)
    let id = selection.current?.id
    let late = browser()
    late.loadMac(catalog: nil, roots: [onlyLocal])
    publish(late, photos)
    waitForPhotos(late)
    expect(id != nil && late.current?.id == id && late.folderPath == localPath && late.list.count == 2,
           "等待本机目录就绪，不用 NAS 首张覆盖原位置")
    let early = browser()
    early.loadMac(catalog: nil, roots: [onlyLocal])
    waitForPhotos(early)
    publish(early, photos)
    expect(early.current?.id == id && early.folderPath == localPath, "本机索引先到也能恢复")
    print("PASS · 本机与 NAS 索引两种加载顺序均恢复上次选片")
}
