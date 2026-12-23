import SwiftUI

// One token per user action. A delayed check cannot publish into a new
// workspace or complete a newer request after the user presses Esc.
final class SemanticWorkspace: ObservableObject, WorkspaceTool {
    private let onClose: (StopFlag?) -> Void
    private var closed = false
    private(set) var pending: StopFlag?

    init(onClose: @escaping (StopFlag?) -> Void) { self.onClose = onClose }

    #if LUMA2
    // A newly opened page must count after a previous page's confirmed clear.
    private static let cacheQueue = DispatchQueue(label: "Luma.SAMPhotoCache.management", qos: .utility)
    private var usageRequest: UUID?
    @Published private(set) var poseCache: (summary: String, canClear: Bool)?

    func refreshPoseCache(in directory: URL) {
        guard !closed else { return }
        let request = UUID()
        usageRequest = request
        poseCache = nil
        Self.cacheQueue.async {
            let usage = try? SAMPhotoCache.usage(in: directory)
            DispatchQueue.main.async { [weak self] in
                guard let self, !closed, usageRequest == request else { return }
                guard let usage else {
                    poseCache = ("无法读取缓存用量", true)
                    return
                }
                let size = usage.bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: usage.bytes, countStyle: .file)
                poseCache = ("\(usage.people) 份人物网格 · \(size)", usage.bytes > 0)
            }
        }
    }

    func clearPoseCache(in browser: Browser, completion: @escaping (Result<Void, Error>) -> Void) {
        guard !closed, browser.workspace?.tool === self else { return }
        guard poseCache?.canClear == true, !browser.clearingPoseCache, !browser.clearingAnalysis, pending == nil else {
            return completion(.failure(fault("请核对白模缓存用量后重试")))
        }
        guard !browser.convertingPose, browser.guidedPreview == nil else {
            return completion(.failure(fault("请在照片转白模结束后清除缓存")))
        }
        let directory = browser.db.directory
        browser.clearingPoseCache = true
        usageRequest = nil
        poseCache = nil
        Self.cacheQueue.async {
            let result = Result { try SAMPhotoCache.clear(in: directory) }
            DispatchQueue.main.async { [weak self] in
                browser.clearingPoseCache = false
                guard let self, !closed else { return }
                refreshPoseCache(in: directory)
                completion(result)
            }
        }
    }
    #endif

    func begin() throws -> StopFlag {
        guard !closed, pending == nil else { throw fault("请等待当前操作完成") }
        let flag = StopFlag()
        pending = flag
        return flag
    }

    func finish(_ flag: StopFlag) -> Bool {
        guard !closed, pending === flag else { return false }
        pending = nil
        return !flag.value
    }

    func cancel() {
        pending?.stop()
        pending = nil
    }

    func stop() {
        guard !closed else { return }
        closed = true
        let previous = pending
        cancel()
        onClose(previous)
    }
}

extension Browser {
    func stopSemanticAnalysis(preservingPhotoPose: Bool = false) {
        analysisGeneration = UUID()
        if !preservingPhotoPose { photoPoseGeneration = UUID() }
        faceErrors.removeAll()
        modelReview = nil
        comparingModels = false
        NotificationCenter.default.post(name: .cosHistoryInvalidated, object: nil)
        inspection = nil
        semanticTask?.stop()
        semanticTask = nil
        semantic.cancel()
    }

    func clearLocalAnalysis(_ completion: @escaping (Result<Void, Error>) -> Void) {
        guard !clearingAnalysis, sharedSync == nil, !transfers.busy else {
            completion(.failure(fault("请等待当前任务完成")))
            return
        }
        clearingAnalysis = true
        stopSemanticAnalysis()
        analysisExpiry?.invalidate()
        if semanticQuery != nil { rebuild() }
        let service = semantic
        service.queue.async {
            let result = Result {
                try service.pauseAndClear()
                #if LUMA2
                // Shared policy also calls pauseAndClear(). Only an explicit
                // local clear includes this Mac's manual SAM comparisons.
                try SAMPhotoCache.clear(in: service.directory)
                #endif
            }
            DispatchQueue.main.async { [self] in
                clearingAnalysis = false
                #if LUMA2
                (workspace?.tool as? SemanticWorkspace)?.refreshPoseCache(in: db.directory)
                #endif
                if semanticQuery != nil { rebuild() }
                completion(result)
            }
        }
    }

