#if LUMA2
import AppKit

// A pending denial is effective locally even across a restart. Never persist
// a request to grant access: an offline Mac must not undo a newer NAS rule.
struct FolderAIRules {
    let root: String
    let service: String
    private var key: String { "folderAI." + service + ":" + root }
    var pending: Set<String> { Set(prefs.stringArray(forKey: key) ?? []) }

    // Mutations run on the main thread. Reads are also used by workers.
    func deny(_ path: String) {
        prefs.set(pending.union([path]).sorted(), forKey: key)
    }

    func acknowledge(_ folders: [String]) {
        let old = pending
        let remaining = old.subtracting(folders)
        if old != remaining { prefs.set(remaining.sorted(), forKey: key) }
    }

    private func aliasesKey(_ target: String) -> String { key + ".aliases:" + target }

    func remember(_ aliases: [String: [String]], target: String) {
        let name = aliasesKey(target)
        if (prefs.object(forKey: name) as? [String: [String]] ?? [:]) != aliases {
            prefs.set(aliases, forKey: name)
        }
    }

    func projected(_ folders: Set<String>, target: String) -> Set<String> {
        let rules = folders.union(pending)
        var paths = Set(rules.map { $0 == "." ? root : root + "/" + $0 })
        guard !rules.isEmpty, target.hasPrefix("/"), target != "/", target != root else { return paths }
        if rules.contains(".") { paths.insert(target); return paths }
        for folder in rules { paths.insert(target + "/" + folder) }
        if let aliases = prefs.object(forKey: aliasesKey(target)) as? [String: [String]] {
            for (folder, extra) in aliases where rules.excludingFolder(folder) != nil {
                paths.formUnion(extra.filter { $0.hasPrefix(target + "/") })
            }
        }
        return paths
    }

    // Called by the existing paired sync, before exchanging any derived data.
    // Each edit changes the token, so wait for a fresh protection page before
    // submitting the next one. A lost reply is safe to retry.
    func publishNext(_ device: LibraryDevice, state: LibraryCheckpoint, saved: SharedProtection) throws -> String? {
        guard state.root == root, state.ratingService == service, saved.service == service,
              saved.root == root, !saved.pending, let page = saved.page, device.serviceID == service,
              let folder = pending.subtracting(page.folders).sorted().first else { return nil }
        let reply = try device.call("folder.ai", ["folder": folder, "action": "exclude",
            "inventory": state.cursor, "token": page.token])
        return reply["state"] as? String ?? "invalid"
    }
}

extension Browser {
    var folderRules: FolderAIRules? {
        guard let state = sharedCheckpoint, state.root == root, let service = state.ratingService else { return nil }
        return FolderAIRules(root: root, service: service)
    }

    func refreshFolderRules() {
        guard let rules = folderRules, let state = sharedCheckpoint else { return }
        let paths = rules.projected(Set(state.aiExcluded), target: target.standardizedFileURL.path)
        if paths != sharedAIExcluded {
            sharedAIExcluded = paths
            peopleAccessChanged()
            needsDisplay = true
        }
    }

    func requestFolderSync() {
        if checkingProtection { pendingRatingCheck = true }
        else { pollPairedLibrary() }
    }

    func folderAIChanged(_ denied: Set<String>) {
        refreshFolderRules()
        if !denied.isEmpty {
            cancelFolderLocalAI()
            let directory = db.directory
            semantic.queue.async { [weak self] in
                do { try SAMPhotoCache.remove(in: directory, folders: denied) }
                catch { DispatchQueue.main.async { self?.toast(error.localizedDescription) } }
            }
        }
        scheduleSemanticAnalysis(preservingPhotoPose: true)
        if semanticQuery != nil { rebuild(current?.id) }
        needsDisplay = true
    }

    private func setLocalFolderAI(_ paths: Set<String>, deny: Bool) {
        let updated = deny ? localAIExcluded.union(paths) : localAIExcluded.subtracting(paths)
        prefs.set(updated.sorted(), forKey: "aiExcludedFolders")
        localAIExcluded = updated
        folderAIChanged(deny ? paths : [])
    }

    // Use the clicked key, not the union of descendants’ physical aliases.
    // In particular, a six-digit child never grants a year-wide exclusion.
    func folderAIBlocked(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        let physical = key.hasPrefix("/") ? key : root + "/" + key
        if aiExclusion(physical) != nil { return true }
        return localAIExcluded.contains { folder in
            guard let mapped = folderTree.locations.aiKey(for: folder) else { return false }
            return key == mapped || key.hasPrefix(mapped + "/")
        }
    }

    private func directLocalRules(_ scope: FolderAIScope) -> Set<String> {
        guard let key = scope.nas else { return scope.paths }
        return scope.paths.filter { folderTree.locations.aiKey(for: $0) == key }
    }

