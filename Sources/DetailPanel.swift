import SwiftUI

// Limit rapid arrow-key navigation to one outstanding original decode.
private actor DetailReader {
    static let shared = DetailReader()
    func read(_ shot: Shot, directory: URL, access: AnalysisAccess?) throws -> DetailPhoto {
        try Task.checkCancellation()
        return try DetailPhoto.open(shot, directory: directory, access: access)
    }
}

private struct DetailPane: View {
    let browser: Browser
    let session: DetailSession
    let shot: Shot
    let locked: Bool
    @Binding var pair: DetailComparison
    @Environment(\.displayScale) private var displayScale
    @State private var photo: DetailPhoto?
    @State private var error = ""
    @State private var drag = CGSize.zero

    private var pane: Binding<DetailComparison.Pane> { locked ? $pair.reference : $pair.candidate }

    private func load() async {
        func selected() -> Bool {
            browser.workspace?.tool === session && (locked || session.photos[session.index].cacheID == shot.cacheID)
        }
        guard selected() else { return }
        let directory = browser.db.directory
        let access = try? browser.currentAnalysisAccess()
        let generation = browser.analysisGeneration
        func valid() -> Bool {
            !browser.clearingAnalysis && !browser.transfers.busy && generation == browser.analysisGeneration &&
                (try? browser.currentAnalysisAccess()) == access
        }
        do {
            let item = try await DetailReader.shared.read(shot, directory: directory, access: access)
            guard !Task.isCancelled, selected() else { return }
            if item.people.isEmpty { photo = item; return }
            if valid() { photo = item }
            while valid() {
                try await Task.sleep(for: .seconds(2))
                let current = await Task.detached { [shot] in
                    item.current(shot, directory: directory, access: access)
                }.value
                guard !Task.isCancelled, selected() else { return }
                if !current { break }
            }
            guard selected() else { return }
            pane.wrappedValue = .init()
            photo = nil
            error = "画面、检测或权限已变化，请重新打开对比"
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func canvas(_ image: CGImage, size: CGSize) -> some View {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let scale = pair.zoom.map { $0 / displayScale } ?? min(size.width / w, size.height / h)
        let pixels = CGSize(width: w * scale, height: h * scale)
        let point = pane.wrappedValue.center
        let dx = (point.x - 0.5) * pixels.width, dy = (point.y - 0.5) * pixels.height
        let fit = pair.zoom == nil
        return ZStack {
            Image(decorative: image, scale: 1).resizable()
                .frame(width: pixels.width, height: pixels.height)
                .offset(x: fit ? 0 : -dx, y: fit ? 0 : -dy)
            if fit {
                Image(systemName: "scope").font(.title).foregroundStyle(.yellow)
                    .shadow(radius: 2).offset(x: dx, y: dy)
            }
        }.frame(width: size.width, height: size.height).background(Color(nsColor: bg))
            .clipped().contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3).onChanged { event in
                guard !fit else { return }
                let change = CGSize(width: event.translation.width - drag.width,
                                    height: event.translation.height - drag.height)
                drag = event.translation
                browser.selectingPhotos()
                pair.pan(change, in: pixels, locked: locked)
            }.onEnded { _ in drag = .zero })
            .onTapGesture { location in
                let x = (location.x - size.width / 2) / pixels.width + (fit ? 0.5 : point.x)
                let y = (location.y - size.height / 2) / pixels.height + (fit ? 0.5 : point.y)
                guard (0...1).contains(x), (0...1).contains(y) else { return }
                browser.selectingPhotos()
                pane.wrappedValue.select(nil)
                pane.wrappedValue.center = CGPoint(x: x, y: y)
            }
    }

    private func menu(_ people: [DetailPhoto.Person]) -> some View {
        let selected = people.firstIndex { $0 == pane.wrappedValue.person }
        return Menu(selected.map { "人物 \($0 + 1)" } ?? "手动定位") {
            Button("手动定位") { pane.wrappedValue.select(nil) }
            ForEach(people.indices, id: \.self) { i in
                let point = people[i].face
                Button("人物 \(i + 1) · 横 \(Int(point.x * 100))%  纵 \(Int(point.y * 100))%") {
                    pane.wrappedValue.select(people[i])
                }
            }
        }.frame(width: 120)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Label(locked ? "锁定参考" : "当前候选", systemImage: locked ? "lock.fill" : "photo")
                    .font(.callout.bold()).foregroundStyle(Color(nsColor: locked ? gold : accent))
                Text(shot.main).lineLimit(1).truncationMode(.middle).help(shot.path(shot.main))
                Spacer()
                if let photo, !photo.people.isEmpty { menu(photo.people) }
                else if photo != nil { Text("手动定位").foregroundStyle(.secondary) }
            }.padding(.horizontal, 8).frame(height: 30)
            GeometryReader { geometry in
                ZStack {
                    Color(nsColor: bg)
                    if let photo { canvas(photo.image, size: geometry.size) }
                    else if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                    else { ProgressView("读取原大…") }
                }
            }
            Text(pane.wrappedValue.person.map { $0.eyes == nil ? "眼部不清，暂定位到脸，可点按修正" : "眼部为估计位置，可点按修正" }
                ?? "可在图上直接点选位置").font(.caption).foregroundStyle(.secondary)
        }.task { await load() }
    }
}