    func scheduleSemanticAnalysis(prioritize: Bool = false, preservingPhotoPose: Bool = false) {
        #if !LUMA_PREVIEW
        stopSemanticAnalysis(preservingPhotoPose: preservingPhotoPose)
        guard !clearingAnalysis, sharedSync == nil, !transfers.busy else { return }
        var scanned = mac.scannedRoots
        if scannedSource == root { scanned.insert(root) }
        let verifiedRoots = scanned
        let settings = semantic.settings
        let service = semantic, source = combined.photos
        let visible = selectionPhotos
        let scope = SearchScope(self), present = db.present, connected = online, url = db.url
        let flag = StopFlag()
        semanticTask = flag
        let policy = Result { (try currentAnalysisAccess(), try SharedLibrary(db.url).protection()) }
        service.queue.async {
            do {
                try flag.checkpoint()
                let (access, protection) = try policy.get()
                let lifecycle = AnalysisLifecycle(directory: service.directory)
                guard settings != nil || SemanticIndex.exists(in: service.directory) ||
                    fm.fileExists(atPath: lifecycle.versions.path) else { return }
                let (inventory, expiry) = try lifecycle.reconcile(source, access: access, protection: protection, scanned: verifiedRoots)
                DispatchQueue.main.async { [weak self] in
                    guard let self, !flag.value else { return }
                    self.analysisExpiry?.invalidate()
                    if let expiry {
                        let timer = Timer(fire: expiry, interval: 0, repeats: false) { [weak self] _ in
                            self?.scheduleSemanticAnalysis()
                        }
                        self.analysisExpiry = timer
                        RunLoop.main.add(timer, forMode: .common)
                    }
                }
                try flag.checkpoint()
                guard let settings, !settings.paused else { return }
                let selection = prioritize ? try scope.withPeople(from: url).run(visible, keep: nil, flag: flag, access: access)?.photos ?? [] : []
                let offline = connected ? [] : Set(inventory.lazy.map(\.id).filter { !present.contains($0) })
                _ = try service.launch(inventory, access: access, priority: Set(selection.map(\.id)),
                                       offline: offline, flag: flag)
            } catch {
                DispatchQueue.main.async { [weak self] in
                    if !flag.value { self?.toast(error.localizedDescription) }
                }
            }
        }
        #endif
    }

    func semanticPanel() {
        #if LUMA2
        // Opening a workspace normally cancels the selected photo's conversion.
        guard !convertingPose else { return toast("正在转换白模，请稍后再打开管理页") }
        #endif
        let page = SemanticWorkspace { [weak self] task in
            guard let self else { return }
            if let task, self.semanticTask === task, self.comparingModels { self.scheduleSemanticAnalysis() }
            if self.semanticQuery != nil {
                if self.semantic.settings == nil { self.semanticQuery = nil }
                self.rebuild(self.current?.id)
            }
            self.searchSession?.update()
        }
        openWorkspace("离线语义搜索", tool: page, SemanticPanel(browser: self, page: page))
        #if LUMA2
        page.refreshPoseCache(in: db.directory)
        #endif
    }
}

private extension SemanticProfile {
    var label: String {
        switch self {
        case .original: return "Base 224"
        case .large: return "Base 256"
        case .large16: return "Large 256"
        case .gemma560: return "EmbeddingGemma 2 · 560"
        }
    }

    var size: String {
        switch self {
        case .gemma560: return "1.53 GB"
        case .large16: return "3.56 GB"
        case .original, .large: return "1.54 GB"
        }
    }
}

private struct SemanticPanel: View {
    let browser: Browser
    @ObservedObject var page: SemanticWorkspace
    @State private var settings: SemanticSettings?
    @State private var setup: SemanticSetup
    @State private var access: AnalysisAccess?
    @State private var accessIssue = ""
    @State private var issue = ""
    @State private var activity = ""
    @State private var validating = false
    @State private var showModules = false
    @State private var description = ""

