import SwiftUI

extension Browser {
    // Call from a background analysis queue, including immediately before committing.
    nonisolated func analysisAllowed(_ access: AnalysisAccess, _ generation: UUID, _ stop: StopFlag) throws -> Bool {
        try DispatchQueue.main.sync {
            guard !stop.value, generation == self.analysisGeneration,
                  !self.clearingAnalysis, !self.transfers.busy else { return false }
            return try self.currentAnalysisAccess() == access
        }
    }
}

struct LocalAnalysisPanel: View {
    let browser: Browser
    @Environment(\.dismiss) private var dismiss
    @State private var module = LocalModule.pose
    @State private var entireLibrary = false
    @State private var report: LocalAnalysis.Report?
    @State private var notice = ""
    @State private var progress = 0.0
    @State private var stop: StopFlag?

    private var sharedBackfill: Bool {
        #if LUMA2
        entireLibrary && module == .semantic
        #else
        false
        #endif
    }

    private func run(_ action: LocalAnalysis.Action) {
        do {
            guard !browser.transfers.busy, !browser.clearingAnalysis, browser.sharedSync == nil else { throw fault("请等待传输、同步或清理结束") }
            let access = try browser.currentAnalysisAccess()
            let service = browser.semantic, url = browser.db.url
            let photos = entireLibrary ? browser.combined.photos : browser.list
            let module = module
            let computing = action == .retry || action == .rebuild
            switch action.prompt(for: module) {
            case .none, .faceEnvironment: break // Validated by LocalAnalysis before reading a frame.
            case .confirm:
                let message = [
                    (entireLibrary ? "全库" : "当前列表") + " · 仅处理已核验且允许分析的画面，其他副本共享结果。",
                    module.dependencies,
                    module == .semantic && action == .clear ? "同时暂停后台语义分析，继续后可重新建库。" : nil,
                    action == .rebuild ? "语义重建会先清理选定范围的本机向量。其他模块重新计算。" : nil,
                    "保留原片、评分和人工标注。实验功能尚未完成人工盲评。"
                ].compactMap { $0 }.joined(separator: "\n")
                guard browser.confirm(module.rawValue + (computing ? " · 本机分析" : " · 本机清理"),
                                      message, "确认") else { return }
                if module == .semantic {
                    if action == .clear, var settings = service.settings {
                        settings.paused = true
                        try service.configure(settings)
                    }
                    browser.stopSemanticAnalysis()
                }
            }
            let flag = StopFlag(), generation = browser.analysisGeneration
            let settings = service.settings
            stop = flag
            report = nil
            notice = "正在核对范围…"
            progress = 0
            service.queries.async {
                let result = Result {
                    let manager = try LocalAnalysis(db: Ratings(url), access: access, authorized: {
                        try browser.analysisAllowed(access, generation, flag)
                    }, settings: settings, resources: service.resources)
                    return try manager.run(module, action, on: photos) { done, total in
                        guard done % 100 == 0 || done == total || total < 100 else { return }
                        DispatchQueue.main.async {
                            guard !flag.value else { return }
                            notice = "已处理 \(done) / \(total)"
                            progress = Double(done) / Double(total)
                        }
                    }
                }
                DispatchQueue.main.async {
                    stop = nil
                    #if LUMA2
                    if module == .face && action != .status { browser.localFacesChanged() }
                    #endif
                    guard !flag.value else { notice = "已停止"; return }
                    do {
                        guard browser.analysisGeneration == generation,
                              try browser.currentAnalysisAccess() == access else { throw fault("范围已变化，请刷新") }
                        report = try result.get()
                        notice = ""
                    } catch { notice = error.localizedDescription }
                }
            }
        } catch { notice = error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("本机模块管理 · 实验").font(.headline)
            #if LUMA2
            Text("这里的任务仅在本机运行。要给计算节点派单，请打开「后台任务 → NAS 分析与派单」。")
            #else
            Text("仅在此 Mac 运行。NAS 与工作节点只派发语义任务，进度和重试请在 Web 查看。")
            #endif
            Picker("模块", selection: $module) {
                ForEach(LocalModule.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).disabled(stop != nil)
            Picker("范围", selection: $entireLibrary) {
                Text("当前列表").tag(false)
                Text("全库").tag(true)
            }.pickerStyle(.segmented).disabled(stop != nil)
            Text(module.dependencies).foregroundStyle(.secondary)
            if module == .cos { Text("覆盖仅计本轮核对过的画面。重新检查时按最新授权计算。") }
            if let report {
                Text("覆盖 \(report.covered) / \(report.total) 个画面版本 · 失败 \(report.failed.count)")
                ScrollView {
                    Text(report.failed.values.sorted().prefix(100).joined(separator: "\n"))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
            }
            if stop != nil { ProgressView(value: progress) }
            Text(notice)
            Spacer()
            HStack {
                if let stop {
                    Button("停止") { stop.stop() }
                } else {
                    Button("核对覆盖") { run(.status) }
                    if sharedBackfill {
                        Text("全库缺项由 NAS 核验后补齐").foregroundStyle(.secondary)
                    } else {
                        Button(module == .cos ? "重新检查…" : module == .face ? "重试未覆盖" : "重试未覆盖…") { run(.retry) }
                        if module != .cos { Button(module == .face ? "重建" : "重建…") { run(.rebuild) } }
                    }
                    Button("清理…") { run(.clear) }
                    Spacer()
                    Button("完成") { dismiss() }
                }
            }
        }
        .padding(20).frame(width: 600, height: 390)
        .onAppear { run(.status) }
        .onChange(of: module) { _,_ in run(.status) }
        .onChange(of: entireLibrary) { _,_ in run(.status) }
        .onDisappear { stop?.stop() }
    }
}
