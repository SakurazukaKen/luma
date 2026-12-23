import SwiftUI

struct CosHistoryPanel: View {
    let browser: Browser
    let dismiss: () -> Void
    @State private var history = CosHistory()
    @State private var entries = [String: CosEntry]()
    @State private var references = [UUID: CosReference]()
    @State private var onlyNew = false
    @State private var message = ""
    @State private var stop: StopFlag?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("重查历史角色").font(.headline)
                Spacer()
                Toggle("只看新增", isOn: $onlyNew)
                if stop == nil {
                    Button("开始重查", action: run)
                } else {
                    Button("停止") { reset("已停止") }
                }
                Button("返回资料库") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("本机比对全库中已经框选的主要及次要人物，只列出未填项。相似度不是概率。打开人物后可查看参考图、确认或否决候选。")
                .foregroundStyle(.secondary)
            Text(message)
            if let first = history.failures.first {
                Text("失败 \(history.failures.count) 项，首项 \(first.shot.main) · \(first.reason)").foregroundStyle(.orange)
            }
            List(history.rows.filter { !onlyNew || !$0.added.isEmpty }) { row in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("\(row.shot.main) · \(row.edit.person?.role.title ?? "") · \(row.id.uuidString.prefix(6))")
                            .bold().help(row.shot.folder)
                        Spacer()
                        Button("打开此人…") { open(row) }.buttonStyle(.borderless)
                    }
                    ForEach(row.suggestions.filter { !onlyNew || row.added.contains($0.id) }) { hit in
                        if let item = entries[hit.id], let ref = references[hit.reference] {
                            HStack {
                                if row.added.contains(hit.id) { Text("新增").foregroundStyle(.green) }
                                Text((hit.focused ? "★ " : "") + item.type.rawValue + " · " + item.name + " · " + item.id)
                                Text(String(format: "%.3f", hit.score))
                                if let unknown = hit.unknown { Text(unknown.rawValue).foregroundStyle(.orange) }
                                Spacer()
                                Text(ref.kind.rawValue + " · " + ref.source).foregroundStyle(.secondary)
                            }
                        }
                    }
                }.padding(.vertical, 5)
            }
        }
        .padding(20)
        .onReceive(NotificationCenter.default.publisher(for: .cosHistoryInvalidated).receive(on: DispatchQueue.main)) { event in
            if let id = event.object as? UUID, stop == nil,
               !references.values.contains(where: { $0.subject?.id == id }) {
                history.rows.removeAll { $0.id == id }
                return
            }
            reset("授权、分析范围或资料已变化，请重新检查")
        }
        .onDisappear { stop?.stop() }
    }

    private func reset(_ text: String) {
        stop?.stop()
        stop = nil
        history = CosHistory()
        references = [:]
        message = text
    }

    private func open(_ row: CosHistory.Row) {
        do {
            let db = browser.db
            guard try browser.currentAnalysisAccess().allows(row.shot),
                  try db.people(on: row.shot).contains(row.edit) else {
                throw fault("人物或范围已变化，请重新检查")
            }
            browser.showPeople(row.shot, selected: row.id)
        } catch { reset(error.localizedDescription) }
    }

    private func run() {
        reset("")
        do {
            let service = browser.semantic, url = browser.db.url
            guard let settings = service.settings, !settings.paused else {
                throw fault("请先在本机启用并继续语义分析")
            }
            let library = browser.db.cosLibrary
            let grants = try library.references()
            guard !grants.isEmpty else { throw fault("请先授权至少一张角色参考图") }
            entries = try library.entries().indexed
            references = Dictionary(grants.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let access = try browser.currentAnalysisAccess()
            let generation = browser.analysisGeneration
            let photos = browser.combined.photos
            let flag = StopFlag()
            stop = flag
            message = "正在准备…"
            service.queries.async {
                let work = Result {
                    let encoder = try settings.characterEncoder(resources: service.resources, access: access)
                    let matcher = CosMatcher(library: library, access: access, encoder: encoder)
                    return try Ratings(url).recheckCos(photos, matcher: matcher, authorized: {
                        try browser.analysisAllowed(access, generation, flag)
                    }, progress: { done in
                        DispatchQueue.main.async {
                            if !flag.value { message = "正在检查 \(done) / \(photos.count)…" }
                        }
                    })
                }
                DispatchQueue.main.async {
                    guard !flag.value else { return }
                    stop = nil
                    do {
                        guard generation == browser.analysisGeneration, try browser.currentAnalysisAccess() == access,
                              try library.references().map(\.id) == grants.map(\.id) else {
                            throw fault("授权或范围已变化，请重新检查")
                        }
                        history = try work.get()
                        let count = history.rows.reduce(0) { $0 + $1.added.count }
                        message = "已比对 \(history.checked) 人，\(history.rows.count) 人有候选，新增 \(count) 项。"
                    } catch { reset(error.localizedDescription) }
                }
            }
        } catch { reset(error.localizedDescription) }
    }
}
