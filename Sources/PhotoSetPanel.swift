import SwiftUI

final class PhotoSetSession: ObservableObject, WorkspaceTool {
    private weak var browser: Browser?
    private let access: AnalysisAccess
    private let analysis, results: UUID
    private let original: String?
    private var epoch: Int64?
    private let flag = StopFlag()
    let total: Int
    let title: String
    @Published private(set) var groups: [SemanticPhotoSet]?
    @Published private(set) var issue = ""
    @Published private(set) var expanded: Int?
    @Published private(set) var coverIndex = 0
    @Published private(set) var memberIndex = 0
    private(set) var visible = 0
    private(set) var catalog: PhotoSetCatalog?
    let libraryID: String
    private let sourceAllowed: Bool

    init(_ browser: Browser) throws {
        self.browser = browser
        libraryID = browser.photoSetLibraryID
        sourceAllowed = browser.photoSetSourceAllowed
        analysis = browser.analysisGeneration
        results = browser.resultGeneration
        original = browser.current?.cacheID
        total = browser.list.count
        title = browser.query.isEmpty ? browser.filter.title : browser.query
        access = try browser.currentAnalysisAccess()
    }

    private var valid: Bool {
        guard let browser, browser.workspace?.tool === self, !flag.value else { return false }
        return browser.photoSetLibraryID == libraryID && browser.photoSetSourceAllowed == sourceAllowed &&
            browser.analysisGeneration == analysis && browser.resultGeneration == results &&
            !browser.clearingAnalysis && !browser.searching && !browser.transfers.busy &&
            (try? browser.currentAnalysisAccess()) == access
    }

    func load() {
        guard let browser, valid else { invalidate(); return }
        let url = browser.db.url, ranked = browser.list
        let local = browser.singlePhoto ? [] : browser.combined.local.photos
        #if LUMA2
        // A page is a listing filter. SourceFolder already carries all
        // verified versions from that level, with no extra filesystem read.
        let source: [Shot]
        if !sourceAllowed { source = [] }
        else if browser.singlePhoto { source = ranked }
        else { source = browser.currentSource?.folder.photos ?? browser.combined.source.photos }
        #else
        let source = browser.combined.source.photos
        #endif
        browser.semantic.queries.async { [weak self, flag, access, original, libraryID] in
            let work = Result {
                try flag.checkpoint()
                let db = try Ratings(url)
                let index = try SemanticIndex(directory: db.directory)
                let epoch = try index.analysisGeneration()
                let catalog = try db.photoSetCatalog(local + source, matching: ranked, libraryID: libraryID,
                                                     access: access, flag: flag)
                let groups = catalog.groups
                var count = 0, position = 0
                for (i, group) in groups.enumerated() {
                    try flag.checkpoint()
                    count += group.photos.count
                    if group.photos.contains(where: { $0.cacheID == original }) { position = i }
                }
                return (catalog, groups, epoch, count, position)
            }
            DispatchQueue.main.async {
                guard let self, !flag.value else { return }
                guard self.valid else { self.invalidate(); return }
                do {
                    let (catalog, groups, epoch, count, position) = try work.get()
                    self.catalog = catalog
                    self.epoch = epoch
                    self.visible = count
                    self.coverIndex = position
                    self.groups = groups
                    self.checkAccess()
                } catch { self.issue = error.localizedDescription }
            }
        }
    }

    func stop() { flag.stop() }

    private func invalidate() {
        guard !flag.value else { return }
        stop()
        catalog = nil
        groups = nil
        expanded = nil
        issue = "检索结果或分析授权已变化，请返回选片后重新打开套图。"
    }

    private func allows(_ shot: Shot) -> Bool {
        guard let browser, let epoch, access.visible(shot), let catalog else { return false }
        // The picker and organizer can both reveal members outside the hit list.
        // Recheck the whole catalog with one recycle snapshot, including non-covers.
        let directory = browser.db.directory
        let trash = RecycledCopies(directory: directory)
        guard trash.records.isEmpty || catalog.allGroups.allSatisfy({
            trash.visible($0.photos).count == $0.photos.count
        }) else { return false }
        return (try? SemanticIndex.browsingEpoch(in: directory, access: access)) == epoch
    }

    func checkAccess() {
        guard valid else { invalidate(); return }
        if let groups, groups.indices.contains(coverIndex), !allows(groups[coverIndex].cover) { invalidate() }
    }

    func activate(_ i: Int) {
        guard valid else { invalidate(); return }
        guard let browser, let groups else { return }
        if let expanded {
            let photos = groups[expanded].photos
            guard photos.indices.contains(i) else { return }
            let shot = photos[i]
            guard allows(shot), let position = browser.list.firstIndex(where: { $0.id == shot.id && $0.cacheID == shot.cacheID })
            else { invalidate(); return }
            browser.closeWorkspace(forSelection: true)
            browser.switchMode(false)
            browser.select(position, reset: true)
        } else {
            guard groups.indices.contains(i) else { return }
            let group = groups[i]
            guard allows(group.cover) else { invalidate(); return }
            coverIndex = i
            memberIndex = group.photos.firstIndex { $0.cacheID == original } ?? 0
            expanded = i
        }
    }

    func back() {
        if expanded != nil { expanded = nil }
        else { leave() }
    }

    func leave() {
        guard let browser, browser.workspace?.tool === self else { return }
        browser.closeWorkspace()
    }

    static func columns(_ width: CGFloat) -> Int { max(2, Int((width - 24) / 232)) }