    init(browser: Browser, page: SemanticWorkspace) {
        self.browser = browser
        self.page = page
        let current = browser.semantic.settings
        _settings = State(initialValue: current)
        var choices = SemanticSetup(current: current)
        if let trial = browser.modelReview, trial.current.installation == current?.installation {
            choices.profile = trial.candidate.installation.profile
            choices.select(root: trial.candidate.installation.runtime)
        }
        _setup = State(initialValue: choices)
    }

    private var open: Bool { browser.workspace?.tool === page }

    private func refreshAccess() {
        do {
            access = try browser.currentAnalysisAccess()
            accessIssue = ""
        } catch {
            access = nil
            accessIssue = error.localizedDescription
        }
    }

    private func checkedAccess() throws -> AnalysisAccess {
        guard open, !browser.clearingAnalysis, !browser.transfers.busy, browser.sharedSync == nil
        else { throw fault("请等待传输、清理或同步完成") }
        let current = try browser.currentAnalysisAccess()
        guard current == access else {
            access = current
            throw fault("AI 排除范围已变化，请核对后重新操作")
        }
        guard browser.semantic.settings == settings else {
            reload()
            throw fault("本机模型配置已变化，请核对后重新操作")
        }
        return current
    }

    private func reload() {
        let latest = browser.semantic.settings
        if latest?.installation != settings?.installation { setup = SemanticSetup(current: latest) }
        settings = latest
        browser.searchSession?.update()
        refreshAccess()
    }

    private func save(_ value: SemanticSettings?) {
        do {
            guard open, browser.semantic.settings == settings else {
                reload()
                throw fault("本机模型设置已变化，请核对后重试")
            }
            if let value, !value.paused { try checkedAccess().checkRuntime(value.runtime) }
            try browser.semantic.configure(value)
            reload()
            issue = ""
            browser.scheduleSemanticAnalysis()
        } catch { issue = error.localizedDescription }
    }

    private func toggle(_ key: WritableKeyPath<SemanticSettings, Bool>) -> Binding<Bool> {
        Binding(get: { settings?[keyPath: key] ?? false }, set: { value in
            var updated = settings
            updated?[keyPath: key] = value
            save(updated)
        })
    }

    private func sharedCleanup() {
        guard let device = try? MacDevice.saved() else { issue = "请先配对共享服务"; return }
        validating = true
        DispatchQueue.global(qos: .utility).async {
            let response = Result {
                var devices = [[String: String]]()
                var after: Int?
                repeat {
                    let page = try device.call("protection.status", ["after": after ?? 0])
                    guard let rows = page["devices"] as? [[String: String]] else { throw DeviceFailure.connection }
                    devices += rows
                    after = page["more"] as? Int
                } while after != nil
                return devices
            }
            DispatchQueue.main.async {
                guard open else { return }
                validating = false
                do {
                    let devices = try response.get()
                    let states = ["processed": "已处理", "pending": "待同步（可能离线）", "revoked": "已撤销 · 未确认擦除"]
                    let rows = devices.map { ($0["name"] ?? "") + " · " + (states[$0["cleanup"] ?? ""] ?? "未知") }
                    var body = "上次保护记录的处理情况\n" + rows.joined(separator: "\n")
                        + "\n\n清除本机和其他配对设备的全部语义向量、人脸特征与坐标、姿势估计、索引和画面摘要，并暂停分析。保留评分、人工标注、相册和浏览预览。离线设备下次连接后才会处理。"
                    #if LUMA2
                    body += "\n各台 Mac 上手动生成的白模缓存会保留。"
                    #endif
                    guard browser.confirm("共享 AI 清理", body, "清除所有设备的分析") else { return }
                    validating = true
                    browser.refreshProtection(device, clear: true) { result in
                        guard open else { return }
                        validating = false
                        reload()
                        do {
                            try result.get()
                            issue = "本机清理完成。再次打开共享清理可查看各设备回执。"
                        } catch { issue = error.localizedDescription }
                    }
                } catch { issue = error.localizedDescription }
            }
        }
    }

