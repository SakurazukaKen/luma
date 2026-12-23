import SwiftUI

#if LUMA2
struct SortPicker: View {
    @Binding var order: SavedView.Order
    var body: some View {
        Picker("排序", selection: $order) {
            ForEach(SavedView.Order.allCases, id: \.self) { Text($0.title).tag($0) }
        }
    }
}
#endif

private extension SavedView {
    var detail: String {
        #if LUMA2
        let library = scope == .all ? "照片图库" : scope == .mac ? "本机" : "NAS"
        #else
        let library = scope == .all ? "去重全库" : scope == .mac ? "本机" : "NAS"
        #endif
        var sorting = semantic?.title ?? order.title
        #if LUMA2
        if let people {
            let count = people.ids.count - people.excluded.count
            let mode = people.mode == .all ? "同框" : "任意"
            sorting = "\(mode) \(count) 人 · 排除 \(people.excluded.count) 人 · " + sorting
        }
        #endif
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
        #if LUMA2
        order = browser.searchOrder ?? .timeDescending
        #else
        order = browser.searchOrder ?? .descending
        #endif
        update()
    }

    func update() {
        guard let browser else { return }
        if current?.search.poseTerms != browser.photoSearch.poseTerms { sharePoseTerms = false }
        current = browser.searching ? nil : SavedView(
            scope: browser.locationFilter == .onMac || browser.onMac ? .mac : browser.combinesCopies ? .all : .nas,
            day: browser.day, filter: browser.filter, order: order, search: browser.photoSearch,
            photo: browser.current.flatMap { $0.evidence == nil ? nil : browser.db.identity($0) })
        #if LUMA2
        current?.semantic = browser.semanticQuery
        current?.people = browser.peopleFilter.map(SavedPeople.init)
        #endif
    }

    #if LUMA2
    var activeName: String? { browser?.activeAlbum?.name }

    func updateAlbum() throws {
        guard var value = current, let album = browser?.activeAlbum, let name = album.name else {
            throw fault("请先打开要更新的智能相册")
        }
        value.name = name
        value.photo = nil
        value.order = order
        try store(value, sharePoseTerms: sharePoseTerms, updating: album.id)
    }

    var localOnly: Bool {
        guard var value = current else { return false }
        value.order = order
        return value.localOnly
    }
    #endif

    func store(_ view: SavedView, sharePoseTerms: Bool, updating: UUID? = nil) throws {
        guard let browser, browser.albums === self, current?.id == view.id, browser.scanning == nil,
              !browser.macLoading, !browser.searching else { throw fault("当前范围已变化，请核对后保存") }
        guard browser.locationFilter == .all || browser.locationFilter == .onMac else {
            throw fault("单端位置条件只在这台 Mac 上生效，请选择全部位置后再保存共享相册")
        }
        var view = view
        #if LUMA2
        if let updating {
            guard browser.activeAlbum?.id == updating, view.name == browser.activeAlbum?.name else {
                throw fault("当前相册已变化，请重新确认")
            }
            view.id = updating
            view.localRevision = true
        }
        #endif
        try browser.db.saveView(view, sharePoseTerms: sharePoseTerms)
        #if LUMA2
        if view.name != nil { browser.activeAlbum = view }
        if browser.searchSession?.changed == false { browser.searchSession?.order = view.order }
        #endif
        browser.closeInspector()
        browser.searchOrder = view.order
        browser.rebuild(browser.current?.id)
        browser.toast(view.localOnly ? "已保存到这台 Mac" : "已存到本机 · 下次同步共享")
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
                    #if LUMA2
                    let needsConsent = !albums.localOnly && !current.search.poseTerms.isEmpty
                    #else
                    let needsConsent = !current.search.poseTerms.isEmpty
                    #endif
                    let consent = !needsConsent || albums.sharePoseTerms
                    Text("当前范围和搜索条件").font(.headline)
                    Text(current.detail).foregroundStyle(.secondary)
                    if needsConsent {
                        Toggle("同意同步以下姿势搜索词（含排除项）", isOn: $albums.sharePoseTerms)
                        Text(current.search.poseTerms.joined(separator: "、"))
                        Text("本机标注不会同步。各端按自己的标注筛选，结果可能不同。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    #if LUMA2
                    SortPicker(order: $albums.order)
                    if let name = albums.activeName {
                        Button("更新「" + name + "」· 仅本机") {
                            do { try albums.updateAlbum() }
                            catch { self.error = error.localizedDescription }
                        }
                    }
                    #else
                    Picker("顺序", selection: $albums.order) {
                        Text("路径升序").tag(SavedView.Order.ascending)
                        Text("路径降序").tag(SavedView.Order.descending)
                    }.pickerStyle(.segmented)
                    #endif
                    Button("保存续选位置") { store(album: false) }.disabled(current.photo == nil || !consent)
                    HStack {
                        TextField("智能相册名称", text: $name)
                        #if LUMA2
                        Button(albums.activeName == nil ? "保存智能相册" : "另存为") { store(album: true) }.disabled(!consent)
                        #else
                        Button("保存智能相册") { store(album: true) }.disabled(!consent)
                        #endif
                    }
                    #if LUMA2
                    Text(albums.localOnly ? "仅保存在这台 Mac 上，重开时按已提交的条件重新搜索。" : "按已提交的条件保存，下次同步共享。")
                        .font(.caption).foregroundStyle(.secondary)
                    #else
                    Text("保存严格条件和名称，下次同步共享。相似人脸、画面描述、相似度排序、本机 AI 候选和临时参考不保存。")
                        .font(.caption).foregroundStyle(.secondary)
                    #endif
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
        activeAlbum = view.name == nil ? nil : view
        folderPath = ""
        checkedPhotos = []
        peopleFilter = view.people?.filter
        #endif
        semanticQuery = view.semantic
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
