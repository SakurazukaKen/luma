import SwiftUI

final class Organizer: ObservableObject {
    private weak var browser: Browser?
    @Published private(set) var shot: Shot?
    @Published private(set) var fields = Set<String>()
    @Published private(set) var selected = Set<String>()
    @Published private(set) var conflicts = Set<String>()
    @Published var kind = "tag:"
    @Published var name = ""
    @Published var warning = ""
    private var drafts = [String: String]()

    init(_ browser: Browser) {
        self.browser = browser
        let identities = browser.db.identities!
        for (photo, names) in identities.fields {
            for field in names where identities.current[RatingChange.key(photo, field)]?.stars == 1 {
                fields.insert(field)
            }
        }
        update()
    }

    func update() {
        guard let browser else { return }
        let next = browser.current.flatMap { $0.evidence == nil ? nil : $0 }
        if next?.cacheID != shot?.cacheID {
            if let shot { drafts[shot.cacheID] = name.isEmpty ? nil : name }
            name = next.flatMap { drafts[$0.cacheID] } ?? ""
            warning = ""
        }
        shot = next
        let scene = next.map { SceneMarks(browser.db, on: $0) }
        selected = scene?.fields ?? []
        conflicts = scene?.conflicts ?? []
        fields.formUnion(selected)
    }

    func change(_ field: String, present: Bool) throws {
        guard let browser, browser.organizer === self, let shot, browser.current?.cacheID == shot.cacheID else {
            throw fault("请重新核对当前照片")
        }
        let field = field.precomposedStringWithCanonicalMapping
        let edit = try browser.db.mark(shot, field, present)
        browser.history.append(UndoEntry(shot, edit))
        fields.insert(field)
        if browser.photoSearch.collection != nil || browser.photoSearch.usesScene {
            browser.rebuild(shot.id, at: browser.index)
        } else { update() }
        browser.needsDisplay = true
    }

    func add() {
        let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = shot?.cacheID
        do {
            guard !text.isEmpty else { throw fault("请填写名称") }
            try change(kind + text, present: true)
            if let id { drafts[id] = nil }
            if id == shot?.cacheID { name = "" }
            warning = ""
        } catch { warning = error.localizedDescription }
    }

    func identifyCurrent() {
        guard let browser, browser.organizer === self, let current = browser.current else { return }
        browser.withIdentified([current])
    }

    func editBatch() {
        guard let browser, browser.organizer === self else { return }
        browser.batchEdit()
    }

    func browse(_ field: String?) {
        guard let browser, browser.organizer === self else { return }
        browser.closeInspector()
        browser.showUnifiedLibrary()
        if let field { browser.applySearch(PhotoSearch(collection: field)) }
    }
}

private struct CollectionPanel: View {
    @ObservedObject var organizer: Organizer
    @FocusState private var naming: Bool

    private func change(_ field: String, _ present: Bool) {
        do {
            try organizer.change(field, present: present)
            organizer.warning = ""
        } catch { organizer.warning = error.localizedDescription }
    }

    private func row(_ field: String) -> some View {
        let selected = organizer.selected.contains(field)
        let favorite = field == "favorite"
        let symbol = favorite ? (selected ? "heart.fill" : "heart") : field.hasPrefix("album:") ? "rectangle.stack" : "tag"
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 18)
                Text(PhotoCollection.title(field)).lineLimit(2).help(PhotoCollection.title(field))
                Spacer(minLength: 0)
                if organizer.shot != nil && !organizer.conflicts.contains(field) {
                    Button(selected ? "移除" : "添加") { change(field, !selected) }
                }
                Button("查看") { organizer.browse(field) }
            }.foregroundStyle(selected ? Color(nsColor: accent) : .primary)
            if organizer.conflicts.contains(field) {
                HStack {
                    Text("归属冲突").foregroundStyle(.orange)
                    Button("保留") { change(field, true) }
                    Button("移除") { change(field, false) }
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let shot = organizer.shot {
                Text(shot.main).font(.headline).lineLimit(1).truncationMode(.middle)
                row("favorite")
                Divider()
                Picker("类型", selection: $organizer.kind) {
                    Text("标签").tag("tag:")
                    Text("普通相册").tag("album:")
                    Text("背景元素").tag("tag:" + SceneMarks.backgroundPrefix)
                }.pickerStyle(.segmented).labelsHidden()
                HStack {
                    TextField(organizer.kind.hasSuffix(SceneMarks.backgroundPrefix) ? "例如竹林、雪山或灯笼" : "填写名称",
                              text: $organizer.name)
                        .focused($naming).onSubmit(organizer.add)
                    Button("添加", action: organizer.add)
                }
                Text("仅修改这张照片的归属，原片和评分保持不变。").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("整理当前照片", action: organizer.identifyCurrent)
                row("favorite")
            }
            if !organizer.warning.isEmpty { Text(organizer.warning).foregroundStyle(.orange) }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(organizer.fields.union(organizer.conflicts).subtracting(["favorite"]).sorted(), id: \.self) { field in
                        row(field)
                    }
                    if organizer.fields.subtracting(["favorite"]).isEmpty {
                        Text("还没有标签或普通相册").foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            HStack {
                Button("显示全部照片") { organizer.browse(nil) }
                Spacer()
                Button(action: organizer.editBatch) { Label("批量修改", systemImage: "checklist") }
                    .help("预览并修改当前筛选范围的评分和标签")
            }
        }.padding(16)
        .onAppear { if organizer.kind.hasSuffix(SceneMarks.backgroundPrefix) { naming = true } }
    }
}

extension Browser {
    func showCollections(background: Bool = false) {
        openInspector(.organize)
        let session = Organizer(self)
        if background { session.kind = "tag:" + SceneMarks.backgroundPrefix }
        organizer = session
        hostInspector(CollectionPanel(organizer: session))
        if let current { withIdentified([current]) }
    }
}