    private func choose() {
        let title = "选择 \(setup.profile.label) 环境根目录（含 .venv 和 model）"
        guard let root = browser.folderPanel(title), open else { return }
        do {
            guard try root.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
            else { throw fault("请选择本机磁盘上的模型环境") }
            try checkedAccess().checkRuntime(root)
            setup.select(root: root)
            issue = ""
        } catch { issue = error.localizedDescription }
    }

    private func finish(_ flag: StopFlag) -> Bool {
        guard open, page.pending === flag else { return false }
        activity = ""
        guard page.finish(flag) else {
            reload()
            issue = "任务已停止，当前模型未更改。"
            return false
        }
        return true
    }

    private func cancel() {
        let task = page.pending
        page.cancel()
        activity = ""
        if let task, browser.semanticTask === task, browser.comparingModels {
            browser.scheduleSemanticAnalysis()
        }
        reload()
        issue = "已取消。"
    }

    private func enable(_ operation: SemanticSetup.Operation) {
        do {
            let policy = try checkedAccess()
            let current = settings
            guard (current == nil || operation.target.profile == .gemma560), setup.selection == operation.target else {
                throw fault("选择的模型已变化，请重新核对")
            }
            try policy.checkRuntime(operation.target.runtime)
            let service = browser.semantic
            let flag = try page.begin()
            issue = ""
            activity = operation.downloads ? "正在从配对 NAS 下载 Large 256 并校验…" : "正在本机核验文件摘要、依赖和图文编码…"
            service.queue.async {
                let probe = Result {
                    try flag.checkpoint()
                    return try operation.verify(resources: service.resources, access: policy, flag: flag)
                }
                DispatchQueue.main.async {
                    guard finish(flag) else { return }
                    do {
                        try probe.get().enable(service, access: checkedAccess(), replacing: current)
                        reload()
                        browser.scheduleSemanticAnalysis()
                    } catch { issue = error.localizedDescription }
                }
            }
        } catch { issue = error.localizedDescription }
    }

    private func compare(_ candidate: SemanticInstallation) {
        do {
            let policy = try checkedAccess()
            guard let settings, !settings.paused, settings.profile != candidate.profile else {
                throw fault("请继续分析并选择另一模型")
            }
            let query = description.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { throw fault("请输入比较用的画面描述") }
            let sample = Array(browser.list.lazy.filter {
                policy.allows($0) && (browser.online || browser.db.present.contains($0.id))
            }.prefix(24))
            guard !sample.isEmpty else { throw fault("请先筛选在线且允许分析的样本") }
            try policy.checkRuntime(candidate.runtime)
            let flag = try page.begin()
            browser.stopSemanticAnalysis()
            browser.semanticTask = flag
            browser.comparingModels = true
            issue = ""
            activity = "正在比较 \(sample.count) 张照片，当前使用的模型保持不变…"
            let service = browser.semantic
            service.queue.async {
                let result = Result {
                    try service.compare(sample, query: query, runtime: candidate.runtime, profile: candidate.profile,
                                        access: policy, flag: flag)
                }
                DispatchQueue.main.async {
                    guard finish(flag), browser.semanticTask === flag else { return }
                    browser.scheduleSemanticAnalysis()
                    do {
                        let trial = try result.get()
                        guard try checkedAccess() == policy else { throw fault("授权已变化，请重新比较") }
                        browser.modelReview = trial
                    } catch { issue = error.localizedDescription }
                }
            }
        } catch { issue = error.localizedDescription }
    }

    private func switchModel(_ trial: ModelComparison?, target: SemanticInstallation) {
        do {
            let policy = try checkedAccess()
            let service = browser.semantic
            let generation = browser.analysisGeneration
            let flag = try page.begin()
            issue = ""
            activity = "正在核验 \(target.profile.label) 的环境和索引…"
            service.queue.async {
                let authorized = { try browser.analysisAllowed(policy, generation, flag) }
                let result = Result {
                    if let trial { try service.activate(trial, access: policy, authorized: authorized) }
                    else { try service.rollback(access: policy, authorized: authorized) }
                }
                DispatchQueue.main.async {
                    guard finish(flag) else { return }
                    do {
                        try result.get()
                        reload()
                        browser.scheduleSemanticAnalysis()
                    } catch { issue = error.localizedDescription }
                }
            }
        } catch { issue = error.localizedDescription }
    }