    func acknowledgeFolderRules(_ keys: Set<String>) {
        // Retire only an exact legacy rule that the user explicitly merged.
        // A parent acknowledgement must not consume a child's local rule.
        let matched = localAIExcluded.filter {
            guard let key = folderTree.locations.aiKey(for: $0) else { return false }
            return keys.contains(key)
        }
        guard !matched.isEmpty else { return }
        localAIExcluded.subtract(matched)
        prefs.set(localAIExcluded.sorted(), forKey: "aiExcludedFolders")
    }

    func mergeAddedAIRules() {
        var settings = LibrarySettings()
        guard let rules = folderRules, sharedCheckpoint?.revoked != true,
              settings.source == root, settings.destination == target.path else { return }
        let added = Set(settings.aiExclusions).subtracting(localAIExcluded)
        var merged = Set<String>()
        for path in added {
            guard let key = folderTree.locations.aiKey(for: path) else { continue }
            rules.deny(key)
            merged.insert(path)
        }
        guard !merged.isEmpty else { return }
        settings.aiExclusions.removeAll { merged.contains($0) }
        prefs.set(settings.aiExclusions, forKey: "aiExcludedFolders")
        folderAIChanged(sharedAIExcluded.union(merged))
        DispatchQueue.main.async { [weak self] in self?.requestFolderSync() }
    }