    func handle(_ event: NSEvent) -> Bool {
        guard let browser, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if event.keyCode == 53 { back(); return true }
        guard let groups, !groups.isEmpty else { return false }
        let index = expanded == nil ? coverIndex : memberIndex
        let count = expanded.map { groups[$0].photos.count } ?? groups.count
        let step = Self.columns(browser.bounds.width)
        let next: Int
        switch event.keyCode {
        case 123: next = index - 1
        case 124: next = index + 1
        case 126: next = index - step
        case 125: next = index + step
        case 36, 76: if !event.isARepeat { activate(index) }; return true
        default: return false
        }
        if expanded == nil { coverIndex = min(max(0, next), count - 1) }
        else { memberIndex = min(max(0, next), count - 1) }
        return true
    }
}

private struct PhotoSetPanel: View {
    let pipeline: Pipeline
    @ObservedObject var session: PhotoSetSession

    private func header(_ groups: [SemanticPhotoSet]) -> some View {
        HStack(spacing: 14) {
            Button(action: session.leave) { Label("逐张浏览", systemImage: "rectangle") }
            if let i = session.expanded {
                Button(action: session.back) { Label("全部套图", systemImage: "square.stack") }
                Text("第 \(i + 1) 套  ·  \(groups[i].photos.count) 张").font(.headline)
                if groups[i].isFaceSuggestion { Text("相似人脸建议").foregroundStyle(Color(nsColor: gold)) }
            } else {
                Text("\(groups.count) 套  ·  \(session.visible) 张").font(.headline).monospacedDigit()
                if session.visible < session.total {
                    Text("已跳过 \(session.total - session.visible) 张排除、不可见或重复照片").font(.caption)
                }
            }
            Spacer()
            Text(session.title).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
        }.padding(.horizontal, 20).frame(height: 50)
    }

    private func card(_ shot: Shot, group: SemanticPhotoSet?, height: CGFloat, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            WorkspaceThumbnail(pipeline: pipeline, shot: shot).frame(height: height)
                .overlay(alignment: .topTrailing) {
                    if let group {
                        Label("\(group.photos.count) 张", systemImage: "square.stack.fill")
                            .font(.callout.weight(.medium)).monospacedDigit()
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .background(Color(nsColor: bg).opacity(0.86), in: Capsule())
                            .padding(9)
                    }
                }
            HStack {
                Text(group?.isPending == true ? "待整理" : shot.main).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                    .foregroundStyle(selected ? Color(nsColor: accent) : .primary)
                Spacer(minLength: 0)
                if group?.isFaceSuggestion == true {
                    Text("人脸建议").font(.caption).foregroundStyle(Color(nsColor: gold))
                } else {
                    Text(group?.day ?? shot.indexedCaptureDay ?? "日期未知").font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 4)
        }.padding(7)
            .background(Color(nsColor: selected ? active : bar), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Color(nsColor: accent) : .clear, lineWidth: 2))
            .help(shot.path(shot.main))
    }

    private func grid(_ groups: [SemanticPhotoSet], photos: [Shot]? = nil) -> some View {
        let count = photos?.count ?? groups.count
        let focus = photos == nil ? session.coverIndex : session.memberIndex
        return GeometryReader { geometry in
            let n = min(max(2, count), PhotoSetSession.columns(geometry.size.width))
            let height = min(340, (geometry.size.width - 40 - CGFloat(n - 1) * 14) / CGFloat(n) * 0.67)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: n), spacing: 14) {
                        ForEach(0..<count, id: \.self) { i in
                            let shot = photos?[i] ?? groups[i].cover
                            Button { session.activate(i) } label: {
                                card(shot, group: photos == nil ? groups[i] : nil, height: height, selected: i == focus)
                            }.buttonStyle(.plain).id(i)
                        }
                    }.padding(20)
                }
                .onAppear { if focus > 0 { proxy.scrollTo(focus, anchor: .center) } }
                .onChange(of: focus) { _, position in proxy.scrollTo(position) }
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let groups = session.groups {
                header(groups)
                Divider()
                if groups.isEmpty {
                    ContentUnavailableView("没有可显示的套图", systemImage: "square.stack",
                        description: Text("当前范围没有可浏览的照片。"))
                } else {
                    // Leave the cover grid mounted so Esc restores its exact scroll position.
                    ZStack {
                        grid(groups).opacity(session.expanded == nil ? 1 : 0)
                            .allowsHitTesting(session.expanded == nil).accessibilityHidden(session.expanded != nil)
                        if let index = session.expanded { grid(groups, photos: groups[index].photos) }
                    }
                }
                Divider()
                HStack {
                    Text(session.expanded == nil ? "按原结果顺序显示封面。相似人脸仅作建议，不修改标注。" : "组内保留原排序，点按照片可回到逐张选片。")
                    Spacer()
                    Text(session.expanded == nil ? "方向键选择    ↩ 展开    Esc 返回选片" : "方向键选择    ↩ 查看原片    Esc 返回套图")
                }.foregroundStyle(.secondary).font(.callout).padding(.horizontal, 20).frame(height: 40)
            } else if session.issue.isEmpty {
                ProgressView("正在整理可浏览的照片…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("套图暂不可用", systemImage: "square.stack")
                } description: { Text(session.issue) } actions: { Button("返回逐张浏览", action: session.leave) }
            }
        }
        .onExitCommand(perform: session.back)
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in session.checkAccess() }
    }
}

extension Browser {
    func showPhotoSets() {
        guard !searching, !transfers.busy, !clearingAnalysis else { toast("请等待当前任务完成"); return }
        guard !list.isEmpty else { toast("当前范围没有符合条件的照片"); return }
        do {
            let session = try PhotoSetSession(self)
            openWorkspace("按套图浏览", tool: session, PhotoSetPanel(pipeline: pipe, session: session))
            session.load()
        } catch { toast(error.localizedDescription) }
    }
}
