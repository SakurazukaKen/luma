import SwiftUI

final class PoseReferenceSession: ObservableObject, WorkspaceTool {
    private weak var browser: Browser?
    private let photos: [Shot]
    private let excluded: Set<String>
    private let access: AnalysisAccess
    private let generation, results: UUID
    let saved: [CustomPose]
    @Published var query = PoseReferenceLibrary() {
        didSet {
            if query != oldValue {
                stop()
                rows = nil
                notice = ""
            }
        }
    }
    @Published private(set) var rows: [PoseReferenceLibrary.Entry]?
    @Published private(set) var busy = false
    @Published private(set) var notice = ""
    private var flag = StopFlag()

    init(_ browser: Browser) throws {
        self.browser = browser
        photos = browser.list
        excluded = browser.effectiveExclusions
        saved = try browser.db.customPoses()
        access = try browser.browsingAnalysisAccess()
        generation = browser.manualReadGeneration
        results = browser.resultGeneration
    }

    func stop() {
        flag.stop()
        if busy { busy = false }
    }

    private var valid: Bool {
        guard let browser, browser.workspace?.tool === self else { return false }
        return generation == browser.manualReadGeneration && results == browser.resultGeneration &&
            !browser.searching && !browser.clearingAnalysis && !browser.transfers.busy &&
            browser.effectiveExclusions == excluded && (try? browser.browsingAnalysisAccess()) == access
    }

    private var model: URL { Bundle.main.resourceURL!.appendingPathComponent("Pose/pose-model.js") }

    private func run<T>(_ work: @escaping (Ratings, StopFlag) throws -> T,
                        display: @escaping (T) throws -> Void) {
        guard let browser, valid else { checkAccess(); return }
        flag.stop()
        let url = browser.db.url, task = StopFlag()
        flag = task
        busy = true
        notice = ""
        browser.semantic.queries.async { [weak self] in
            let result = Result {
                try task.checkpoint()
                return try work(Ratings(url), task)
            }
            DispatchQueue.main.async {
                guard let self, !task.value else { return }
                guard self.valid else { self.checkAccess(); return }
                self.busy = false
                do { try display(result.get()) }
                catch { self.notice = error.localizedDescription }
            }
        }
    }

    func checkAccess() {
        guard !valid else { return }
        stop()
        rows = nil
        notice = "授权或图库已变化，请重新打开参考库"
    }

    func search() {
        rows = nil
        run { [query, photos, access, model, excluded] db, stop in
            db.refreshLegacyReport()
            return try query.search(in: photos, db: db, access: access, model: model, excluded: excluded, flag: stop)
        } display: { [weak self] in self?.rows = $0 }
    }

    func open(_ id: UUID) {
        guard let browser, valid else { checkAccess(); return }
        guard !busy, let row = rows?.first(where: { $0.id == id }) else { return }
        browser.closeWorkspace(forSelection: true)
        browser.openPreferencePhoto(row.shot)
    }

    func prepareDemo(_ id: UUID, present: @escaping (PosePhotoBridge) -> Void) {
        guard !busy, let row = rows?.first(where: { $0.id == id }) else { return }
        run { [access, model] db, _ in
            try row.demonstration(db: db, access: access, model: model)
        } display: { [weak self] pose in
            guard let self, let browser, browser.window != nil else { throw fault("图库已关闭") }
            let demo = try PosePhotoBridge(browser: browser, shot: row.shot, edit: row.edit, access: access,
                                           generation: generation, content: .independent(pose))
            present(demo)
        }
    }

    func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              event.keyCode == 36 || event.keyCode == 76 else { return false }
        if !event.isARepeat && !busy { search() }
        return true
    }
}

