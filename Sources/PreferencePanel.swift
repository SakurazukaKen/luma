import SwiftUI

private struct PreferenceQuery: Equatable {
    var axis = PreferenceAxis.focal
    var unit = PreferenceUnit.photo
    var grouping: PreferenceAxis { unit == .session ? .session : axis }
    var threshold = 4
    var filters = [PreferenceKey]()

    mutating func narrow(to key: PreferenceKey) {
        filters.append(key)
        if unit == .session { unit = .photo }
        if let next = PreferenceAxis.allCases.first(where: { axis in !filters.contains { $0.axis == axis } }) {
            axis = next
        }
    }
}

// Group a stable result snapshot off the UI thread. A new query cancels the old pass.
private actor PreferenceCalculator {
    func run(_ scope: PreferenceScope, _ query: PreferenceQuery) throws -> PreferenceReport {
        try scope.report(threshold: query.threshold, by: query.grouping, filters: query.filters, unit: query.unit)
    }
}

final class PreferenceSession: ObservableObject, WorkspaceTool {
    private weak var browser: Browser?
    private let generation, results: UUID
    let scope: PreferenceScope
    @Published fileprivate(set) var report: PreferenceReport?
    @Published private(set) var detail: PreferenceGroup?

    init(_ browser: Browser) {
        self.browser = browser
        scope = browser.preferenceScope()
        generation = browser.manualReadGeneration
        results = browser.resultGeneration
    }

    func checkAccess() -> Bool {
        guard let browser, browser.workspace?.tool === self else { return false }
        guard browser.manualReadGeneration == generation, browser.resultGeneration == results,
              !browser.clearingAnalysis, !browser.searching,
              (try? browser.browsingAnalysisAccess()) == scope.access else {
            browser.closeWorkspace()
            browser.toast("分析授权或图库已变化，请重新打开统计")
            return false
        }
        return true
    }

    func show(_ group: PreferenceGroup) {
        if checkAccess() { detail = group }
    }

    func back() { detail = nil }

    func handle(_ event: NSEvent) -> Bool {
        guard event.keyCode == 53, detail != nil else { return false }
        back()
        return true
    }

    func open(_ index: Int, mannequin: PreferenceScope.Mannequin? = nil) {
        guard let browser, scope.photos.indices.contains(index), detail?.indices.contains(index) == true,
              checkAccess() else { return }
        let selected = scope.photos[index]
        browser.closeWorkspace(forSelection: true)
        browser.openPreferencePhoto(selected)
        if let mannequin, let access = scope.access, let window = browser.window {
            do {
                let bridge = try PosePhotoBridge(browser: browser, shot: selected, edit: mannequin.edit,
                                                 access: access, generation: generation, content: .comparison(mannequin.comparison))
                PoseWindow.shared.show(from: window, db: browser.db, photo: bridge)
            } catch { browser.toast(error.localizedDescription) }
        }
    }
}

