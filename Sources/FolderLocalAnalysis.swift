#if LUMA2
import Foundation

// The browser owns the work. Switching folders or closing the task panel
// only changes what is displayed, never the snapshot selected for analysis.
final class FolderLocalAnalysis {
    let stop = StopFlag()
    private(set) var tasks: [GalleryTask]
    private let title: String

    init(_ modules: [String], title: String) {
        self.title = title
        let id = UUID().uuidString
        tasks = [TaskQueue.gemma, .face, .pose].filter { modules.contains($0.rawValue) }.map {
            GalleryTask(id: "local:folder:\(id):\($0.rawValue)", queue: $0, state: .waiting, node: "Mac", detail: title)
        }
    }

    func update(_ queue: TaskQueue, _ detail: String, _ state: GalleryTask.State = .active) {
        guard let i = tasks.firstIndex(where: { $0.queue == queue }) else { return }
        tasks[i].state = state
        tasks[i].detail = title + " · " + detail
    }
}

extension Browser {
    func cancelFolderLocalAI() {
        folderLocalAI?.stop.stop()
    }

    func runFolderLocalAI(_ photos: [Shot], modules: [String], title: String, nasFrames: Set<String> = []) {
        guard folderLocalAI == nil else { toast("已有本机文件夹分析任务，可在后台任务查看进度"); return }
        let work = FolderLocalAnalysis(modules, title: title)
        guard !singlePhoto, !photos.isEmpty, !work.tasks.isEmpty else { return }
        let access: AnalysisAccess
        do { access = try currentAnalysisAccess() }
        catch { toast(error.localizedDescription); return }
        let source = root, generation = analysisGeneration, inventory = macGeneration
        let previous = RatingSnapshot(db), service = semantic, settings = semantic.settings
        var managed = Set(mac.managedPhotos.map(\.cacheID))
        if sharedCheckpoint == nil && access.shared == nil { managed.formUnion(library.map(\.cacheID)) }
        let selected = photos.filter { shot in
            guard !shot.isVideo, shot.sharedRevision == nil, managed.contains(shot.cacheID), access.allows(shot),
                  shot.frameVersion.map(nasFrames.contains) != true else { return false }
            if let shared = access.shared, shot.folder == shared.root || shot.folder.hasPrefix(shared.root + "/") {
                return false
            }
            return true
        }
        guard !selected.isEmpty else { return }
        folderLocalAI = work
        let queues = work.tasks.map(\.queue)
        let flag = work.stop
        toast("本机文件夹分析已排队 · ⌘T 查看进度")
        DispatchQueue.global(qos: .utility).async { [self] in
            var summary = [String]()
            defer {
                let result = summary.joined(separator: " · ")
                DispatchQueue.main.async { [self] in
                    guard folderLocalAI === work else { return }
                    folderLocalAI = nil
                    if queues.contains(.face) { localFacesChanged() }
                    (workspace?.tool as? TaskWorkspace)?.update()
                    guard root == source else { return }
                    if semanticQuery != nil { rebuild(current?.id, at: index, preserveView: true) }
                    toast(flag.value ? "已停止本机文件夹分析，保留已完成结果" : "本机 · " + result)
                }
            }
            do {
                let authorized = { [self] in
                    try db.owner {
                        guard !flag.value, !singlePhoto, source == root, inventory == macGeneration,
                              generation == analysisGeneration, !clearingAnalysis, !transfers.busy,
                              sharedCheckpoint?.revoked != true else { return false }
                        return try currentAnalysisAccess() == access
                    }
                }
                let first = queues.first { !holds.holds($0) } ?? queues[0]
                // Wait only between photos. An authorization check may run
                // inside a SQLite transaction and must never block on pause.
                func wait(_ queue: TaskQueue) throws {
                    while !flag.value && holds.holds(queue) { Thread.sleep(forTimeInterval: 0.15) }
                    try flag.checkpoint()
                }
                try wait(first)
                let visible = RecycledCopies(directory: db.directory).visible(selected)
                var verified = [String: Shot](), ready = [Shot]()
                var failed = 0
                for (i, photo) in visible.enumerated() {
                    if photo.needsIdentity {
                        try wait(first)
                        guard try authorized() else { throw fault("图库或授权已变化，请重新选择文件夹") }
                        if i % 20 == 0 {
                            DispatchQueue.main.async { work.update(first, "核对照片 \(i + 1) / \(visible.count)") }
                        }
                        guard let resolved = try? photo.identifiedForAction(flag: flag, previous: previous) else {
                            failed += 1
                            continue
                        }
                        verified[photo.cacheID] = resolved
                    }
                    let shot = verified[photo.cacheID] ?? photo
                    guard let frame = shot.frameVersion else { failed += 1; continue }
                    if !nasFrames.contains(frame) { ready.append(shot) }
                }
                if !verified.isEmpty {
                    try db.owner {
                        guard try authorized() else { throw fault("图库或授权已变化，请重新选择文件夹") }
                        try installIdentities(verified)
                    }
                }
                if failed > 0 { summary.append("\(failed) 组原片无法核验") }
                guard !ready.isEmpty else {
                    if failed == 0 { summary.append("没有需要本机补齐的画面") }
                    return
                }
                let manager = try LocalAnalysis(db: Ratings(db.url), access: access, authorized: authorized,
                                                settings: settings, resources: service.resources)
                for queue in [first] + queues.filter({ $0 != first }) {
                    let module: LocalModule = queue == .gemma ? .semantic : queue == .face ? .face : .pose
                    try wait(queue)
                    guard try authorized() else { throw fault("图库或授权已变化，请重新选择文件夹") }
                    DispatchQueue.main.async { work.update(queue, module.rawValue + " · 核对覆盖") }
                    do {
                        let report = try manager.run(module, .retry, on: ready) { done, total in
                            if done == 1 || done % 10 == 0 || done == total {
                                DispatchQueue.main.async { work.update(queue, "\(module.rawValue) \(done) / \(total)") }
                            }
                            if done != total { try? wait(queue) }
                        }
                        let status = "\(module.rawValue) \(report.covered) / \(report.total)"
                        summary.append(status + (report.failed.isEmpty ? "" : "，失败 \(report.failed.count)"))
                        DispatchQueue.main.async { work.update(queue, status, report.failed.isEmpty ? .completed : .review) }
                    } catch {
                        guard try authorized() else { throw error }
                        let reason = module.rawValue + " · " + error.localizedDescription
                        summary.append(reason)
                        DispatchQueue.main.async { work.update(queue, reason, .review) }
                    }
                }
            } catch { summary.append(error.localizedDescription) }
        }
    }
}
#endif
