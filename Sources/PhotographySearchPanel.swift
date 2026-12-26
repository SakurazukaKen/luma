import SwiftUI

final class PhotographySession: ObservableObject, WorkspaceTool {
    private weak var browser: Browser?
    let photos: [Shot]
    let current: Shot?
    private let policy: AnalysisAccess
    private let generation, results: UUID
    @Published var query = PhotographySearch(mode: .composition) {
        didSet { if query != oldValue { search() } }
    }
    @Published private(set) var external: URL?
    @Published private(set) var result: PhotographySearch.Results?
    @Published private(set) var issue = ""
    @Published private(set) var index = 0
    private(set) var flag = StopFlag()

    init(_ browser: Browser) throws {
        self.browser = browser
        photos = browser.list
        current = browser.current
        generation = browser.manualReadGeneration
        results = browser.resultGeneration
        policy = try browser.browsingAnalysisAccess()
    }

    private var valid: Bool {
        guard let browser, browser.workspace?.tool === self else { return false }
        return browser.manualReadGeneration == generation && browser.resultGeneration == results &&
            !browser.clearingAnalysis && !browser.transfers.busy &&
            !browser.searching && browser.current?.cacheID == current?.cacheID &&
            (try? browser.browsingAnalysisAccess()) == policy
    }

    func stop() { flag.stop() }

    func checkAccess() {
        guard !valid else { return }
        stop()
        result = nil
        issue = "分析授权或图库已变化，请重新打开"
    }

    func useReference(_ url: URL?) {
        guard browser?.workspace?.tool === self else { return }
        external = url
        if query.person == 0 { search() } else { query.person = 0 }
    }

    func search() {
        guard let browser, browser.workspace?.tool === self else { return }
        stop()
        result = nil
        issue = ""
        index = 0
        let reference: PhotographySearch.Reference
        if let external { reference = .temporary(external) }
        else if let current { reference = .photo(current) }
        else { issue = "请先选中图库照片或选择临时参考图"; return }
        guard valid else { checkAccess(); return }
        let task = StopFlag()
        flag = task
        let url = browser.db.url
        let model = Bundle.main.resourceURL!.appendingPathComponent("Pose/pose-model.js")
        browser.semantic.queries.async { [weak self, query, photos, policy] in
            let work = Result {
                try task.checkpoint()
                return try query.rank(reference, in: photos, db: Ratings(url), access: policy, model: model, flag: task)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !task.value, self.flag === task else { return }
                guard self.valid else { self.checkAccess(); return }
                do { self.result = try work.get() }
                catch { self.issue = error.localizedDescription }
            }
        }
    }

    func open(_ position: Int) {
        guard let browser, let result, result.hits.indices.contains(position), valid else { checkAccess(); return }
        browser.closeWorkspace(forSelection: true)
        browser.openPreferencePhoto(result.hits[position].shot)
    }

    func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let hits = result?.hits, !hits.isEmpty else { return false }
        switch event.keyCode {
        case 126: index = max(0, index - 1)
        case 125: index = min(hits.count - 1, index + 1)
        case 36, 76: if !event.isARepeat { open(index) }
        default: return false
        }
        return true
    }
}