private struct PreferencePanel: View {
    let title: String
    let pipeline: Pipeline
    @ObservedObject var session: PreferenceSession
    private var scope: PreferenceScope { session.scope }
    @State private var issue = ""
    @State private var requested: Int?
    @State private var query = PreferenceQuery()
    @State private var highOnly = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: "photo.on.rectangle").lineLimit(1).truncationMode(.middle)
                .font(.headline).foregroundStyle(.secondary)
            if let detail = session.detail {
                originals(detail)
            } else {
                controls
                if let report = session.report {
                    overview(report)
                } else if issue.isEmpty {
                    ProgressView("正在按照片身份统计…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            if !issue.isEmpty { Text(issue).foregroundStyle(.orange) }
            Divider()
            Text("同一身份只计一次。已评不足 10 或覆盖低于 20% 时提示。有效场次须有已评分照片。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .monospacedDigit().padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: query) {
            session.report = nil
            issue = ""
            do {
                let result = try await PreferenceCalculator().run(scope, query)
                guard !Task.isCancelled, session.checkAccess() else { return }
                session.report = result
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            _ = session.checkAccess()
        }
        .onChange(of: session.detail?.key) { _, _ in requested = nil; issue = "" }
        .task(id: requested) {
            guard let requested, session.checkAccess() else { return }
            defer { if !Task.isCancelled { self.requested = nil } }
            let shot = scope.photos[requested]
            do {
                let selection = try await Task.detached { [scope] in try scope.mannequin(on: shot) }.value
                guard !Task.isCancelled else { return }
                session.open(requested, mannequin: selection)
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("口径", selection: $query.unit) {
                    ForEach(PreferenceUnit.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).fixedSize()
                Spacer()
                if query.unit != .session {
                    Picker("分组", selection: $query.axis) {
                        ForEach(PreferenceAxis.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.fixedSize()
                }
                Spacer()
                Picker("高分门槛", selection: $query.threshold) {
                    ForEach(1...5, id: \.self) { n in
                        Text(n == 5 ? "仅 5 星" : "\(n) 星及以上").tag(n)
                    }
                }.fixedSize()
            }
            if query.unit == .burst {
                Text("按同目录、同机型、相邻不超过 1 秒估算连拍。每组按最高星照片分组和筛选，缺时间或机型时单计。").font(.caption)
            }
            if query.grouping == .angle {
                Text("采用人工标签「机位：仰拍」「机位：平拍」「机位：俯拍」。低可信推算不参与统计。").font(.caption)
            }
            if !query.filters.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(query.filters, id: \.self) { key in
                            Button {
                                query.filters.removeAll { $0 == key }
                                query.axis = key.axis
                            } label: {
                                Label("\(key.axis.rawValue) · \(key.title)", systemImage: "xmark.circle")
                                    .lineLimit(1)
                            }.help("移除此条件")
                        }
                        Spacer()
                        Button("重置范围") { query.filters.removeAll() }
                    }.controlSize(.small)
                }.fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func overview(_ report: PreferenceReport) -> some View {
        let counts = report.summary
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 26) {
                metric(query.unit == .burst ? "连拍组" : "照片数", counts.total.formatted())
                metric("已评分", counts.rated.formatted())
                metric("高分", counts.high.formatted())
                metric("有效场次", report.effectiveSessions.formatted())
                Divider().frame(height: 36)
                metric("评分覆盖率", counts.coverage.label)
                metric("已评分中的高分率", counts.rate.label)
                Spacer()
                VStack(alignment: .trailing) {
                    if let warning = counts.warning { Text(warning) }
                    if report.omitted > 0 { Text("缺少可用依据，跳过 \(report.omitted) 项") }
                    if counts.conflicts > 0 { Text("评分冲突 \(counts.conflicts) 张") }
                    if report.unidentified > 0 { Text("原范围有 \(report.unidentified) 组身份未知，未计入") }
                }.font(.caption).foregroundStyle(.orange)
            }.padding(14).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            HStack(spacing: 12) {
                Text(query.grouping.rawValue).frame(width: 130, alignment: .leading)
                Text(query.unit == .burst ? "组数" : "张数").frame(width: 56, alignment: .trailing)
                Text("覆盖率 · 已评 / 总数").frame(width: 155)
                Text("高分构成 · 高分 / 范围高分").frame(width: 155)
                Text("组内高分率 · 高分 / 已评").frame(width: 155)
            }.font(.caption).foregroundStyle(.secondary)
            Divider()
            if report.groups.isEmpty {
                ContentUnavailableView("暂无样本", systemImage: "chart.bar",
                                       description: Text("请调整筛选范围或在原片可用时刷新索引。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(report.groups, id: \.key) { group in
                            row(group)
                            Divider()
                        }
                    }
                }.id(query.grouping)
            }
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.bold())
        }
    }

    @ViewBuilder private func row(_ group: PreferenceGroup) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading) {
                Text(group.key.title).font(.headline).lineLimit(2).help(group.key.title)
                if let warning = group.counts.warning { Text(warning).font(.caption).foregroundStyle(.orange) }
            }.frame(width: 130, alignment: .leading)
            Text(group.counts.total.formatted()).frame(width: 56, alignment: .trailing)
            ratio(group.counts.coverage, .blue)
            ratio(group.share, .orange)
            ratio(group.counts.rate, .teal)
            Spacer(minLength: 0)
            Button("限定") { query.narrow(to: group.key) }
                .disabled(query.filters.contains { $0.axis == query.grouping })
                .help("仅统计这组，继续按其他条件分组")
            Button("代表图与原片") { highOnly = false; session.show(group) }
        }.controlSize(.small).padding(.vertical, 8)
        if query.grouping == .session { distribution(group.counts).padding(.bottom, 8) }
    }

    private func distribution(_ counts: PreferenceCounts) -> some View {
        HStack(spacing: 16) {
            ForEach(1...5, id: \.self) { stars in
                Text("\(stars) ★  \(counts.histogram[stars-1])")
            }
            Text("未评 \(counts.total - counts.rated - counts.conflicts) · 冲突 \(counts.conflicts)")
        }.font(.caption).foregroundStyle(.secondary)
    }

    private func ratio(_ ratio: PreferenceRatio, _ color: Color) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 2) {
                Text(ratio.label).fontWeight(.medium)
                Spacer(minLength: 2)
                Text("\(ratio.numerator) / \(ratio.denominator)").font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1).minimumScaleFactor(0.8)
            GeometryReader { track in
                if let value = ratio.value {
                    Capsule().fill(color.opacity(0.15))
                    Capsule().fill(color).frame(width: track.size.width * value)
                }
            }.frame(height: 5)
        }.frame(width: 155)
    }

    private func representative(_ index: Int, group: PreferenceGroup) -> some View {
        let shot = scope.photos[index]
        return HStack(spacing: 16) {
            WorkspaceThumbnail(pipeline: pipeline, shot: shot).frame(width: 150, height: 100)
            VStack(alignment: .leading, spacing: 10) {
                Text("代表图 · " + shot.main).lineLimit(1)
                distribution(group.counts)
                HStack {
                    Button("查看代表图") { session.open(index) }
                    Button(requested == nil ? "对照白模" : "正在核验…") { issue = ""; requested = index }
                        .disabled(requested != nil || scope.access?.allows(shot) != true)
                }
            }
            Spacer()
        }
    }

    private func originals(_ group: PreferenceGroup) -> some View {
        VStack(spacing: 12) {
            HStack {
                Button("返回统计", action: session.back).keyboardShortcut(.cancelAction)
                Text("\(group.key.axis.rawValue) · \(group.key.title)").font(.headline).lineLimit(1)
                Spacer()
                Picker("照片", selection: $highOnly) {
                    Text("全部 \(group.indices.count)").tag(false)
                    Text((query.unit == .burst ? "高分组最佳 " : "高分 ") + String(group.counts.high)).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
            if let index = group.representative {
                representative(index, group: group)
            }
            if highOnly && group.highIndices.isEmpty {
                ContentUnavailableView("本组没有达到门槛的照片", systemImage: "star")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(highOnly ? group.highIndices : group.indices, id: \.self) { index in
                            let shot = scope.photos[index]
                            let stars = scope.ratings.knownStars(shot)
                            HStack {
                                Text(stars.map { $0 == 0 ? "未评分" : "\($0) 星" } ?? "评分冲突")
                                    .foregroundStyle((stars ?? 0) >= query.threshold ? Color(nsColor: gold) : Color.secondary)
                                    .frame(width: 64)
                                Text(shot.path(shot.main)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button("查看原片") { session.open(index) }
                                Button("白模") { issue = ""; requested = index }
                                    .disabled(requested != nil || scope.access?.allows(shot) != true)
                            }.padding(.vertical, 8)
                            Divider()
                        }
                    }
                }.id(highOnly)
            }
        }
    }
}

extension Browser {
    func showPreferencesReport() {
        guard !searching else { toast("筛选完成后再查看统计"); return }
        let title = [libraryTitle, day, filter.title, photoSearch.isEmpty ? nil : photoSearch.title]
            .compactMap { $0 }.joined(separator: " · ")
        let session = PreferenceSession(self)
        openWorkspace("摄影偏好统计", tool: session, PreferencePanel(title: title, pipeline: pipe, session: session))
    }
}
