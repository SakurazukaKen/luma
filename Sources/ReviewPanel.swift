import SwiftUI

private struct ReviewPanel: View {
    let browser: Browser
    @State private var queue = ReviewQueue()
    @State private var filter = ReviewQueue.Filter.all
    @State private var compare = false
    @State private var status = ""
    @State private var access: AnalysisAccess?
    @State private var task: StopFlag?
    @State private var profiles = [String: String]()

    private func clear(_ reason: String) {
        task?.stop()
        task = nil
        queue = ReviewQueue()
        access = nil
        status = reason
    }

    private func refresh() {
        clear("正在核对照片与人物…")
        do {
            let service = browser.semantic, settings = service.settings
            guard !compare || settings?.paused == false else { throw fault("请先启用并继续离线语义分析") }
            if compare, try browser.db.cosLibrary.references().isEmpty { throw fault("请先授权角色参考图") }
            let photos = browser.combined.photos, generation = browser.analysisGeneration
            let policy = try browser.currentAnalysisAccess(), url = browser.db.url
            let errors = browser.faceErrors, match = compare
            profiles = Dictionary(uniqueKeysWithValues: try browser.db.profiles().map { ($0.id.uuidString, $0.profile!.cn) })
            let stop = StopFlag()
            task = stop
            service.queries.async {
                let result = Result {
                    let encoder = match ? try settings?.characterEncoder(resources: service.resources, access: policy) : nil
                    return try Ratings(url).reviewQueue(photos, access: policy, encoder: encoder,
                                                         faceErrors: errors, flag: stop) {
                        try browser.analysisAllowed(policy, generation, stop)
                    }
                }
                DispatchQueue.main.async {
                    guard !stop.value else { return }
                    task = nil
                    do {
                        guard generation == browser.analysisGeneration, try browser.currentAnalysisAccess() == policy
                        else { throw fault("范围或授权已变化，请刷新") }
                        queue = try result.get()
                        access = policy
                        status = "当前图库 · 待确认 \(queue.items(.all).count) 项"
                    } catch { clear(error.localizedDescription) }
                }
            }
        } catch { clear(error.localizedDescription) }
    }

    private func perform(_ row: ReviewQueue.Item, _ action: (AnalysisAccess) throws -> Void) {
        do {
            let policy = try browser.currentAnalysisAccess()
            guard access == policy, policy.allows(row.shot),
                  !RecycledCopies(directory: browser.db.directory).visible([row.shot]).isEmpty,
                  !browser.clearingAnalysis, !browser.transfers.busy else { throw fault("分析范围已变化，请刷新") }
            if let edit = row.edit, try !browser.db.people(on: row.shot).contains(edit) {
                throw fault("人物已变化，请刷新")
            }
            let page = browser.workspace?.content
            try action(policy)
            if browser.workspace?.content === page { refresh() }
        } catch { clear(error.localizedDescription) }
    }

    private func open(_ row: ReviewQueue.Item) {
        perform(row) { policy in
            if let item = row.relocation {
                let target = try browser.db.reviewPerson(for: item, access: policy)
                browser.showPeople(item.shot, selected: target.id)
                return
            }
            if row.edit == nil, let member = row.member {
                let faces = try browser.db.faceReview([row.shot], access: policy)
                guard faces.groups.contains(where: { $0.members.contains { $0.id == member.id && $0.edit == nil } })
                else { throw fault("人脸已变化，请刷新") }
            }
            browser.showPeople(row.shot, selected: row.edit?.id, initialBox: row.member?.detection.box ?? [])
        }
    }

    @ViewBuilder private func buttons(_ row: ReviewQueue.Item) -> some View {
        if let failure = row.failure {
            switch failure {
            case .semantic:
                Button("重试未分析项…") { perform(row) { _ in browser.semanticPanel() } }
            case .face:
                Button("重新检测此图…") { perform(row) { _ in browser.showFaces(photos: [row.shot]) } }
            case .cos:
                Button("重试角色比对", action: refresh)
            }
        }
        if !row.unresolved {
            Button(row.retained ? "恢复待办" : "保留未知") {
                perform(row) { try browser.db.keepUnknown(row, access: $0, enabled: !row.retained) }
            }
        }
        if row.candidate == nil {
            Button(row.edit == nil && row.member == nil ? "查看照片…" : "逐人核对…") { open(row) }
        }
    }

    private func entry(_ row: ReviewQueue.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text((row.focused ? "★ " : "") + row.shot.main).bold().help(row.shot.folder).lineLimit(1)
                if let person = row.edit?.person {
                    Text(person.role.title + " · " + (profiles[person.model] ?? "未命名") + " · " + row.id.prefix(6))
                }
                Spacer()
                buttons(row)
            }
            Text(ReviewQueue.Filter.allCases.filter(row.filters.contains).map(\.rawValue).joined(separator: " · "))
                .foregroundStyle(.orange)
            if let hit = row.candidate {
                FaceCandidateRow(browser: browser, candidate: hit, name: profiles[hit.model.uuidString] ?? "模特",
                    edit: { open(row) },
                    confirm: { perform(row) { try browser.db.confirmCandidate(hit, access: $0) } },
                    reject: { perform(row) { try browser.db.correctFaces([hit.member], action: .reject(hit.model), access: $0) } })
            }
            if let first = row.evidence.first {
                Text(first)
                if row.evidence.count > 1 {
                    DisclosureGroup("其余证据 · \(row.evidence.count - 1) 项") {
                        Text(row.evidence.dropFirst().joined(separator: "\n")).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }.padding(.vertical, 6)
    }

    var body: some View {
        let rows = queue.items(filter)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("筛选", selection: $filter) {
                    ForEach(ReviewQueue.Filter.allCases, id: \.self) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }.frame(width: 180)
                Text("\(rows.count) 项")
                Spacer()
                Toggle("同时比对全库角色参考", isOn: $compare).onChange(of: compare) { refresh() }
                if task == nil { Button("刷新", action: refresh) }
                else { Button("停止") { clear("已停止") } }
            }
            Text("★ 关注作品优先。相似度不是概率。逐人核对可确认、纠正或查看参考图并否决。保留未知只收起此版本的待办。")
                .foregroundStyle(.secondary)
            List(rows) { row in entry(row) }.buttonStyle(.borderless)
            HStack {
                Text(status)
                Spacer()
                Button("完成") { clear(""); browser.closeWorkspace() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20)
        .onAppear { refresh() }.onDisappear { task?.stop() }
        .onReceive(NotificationCenter.default.publisher(for: .cosHistoryInvalidated)) { _ in
            clear("人物、授权或范围已变化，请刷新")
        }
    }
}

extension Browser {
    func showReviewQueue() {
        openWorkspace("待确认工作台 · 本机", editsPeople: true, ReviewPanel(browser: self))
    }
}