    private func summary(_ sample: ModelComparison.Sample) -> some View {
        let top = sample.photos.prefix(5).map(\.main).joined(separator: "、")
        return Text(sample.installation.profile.title + String(format: " · 查询 %.1f ms · ", sample.queryMS) + top)
            .lineLimit(1).help(sample.photos.map(\.id).joined(separator: "\n"))
    }

    private func environmentPath(_ url: URL) -> some View {
        Text((url.path as NSString).abbreviatingWithTildeInPath)
            .font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).help(url.path)
    }

    private func details(_ profile: SemanticProfile) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(profile == .gemma560 ? profile.title : "SigLIP 2 " + profile.title).font(.title2.bold())
            Text("模型约 \(profile.size) · \(profile.dimensions) 维 · 每张向量 \(profile.byteCount / 1024) KiB")
            Text("Apple 芯片 Mac · Python 3.11 · PyTorch 2.11 · Apache-2.0")
                .font(.callout).foregroundStyle(.secondary)
            if profile == .gemma560 {
                Text("每张最多 560 个视觉 token。单项中文短词使用检索前缀，组合描述保留原文。")
                    .font(.callout).foregroundStyle(.secondary)
                Text("文字、图片和角色参考均由本机 Gemma 处理。角色候选按相关性排序，需人工核对。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var selection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if setup.profiles.count > 1 {
                Picker("模型版本", selection: Binding(get: { setup.profile }, set: { setup.profile = $0; issue = "" })) {
                    ForEach(setup.profiles, id: \.self) { profile in
                        Text(profile.label).tag(profile)
                    }
                }.pickerStyle(.segmented).labelsHidden()
            }
            details(setup.profile)
            HStack {
                Text("本机运行环境").font(.headline)
                Spacer()
                Button(setup.selection == nil ? "选择目录…" : "更换目录…") { choose() }
            }
            if let installation = setup.selection {
                environmentPath(installation.runtime)
                if setup.operation == nil {
                    Text("缺少 .venv/bin/python 或 model 文件夹。请补齐本机环境或更换目录。")
                        .foregroundStyle(.orange)
                }
            } else {
                Text("选择包含 .venv/bin/python 和 model 的本机目录。")
                    .foregroundStyle(.secondary)
                if settings == nil && setup.profile == .shared {
                    Text("已配对 NAS 时，也可以先选仅含 .venv 的环境，再选择下载。").font(.callout)
                }
            }
        }
    }

    private var firstUse: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("选择离线模型").font(.title.bold())
            selection
            Divider()
            if let operation = setup.operation {
                if operation.downloads {
                    Text("将从已配对的 NAS 下载约 3.56 GB 到此目录，并启用 Large 256 共享索引同步。")
                } else {
                    Text("启用时会在本机核验模型文件的 SHA-256、依赖和图文编码，不会下载模型。")
                }
                Text("点击启用即确认你有权使用该模型，并信任上方目录中的 Python 运行环境。")
                    .foregroundStyle(.secondary)
                Button(operation.downloads ? "从 NAS 下载并启用 Large 256" : "信任并启用 " + setup.profile.label) {
                    enable(operation)
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(access == nil)
            } else {
                Text("选择环境后才可以启用。当前不会运行 Python 或开始分析。")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var scope: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("分析范围", systemImage: "folder").font(.headline)
            Text("启用后，后台会处理本机和已连接图库中允许分析的现有与新增照片。离线来源重新连接后再补齐。")
            #if LUMA2
            Text("照片和查询只在本机处理。可在「图库 → 同步本机 AI 结果」单独选择共享 Gemma 向量。").foregroundStyle(.secondary)
            #else
            Text("照片和查询只在本机处理。只有 Large 256 可同步 NAS 语义索引。").foregroundStyle(.secondary)
            #endif
            Divider()
            HStack {
                Text("AI 排除文件夹").font(.headline)
                Spacer()
                Button("刷新") { refreshAccess() }.controlSize(.small)
            }
            if let access {
                let paths = access.folders.sorted()
                if paths.isEmpty {
                    Text("当前未设置 AI 排除文件夹。")
                } else {
                    Text("已排除 \(paths.count) 个目录及其子目录").foregroundStyle(.secondary)
                    ForEach(paths, id: \.self) { path in
                        Text((path as NSString).abbreviatingWithTildeInPath)
                            .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if !accessIssue.isEmpty {
                Text(accessIssue).foregroundStyle(.orange)
            }
            Text("需要更改范围时，请先到「图库 → AI 排除文件夹」调整。")
                .font(.callout).foregroundStyle(.secondary)
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func versions(_ settings: SemanticSettings) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("其他本机模型").font(.title3.bold())
            selection
            if let operation = setup.operation, operation.target.profile == .gemma560 {
                Text("信任上方环境并确认有权使用后即可独立切换。保留旧索引和暂停设置，逐步建立新索引。未完成的照片暂不参与语义检索。")
                    .font(.callout).foregroundStyle(.secondary)
                Button("信任并切换到 EmbeddingGemma 2 · 560") { enable(operation) }
                    .buttonStyle(.borderedProminent).disabled(access == nil)
                Divider()
                Text("可选对比").font(.headline)
            }
            Text("按同一描述比较当前列表前 24 张可用照片。确认有使用权并信任所选环境后再开始。比较会为两个版本分别建立样本索引，不会自动切换。")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                TextField("比较用的画面描述", text: $description)
                Button("比较 " + setup.profile.label) {
                    if case .local(let candidate) = setup.operation { compare(candidate) }
                }
                .disabled(settings.paused || access == nil || setup.operation == nil ||
                          description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if settings.paused {
                Text("分析已暂停，点「继续」后可比较。").foregroundStyle(.secondary)
            }
            if let trial = browser.modelReview, setup.selection == trial.candidate.installation {
                let candidate = trial.candidate.installation
                Text("「\(trial.query)」· 同批 \(trial.current.photos.count) 张 · 前五名").lineLimit(1)
                summary(trial.current)
                summary(trial.candidate)
                environmentPath(candidate.runtime)
                Button("切换到 " + candidate.profile.label) { switchModel(trial, target: candidate) }
                    .buttonStyle(.borderedProminent).disabled(access == nil)
            }
            if let previous = settings.previous {
                Divider()
                Button("回退到 " + previous.profile.label) { switchModel(nil, target: previous) }.disabled(access == nil)
                environmentPath(previous.runtime)
            }
            if settings.previous != nil || (browser.modelReview != nil && setup.selection == browser.modelReview?.candidate.installation) {
                Text("切换和回退会重新校验环境，保留原版索引，并按现有分析设置补齐新版本。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func active(_ settings: SemanticSettings) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            details(settings.profile)
            environmentPath(settings.runtime)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let current = (try? browser.semantic.progress()) ?? SemanticProgress()
                let p = current.profile == settings.profile ? current : SemanticProgress()
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(settings.paused ? "已暂停" : p.state) · 索引覆盖 \(p.completed)/\(p.total) · 复用 \(p.reused)")
                    ProgressView(value: Double(p.completed + p.failed + p.offline), total: Double(max(1, p.total)))
                    Text("未分析 \(p.total - p.completed) · 其中离线 \(p.offline) · 失败 \(p.failed)")
                    if !p.issue.isEmpty { Text(p.issue).foregroundStyle(.orange).lineLimit(2).help(p.issue) }
                }
            }
            HStack {
                Button(settings.paused ? "继续" : "暂停") {
                    var new = settings
                    new.paused.toggle()
                    save(new)
                }.buttonStyle(.borderedProminent)
                Button("优先分析当前范围") { browser.scheduleSemanticAnalysis(prioritize: true) }
                    .disabled(settings.paused || access == nil)
                Button("重试未分析项") { browser.scheduleSemanticAnalysis() }.disabled(settings.paused || access == nil)
                Spacer()
                Button("停用") { save(nil) }
            }
            if settings.profile == .shared {
                Toggle("随共享图库同步 NAS 语义索引", isOn: Binding(
                    get: { settings.syncEnabled }, set: { enabled in
                        var updated = settings
                        updated.mirrorNAS = enabled
                        save(updated)
                    }))
                if settings.syncEnabled {
                    let checkpoint = try? SemanticIndex(directory: browser.semantic.directory).mirrorState()
                    Text("上次完成语义同步 " + (checkpoint?.lastSync?.formatted(date: .numeric, time: .shortened) ?? "尚未完成")
                         + (checkpoint?.complete == false ? " · 待续传" : ""))
                }
            } else {
                #if LUMA2
                if settings.profile == .gemma560 {
                    Text("要交换已授权的 Gemma 向量，请用「图库 → 同步本机 AI 结果…」。").foregroundStyle(.secondary)
                } else { Text("此版本只使用本机索引。").foregroundStyle(.secondary) }
                #else
                Text("此版本只使用本机索引。").foregroundStyle(.secondary)
                #endif
            }
            Toggle("电池供电时仍分析", isOn: toggle(\.allowBattery))
            Toggle("退出 Luma 后继续本轮分析", isOn: toggle(\.continueAfterExit))
            Divider().padding(.vertical, 4)
            if settings.profile == .gemma560 {
                DisclosureGroup("旧模型比较与手动回退") { versions(settings).padding(.top, 10) }
            } else {
                versions(settings)
            }
        }
    }

    private var management: some View {
        HStack {
            Button("模块与范围…") { showModules = true }
                .sheet(isPresented: $showModules, onDismiss: { reload() }) { LocalAnalysisPanel(browser: browser) }
            Button("清除本机分析…") {
                #if LUMA2
                let pose = "姿势估计、照片转白模的识别与网格缓存"
                #else
                let pose = "姿势估计"
                #endif
                guard browser.confirm("暂停分析并立即清除？",
                    "清除本机所有语义向量、人脸特征与坐标、\(pose)、索引和分析画面摘要，含回收站保留期内的结果。保留原片、浏览预览、相册和人工标注。继续分析后可重建。", "清除本机分析") else { return }
                validating = true
                browser.clearLocalAnalysis { result in
                    guard open else { return }
                    validating = false
                    reload()
                    do { try result.get(); issue = "已清除本机分析。其他设备未更改。" }
                    catch { issue = error.localizedDescription }
                }
            }
            if browser.sharedCheckpoint != nil { Button("共享清理…") { sharedCleanup() } }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                HStack(alignment: .top, spacing: 28) {
                    Group {
                        if let settings { active(settings) }
                        else { firstUse }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                    scope.frame(width: 300, alignment: .leading)
                }
                .frame(maxWidth: 1010, alignment: .leading)
                .padding(.horizontal, 36).padding(.vertical, 26)
                .frame(maxWidth: .infinity)
            }.disabled(validating || !activity.isEmpty)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                #if LUMA2
                HStack {
                    Text("白模缓存").font(.headline)
                    Text(page.poseCache?.summary ?? (browser.clearingPoseCache ? "正在清除…" : "正在统计…"))
                        .monospacedDigit().foregroundStyle(.secondary)
                    Button("清除白模缓存…") {
                        guard browser.confirm("清除本机白模缓存？",
                            "仅删除「照片转白模」的识别结果和人物网格。保留原片、其他分析结果和设置。下次查看时会重新生成。",
                            "清除白模缓存") else { return }
                        issue = ""
                        page.clearPoseCache(in: browser) { result in
                            do { try result.get(); issue = "仅清除了本机白模缓存。" }
                            catch { issue = error.localizedDescription }
                        }
                    }.disabled(validating || !activity.isEmpty || page.poseCache?.canClear != true)
                }
                #endif
                if !issue.isEmpty { Text(issue).foregroundStyle(.orange).lineLimit(3).help(issue) }
                HStack {
                    if !activity.isEmpty {
                        ProgressView().controlSize(.small)
                        Text(activity)
                        Button("取消") { cancel() }
                    } else {
                        management.disabled(validating)
                        if validating { ProgressView().controlSize(.small) }
                    }
                    Spacer()
                    Button(activity.isEmpty ? "完成" : "取消并返回") { browser.closeWorkspace() }
                        .keyboardShortcut(.cancelAction)
                }
            }.padding(.horizontal, 24).padding(.vertical, 14)
        }.onAppear { refreshAccess() }
    }
}