private struct PoseReferencePanel: View {
    let browser: Browser
    @ObservedObject var session: PoseReferenceSession

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("高分门槛", selection: $session.query.threshold) {
                    ForEach(1...5, id: \.self) { Text("\($0) 星及以上").tag($0) }
                }.fixedSize()
                TextField("角色或别名", text: $session.query.character)
                TextField("服装版本", text: $session.query.costume)
                TextField("道具，如剑", text: $session.query.prop)
                TextField("姿势，如举左手", text: $session.query.tag)
            }
            HStack {
                Picker("反查动作", selection: Binding<UUID?>(get: { session.query.target?.id }, set: { id in
                    session.query.target = session.saved.first { $0.id == id }
                })) {
                    Text("按星级浏览").tag(UUID?.none)
                    ForEach(session.saved, id: \.id) { item in
                        Text(item.name + (item.snapshot.mirrored ? " · 镜像" : "") +
                             (item.snapshot.manual.isEmpty ? "" : " · 手调")).tag(UUID?(item.id))
                    }
                }
                Picker("动作平均差", selection: $session.query.motionDegrees) {
                    Text("不限").tag(Int?.none)
                    ForEach([10,20,30,45,60], id: \.self) { Text("≤ \($0)°").tag(Int?($0)) }
                }.fixedSize().disabled(session.query.target == nil)
                Button("检索", action: session.search).keyboardShortcut(.defaultAction)
            }
            Text("角色、服装与姿势须匹配同一人。道具按整张照片的「道具：剑」等标签筛选。白模修改或镜像后另存，再回这里选择反查。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func result(_ row: PoseReferenceLibrary.Entry) -> some View {
        HStack(spacing: 14) {
            VerifiedSubjectThumbnail(browser: browser, shot: row.shot, edit: row.edit)
            VStack(alignment: .leading, spacing: 6) {
                Text(row.shot.main).lineLimit(1).truncationMode(.middle).fontWeight(.semibold)
                Text(row.shot.folder).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(row.shot.path(row.shot.main))
                HStack {
                    Text(String(repeating: "★", count: row.stars)).foregroundStyle(Color(nsColor: gold))
                    Text((row.manual ? "人工确认 · " : "估计 · ") +
                         (row.tags.isEmpty ? "未标姿势" : row.tags.joined(separator: "、"))).lineLimit(2)
                }
                if !row.details.isEmpty { Text(row.details).foregroundStyle(.secondary) }
            }
            Spacer()
            VStack {
                Button("独立演示白模") {
                    session.prepareDemo(row.id) { [weak browser] demo in
                        guard let browser, let parent = browser.window else { return }
                        PoseWindow.shared.show(from: parent, db: browser.db, photo: demo)
                    }
                }
                Button("查看原片") { session.open(row.id) }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            controls.disabled(session.busy)
            Divider()
            if !session.notice.isEmpty { Text(session.notice).foregroundStyle(.orange) }
            if session.busy { ProgressView("正在核对画面与主体…").controlSize(.small) }
            if let rows = session.rows {
                if rows.isEmpty {
                    ContentUnavailableView("没有匹配的姿势", systemImage: "figure.stand",
                        description: Text("试试降低高分门槛，或在人物标注中保存主体框，再到照片信息栏运行摄影分析。"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Text("命中 \(rows.count) 个拍摄主体").font(.headline)
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(rows) { row in
                                result(row)
                                Divider()
                            }
                        }
                    }.disabled(session.busy)
                }
            } else if !session.busy && session.notice.isEmpty { Text("点击检索查看结果。") }
            if session.rows == nil { Spacer(minLength: 0) }
            Divider()
            Text("仅查当前列表中已核验的实拍姿势。严格动作需 8 段可比，机位与景别为推算。独立演示会隐藏图库。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onExitCommand { browser.closeWorkspace() }
            .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in session.checkAccess() }
    }
}

extension Browser {
    func showPoseReferences() {
        guard !searching, !transfers.busy, !clearingAnalysis else { toast("请等待当前任务完成"); return }
        do {
            let session = try PoseReferenceSession(self)
            openWorkspace("姿势参考库 · 本机实验", tool: session, PoseReferencePanel(browser: self, session: session))
            session.search()
        } catch { toast(error.localizedDescription) }
    }
}
