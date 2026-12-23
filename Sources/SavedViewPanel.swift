import SwiftUI

private extension SavedView {
    var detail: String {
        #if LUMA2
        let library = scope == .all ? "照片图库" : scope == .mac ? "本机" : "NAS"
        #else
        let library = scope == .all ? "去重全库" : scope == .mac ? "本机" : "NAS"
        #endif
        let sorting = order == .ascending ? "路径升序" : "路径降序"
        return [library, day, filter.title, search.isEmpty ? nil : search.title, sorting]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

final class AlbumSession: ObservableObject {
    private weak var browser: Browser?
    @Published private(set) var current: SavedView?
    @Published var sharePoseTerms = false
    @Published var order: SavedView.Order
    let saved: [SavedView]

    init(_ browser: Browser) throws {
        self.browser = browser
        let records = try browser.db.savedViews()
        saved = Array(records.filter { $0.name == nil }.prefix(1)) + records.filter { $0.name != nil }
        order = browser.searchOrder ?? .descending
        update()
    }

    func update() {
        guard let browser else { return }
        if current?.search.poseTerms != browser.photoSearch.poseTerms { sharePoseTerms = false }
        current = browser.searching ? nil : SavedView(
            scope: browser.locationFilter == .onMac || browser.onMac ? .mac : browser.combinesCopies ? .all : .nas,
            day: browser.day, filter: browser.filter, order: order, search: browser.photoSearch,
            photo: browser.current.flatMap { $0.evidence == nil ? nil : browser.db.identity($0) })
    }

    func store(_ view: SavedView, sharePoseTerms: Bool) throws {
        guard let browser, browser.albums === self, current?.id == view.id, browser.scanning == nil,
              !browser.macLoading, !browser.searching else { throw fault("当前范围已变化，请核对后保存") }
        guard browser.locationFilter == .all || browser.locationFilter == .onMac else {
            throw fault("单端位置条件只在这台 Mac 上生效，请选择全部位置后再保存共享相册")
        }
        try browser.db.saveView(view, sharePoseTerms: sharePoseTerms)
        browser.closeInspector()
        browser.searchOrder = view.order
        browser.rebuild(browser.current?.id)
        browser.toast("已存到本机 · 下次同步共享")
    }

    func choose(_ view: SavedView) {
        guard let browser, browser.albums === self else { return }
        browser.closeInspector()
        browser.openView(view)
    }
}

private struct SavedViewPanel: View {
    @ObservedObject var albums: AlbumSession
    @State private var name = ""
    @State private var error = ""

    private func store(album: Bool) {
        guard var value = albums.current else { return }
        value.order = albums.order
        if album {
            value.name = name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
            value.photo = nil
        }
        do { try albums.store(value, sharePoseTerms: albums.sharePoseTerms) }
        catch { self.error = error.localizedDescription }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let current = albums.current {
                    let consent = current.search.poseTerms.isEmpty || albums.sharePoseTerms
                    Text("当前范围和搜索条件").font(.headline)
                    Text(current.detail).foregroundStyle(.secondary)
                    if !current.search.poseTerms.isEmpty {
                        Toggle("同意同步以下姿势搜索词（含排除项）", isOn: $albums.sharePoseTerms)
                        Text(current.search.poseTerms.joined(separator: "、"))
                        Text("本机标注不会同步。各端按自己的标注筛选，结果可能不同。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("顺序", selection: $albums.order) {
                        Text("路径升序").tag(SavedView.Order.ascending)
                        Text("路径降序").tag(SavedView.Order.descending)
                    }.pickerStyle(.segmented)
                    Button("保存续选位置") { store(album: false) }.disabled(current.photo == nil || !consent)
                    HStack {
                        TextField("智能相册名称", text: $name)
                        Button("保存智能相册") { store(album: true) }.disabled(!consent)
                    }
                    Text("保存严格条件和名称，下次同步共享。相似人脸、画面描述、相似度排序、本机 AI 候选和临时参考不保存。")
                        .font(.caption).foregroundStyle(.secondary)
                } else { Text("正在更新范围…") }
                if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                Divider()
                if albums.saved.isEmpty { Text("还没有智能相册或续选位置").foregroundStyle(.secondary) }
                ForEach(albums.saved) { view in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(view.name ?? "上次续选位置").font(.headline)
                            Text(view.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(view.name == nil ? "继续选片" : "打开") { albums.choose(view) }
                    }
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension Browser {
    func openView(_ saved: SavedView) {
        var view = saved
        // Old local bookmarks can still carry filter ID 7. Keep the shared
        // schema unchanged and translate it only when opening the bookmark.
        let macFilter = view.filter == .done || view.scope == .mac
        if view.filter == .done { view.filter = .all }
        if macFilter { view.scope = .all }
        guard (try? view.validate()) != nil else { toast("无法识别共享筛选"); return }
        stopSlide()
        cancelWarm()
        if onMac || unified != (view.scope == .all) { history.removeAll() }
        onMac = false
        unified = view.scope == .all
        locationFilter = macFilter ? .onMac : .all
        pipe.source = root
        day = view.day
        filter = view.filter
        #if LUMA2
        resetSearchEditor()
        folderPath = ""
        checkedPhotos = []
        peopleFilter = nil
        #endif
        semanticQuery = nil
        photoSearch = view.search
        searchOrder = view.order
        prefs.set(unified, forKey: "unified")
        prefs.set(onMac, forKey: "onMac")
        prefs.set(day, forKey: dayKey)
        sideY = 0
        folded.removeAll()
        rebuild(resume: view.photo)
        if view.hidden == true { toast("上次照片仅限其他设备或已移出共享图库，当前不可见") }
    }

    func showSavedViews() {
        guard scanning == nil, !macLoading, !searching else { toast("请等待图库更新完成"); return }
        do {
            let session = try AlbumSession(self)
            openInspector(.albums)
            albums = session
            hostInspector(SavedViewPanel(albums: session))
        } catch { toast("无法读取智能相册 · " + error.localizedDescription) }
    }
}