    func addFolderAIItems(to menu: NSMenu, key: String) {
        func item(_ title: String, _ action: String? = nil, _ symbol: String? = nil) {
            let entry = menu.addItem(withTitle: title, action: action == nil ? nil : #selector(folderAIAction(_:)),
                                     keyEquivalent: "")
            entry.target = self
            if let action { entry.representedObject = [key, action, root, target.path, folderRules?.service ?? ""] }
            if let symbol { entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        }
        guard let scope = folderTree.locations.aiScope(key) else {
            item("目录对应多个日期，无法整组操作")
            return
        }
        let paths = directLocalRules(scope)
        let protected = localAIExcluded.union(sharedAIExcluded)
        let inherited = protected.subtracting(paths)
        let paired = scope.nas != nil
        let suffix = paired ? " · 本机与 NAS" : " · 本机"
        if paired && (folderRules == nil || sharedCheckpoint?.revoked == true) {
            item("请先连接配对图库")
        } else if let nas = scope.nas, folderRules?.pending.contains(nas) == true {
            item("已在本机排除 · 重试同步到 NAS", "retry", "arrow.triangle.2.circlepath")
        } else if paths.contains(where: { inherited.excludingFolder($0) != nil }) {
            item("已由上级文件夹排除 AI", nil, "lock.fill")
        } else if folderAIBlocked(key) {
            if paired && !sharedAIExcluded.contains(root + "/" + key) {
                item("同步 AI 排除到 NAS", "exclude", "icloud.and.arrow.up")
            }
            item("取消 AI 排除" + suffix, "include", "lock.open")
        } else {
            item("排除 AI 分析" + suffix, "exclude", "lock")
            menu.addItem(.separator())
            item("提取语义索引", "gemma", "text.magnifyingglass")
            item("识别人脸", "face", "person.crop.rectangle")
            item("分析人体与姿势", "pose", "figure.stand")
            item("执行全部 AI 分析", "all", "sparkles")
        }
        if folderLocalAI != nil { item("停止正在运行的本机文件夹分析", "stop", "stop.circle") }
    }

    @objc private func folderAIAction(_ item: NSMenuItem) {
        guard let fields = item.representedObject as? [String], fields.count == 5,
              root == fields[2], target.path == fields[3], (folderRules?.service ?? "") == fields[4],
              let scope = folderTree.locations.aiScope(fields[0]) else { toast("目录已变化，请重新选择"); return }
        let key = fields[0], action = fields[1]
        if action == "stop" { cancelFolderLocalAI(); return }
        if action == "retry" { requestFolderSync(); toast("正在重试同步 AI 排除"); return }
        if action == "exclude" {
            if let nas = scope.nas {
                guard let rules = folderRules, sharedCheckpoint?.revoked != true else { toast("请先配对共享图库"); return }
                rules.deny(nas)
                folderAIChanged(scope.paths)
                toast("已在本机排除 AI · 等待 NAS 确认")
                requestFolderSync()
            } else {
                setLocalFolderAI(scope.paths, deny: true)
                toast("已排除此目录及子目录的 AI 分析")
            }
            return
        }
        if action == "include" {
            guard confirm("取消 AI 排除？", key + " 及其子目录将允许 AI 分析，独立的子目录排除仍保留。", "取消排除") else { return }
            if scope.nas == nil || !sharedAIExcluded.contains(root + "/" + key) {
                setLocalFolderAI(directLocalRules(scope), deny: false)
                toast("已取消本机 AI 排除")
            } else { submitFolderAI(scope, modules: []) }
            return
        }
        let modules = action == "all" ? ["gemma", "face", "pose"] : [action]
        let locations = folderTree.locations
        let nas = scope.nas == nil ? [] : combined.source.photos.filter { !$0.isVideo && locations.contains($0, in: key) }
        let local = mac.managedPhotos.filter { !$0.isVideo && locations.contains($0, in: key) }
            + (scope.nas == nil ? combined.source.photos.filter { !$0.isVideo && locations.contains($0, in: key) } : [])
        let frames = Set(nas.compactMap(\.frameVersion))
        let remainder = local.filter { shot in !frames.contains(shot.frameVersion ?? "") }
        guard !nas.isEmpty || !remainder.isEmpty else { toast("此文件夹没有可分析的照片"); return }
        let detail = [!nas.isEmpty ? "NAS 范围 \(nas.count) 组，获准的原片由计算节点读取。" : "",
                      !remainder.isEmpty ? "本机范围 \(remainder.count) 组，在本机分析，不上传原片。" : ""]
        guard confirm(item.title + "？", ([key] + detail.filter { !$0.isEmpty } +
            ["包含子目录和未评分照片，跳过已排除的副本和已有结果。"]).joined(separator: "\n"), "开始分析") else { return }
        if !nas.isEmpty { submitFolderAI(scope, modules: modules) }
        if !remainder.isEmpty {
            runFolderLocalAI(remainder, modules: modules, title: (key as NSString).lastPathComponent, nasFrames: frames)
        }
    }

    private func submitFolderAI(_ scope: FolderAIScope, modules: [String]) {
        guard let folder = scope.nas, let state = sharedCheckpoint, let rules = folderRules,
              state.revoked != true, state.complete, !singlePhoto else { toast("请先完成 NAS 图库同步"); return }
        let peer = ratingPeer, url = db.url, path = root, destination = target.path
        let include = modules.isEmpty
        let exclusions = localAIExcluded
        let unsynced = exclusions.subtracting(sharedAIExcluded)
        if !include && (folderAIBlocked(folder) ||
            unsynced.contains(where: { p in scope.paths.contains(where: { p == $0 || p.hasPrefix($0 + "/") || $0.hasPrefix(p + "/") }) })) {
            toast("范围内有本机 AI 排除，请先同步排除规则"); return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                guard let device = try peer(), device.serviceID == rules.service,
                      let saved = try SharedLibrary(url).protection(), !saved.pending,
                      saved.service == device.serviceID, saved.root == path, let page = saved.page,
                      state.aiExcluded.sorted() == page.folders.sorted(),
                      !rules.pending.contains(where: { $0 == folder || $0.hasPrefix(folder + "/") || folder.hasPrefix($0 + "/") }),
                      try peer()?.pairingID == device.pairingID,
                      db.owner({ root == path && target.path == destination && localAIExcluded == exclusions &&
                          sharedCheckpoint?.cursor == state.cursor && sharedCheckpoint?.revoked != true })
                else { throw fault("共享排除或图库已变化，请同步后重试") }
                var fields: [String: Any] = ["folder": folder, "action": include ? "include" : "analyze",
                                            "token": page.token, "inventory": state.cursor]
                if !include { fields["modules"] = modules }
                let result = try device.call("folder.ai", fields)
                let status = result["state"] as? String
                guard status == "ok" else {
                    switch status {
                    case "parent": throw fault("上级文件夹已排除 AI")
                    case "excluded": throw fault("该目录已排除 AI")
                    case "disabled": throw fault("NAS 未启用所选分析模块")
                    case "inventory", "changed": throw fault("共享图库已变化，请同步后重试")
                    default: throw fault("NAS 未接受请求，请检查连接和服务版本")
                    }
                }
                let counts = result["counts"] as? [String: Int] ?? [:]
                let disabled = result["disabled"] as? [String] ?? []
                DispatchQueue.main.async { [self] in
                    guard root == path, target.path == destination, folderRules?.service == rules.service else { return }
                    if include {
                        if localAIExcluded == exclusions { setLocalFolderAI(directLocalRules(scope), deny: false) }
                        toast("NAS 已取消排除 · 正在同步")
                        requestFolderSync()
                    } else {
                        let names = ["gemma": "语义", "face": "人脸", "pose": "姿势"]
                        let detail = modules.map { (names[$0] ?? $0) + (disabled.contains($0) ? "未启用" : " \(counts[$0] ?? 0) 项") }
                        toast("NAS 新增或优先处理 · " + detail.joined(separator: " · "))
                        (workspace?.tool as? TaskWorkspace)?.refresh()
                    }
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    toast(error.localizedDescription)
                    requestFolderSync()
                }
            }
        }
    }
}
#endif