final class DetailSession: ObservableObject, WorkspaceTool {
    private weak var browser: Browser?
    let photos: [Shot]
    let locked: Int
    @Published private(set) var index: Int
    @Published var pair = DetailComparison()

    init(_ browser: Browser) {
        self.browser = browser
        photos = browser.list
        locked = browser.index
        index = locked + 1 < photos.count ? locked + 1 : locked - 1
    }

    func next(_ delta: Int) -> Int? {
        let i = index + delta == locked ? index + 2 * delta : index + delta
        return photos.indices.contains(i) ? i : nil
    }

    func step(_ delta: Int) {
        guard browser?.workspace?.tool === self, let next = next(delta) else { return }
        browser?.selectingPhotos()
        pair.changeCandidate()
        index = next
    }

    func open() {
        guard let browser, browser.workspace?.tool === self else { return }
        let shot = photos[index]
        browser.closeWorkspace(forSelection: true)
        guard !browser.searching, let position = browser.list.firstIndex(where: { $0.cacheID == shot.cacheID && $0.id == shot.id })
        else { browser.toast("对比范围已变化，请重新选择"); return }
        browser.switchMode(false)
        browser.select(position, reset: true)
    }

    func handle(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 123, 126: step(-1)
        case 124, 125: step(1)
        case 36, 76: if !event.isARepeat { open() }
        case 6: if !event.isARepeat { pair.zoom = pair.zoom == nil ? 1 : nil }
        default: return false
        }
        return true
    }
}

private struct DetailPanel: View {
    let browser: Browser
    @ObservedObject var session: DetailSession

    private func step(_ delta: Int) -> some View {
        Button { session.step(delta) } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right").frame(width: 20)
        }.disabled(session.next(delta) == nil)
            .help(delta < 0 ? "上一张候选  ←" : "下一张候选  →")
            .keyboardShortcut(delta < 0 ? .leftArrow : .rightArrow, modifiers: [])
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                step(-1)
                Text("\(session.index + 1) / \(session.photos.count)").monospacedDigit()
                step(1)
                Spacer()
                Button("适应") { session.pair.zoom = nil }
                Button("脸") { session.pair.focus(.face) }
                Button("眼部") { session.pair.focus(.eyes) }
                Toggle("联动平移", isOn: $session.pair.linked)
                Spacer()
                Button("−") { session.pair.zoom = max(0.125, (session.pair.zoom ?? 1) / 2) }
                Button("原大") { session.pair.zoom = 1 }
                Button("＋") { session.pair.zoom = min(8, (session.pair.zoom ?? 1) * 2) }
                Text(session.pair.zoom.map { "\(Int($0 * 100))%" } ?? "适应").monospacedDigit().frame(width: 54)
            }.padding(.horizontal, 8)
            Divider()
            HStack(spacing: 8) {
                DetailPane(browser: browser, session: session, shot: session.photos[session.locked], locked: true, pair: $session.pair)
                DetailPane(browser: browser, session: session, shot: session.photos[session.index], locked: false, pair: $session.pair)
                    .id(session.index)
            }
            Divider()
            HStack {
                Text("← → 切换候选    Z 原大 / 适应    分别点选两图位置，再放大拖动对齐。")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("查看当前图", action: session.open).keyboardShortcut(.defaultAction)
            }.padding(.horizontal, 8)
        }.padding(12)
            .onChange(of: session.pair.zoom) { _, _ in browser.selectingPhotos() }
    }
}

extension Browser {
    func compareDetails() {
        guard current != nil, list.count > 1 else { toast("请选择至少有两张照片的范围"); return }
        guard !searching, !transfers.busy, !clearingAnalysis else { toast("请等待当前任务完成"); return }
        selectingPhotos()
        let session = DetailSession(self)
        openWorkspace("锁图对比", tool: session, DetailPanel(browser: self, session: session))
    }
}