private struct PhotographySearchPanel: View {
    let pipeline: Pipeline
    @ObservedObject var session: PhotographySession

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.resolvesAliases = false
        panel.message = "仅在本机临时分析，不加入图库。请选择允许分析的图片。"
        if panel.runModal() == .OK, let url = panel.url { session.useReference(url) }
    }

    private func tolerance(_ title: String, _ value: Binding<Int?>) -> some View {
        Picker(title, selection: value) {
            Text("不限").tag(Int?.none)
            Text("相同").tag(Int?(0))
            Text("差一档内").tag(Int?(1))
        }
    }

    private var controls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("参考图").font(.headline)
                    Spacer()
                    Button("临时图片…", action: choose)
                }
                if session.external != nil {
                    Label("临时参考 · 仅本次使用", systemImage: "photo")
                    Button("改用当前照片") { session.useReference(nil) }
                } else if let current = session.current {
                    WorkspaceThumbnail(pipeline: pipeline, shot: current).frame(height: 156)
                    Text(current.main).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                }
                if let value = session.result, value.referenceDetails.indices.contains(session.query.person) {
                    if value.referenceDetails.count > 1 {
                        Picker("参考主体", selection: $session.query.person) {
                            ForEach(value.referenceDetails.indices, id: \.self) { Text("人物 \($0 + 1)").tag($0) }
                        }
                    }
                    Text(value.referenceDetails[session.query.person]).font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Text("严格筛选").font(.headline)
                tolerance("景别", $session.query.framingSteps)
                tolerance("机位", $session.query.cameraSteps)
                Picker("动作平均差", selection: $session.query.motionDegrees) {
                    Text("不限").tag(Int?.none)
                    ForEach([10,20,30,45,60], id: \.self) { Text("≤ \($0)°").tag(Int?($0)) }
                }
                Text("景别分全身、半身、特写。机位同时比较俯仰和人物朝向。严格动作要求全部 8 段可比。未知不通过。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(width: 292).background(Color(nsColor: bar))
    }

    private func rows(_ value: PhotographySearch.Results) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("命中 \(value.hits.count) 张").font(.headline)
                Spacer()
                Text("可比画面 \(value.eligible)  ·  已分析 \(value.analyzed)").foregroundStyle(.secondary)
            }.monospacedDigit()
            if value.hits.isEmpty {
                ContentUnavailableView("没有可比的照片", systemImage: "photo.on.rectangle",
                    description: Text("请核对参考主体和严格条件。先在信息栏运行摄影分析，逐人比较还需保存主体框。"))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(value.hits.indices, id: \.self) { index in
                                let hit = value.hits[index]
                                let on = session.index == index
                                Button { session.open(index) } label: {
                                    HStack(spacing: 14) {
                                        WorkspaceThumbnail(pipeline: pipeline, shot: hit.shot)
                                            .frame(width: 134, height: 94)
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text(hit.shot.main).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                                            Text(hit.basis).foregroundStyle(Color(nsColor: accent))
                                            Text(hit.details).font(.callout).foregroundStyle(.secondary)
                                        }.frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                    }.padding(10).background(Color(nsColor: on ? active : bar), in: RoundedRectangle(cornerRadius: 7))
                                }.buttonStyle(.plain).id(index).help("查看原片  ·  " + hit.shot.path(hit.shot.main))
                            }
                        }
                    }.onChange(of: session.index) { _, i in proxy.scrollTo(i) }
                }
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            controls
            Divider()
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Picker("相似度排序", selection: $session.query.mode) {
                        ForEach(PhotographySearch.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                    Spacer()
                    Text("当前筛选  ·  \(session.photos.count) 张").foregroundStyle(.secondary)
                }
                Divider()
                if let result = session.result {
                    rows(result)
                } else if session.issue.isEmpty {
                    ProgressView("正在核验和比较画面…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        Label("暂时无法比较", systemImage: "viewfinder")
                    } description: {
                        Text(session.issue + "。可在照片信息栏运行摄影分析，或选择临时图片。")
                    } actions: {
                        Button("重新检索", action: session.search)
                    }
                }
                Spacer(minLength: 0)
                Divider()
                HStack {
                    Text("景别与机位为低可信推算，高度和距离未知。白模深度为估计，遮挡缺段降低排名。")
                    Spacer()
                    Text("↑ ↓ 选择   ↩ 查看原片").fixedSize()
                }.font(.caption).foregroundStyle(.secondary)
            }.padding(20)
        }.onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in session.checkAccess() }
    }
}

extension Browser {
    func showPhotographySearch() {
        guard !searching, !transfers.busy, !clearingAnalysis else { toast("请等待当前任务完成"); return }
        do {
            let session = try PhotographySession(self)
            openWorkspace("摄影相似检索 · 本机实验", tool: session, PhotographySearchPanel(pipeline: pipe, session: session))
            session.search()
        } catch { toast(error.localizedDescription) }
    }
}
