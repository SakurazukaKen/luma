import SwiftUI
import UniformTypeIdentifiers

extension Browser {
    func showCharacters() {
        openWorkspace("角色资料库", editsPeople: true, CosPanel(browser: self))
    }
}

private struct CosPanel: View {
    let browser: Browser
    @State private var notice = ""
    private var library: CosLibrary { browser.db.cosLibrary }
    @State private var items: [CosEntry] = []
    @State private var showHistory = false
    @State private var references = [CosReference]()
    @State private var focused = Set<String>()
    @State private var filterKind: CosEntry.Kind?
    @State private var query = ""
    @State private var selected: CosEntry?
    @State private var creating = false
    @State private var records = [PeopleEdit]()
    @State private var photos = [String: Shot]()
    @State private var names = [String: String]()
    @State private var kind = CosEntry.Kind.work
    @State private var name = ""
    @State private var links = [String]()
    @State private var aliases = ""
    @State private var traits = ""
    @State private var alternatives = ""
    @State private var style = "未知"
    @State private var source = ""
    @State private var image: Data?
    @State private var imageURL: URL?
    @State private var authorized = false

    var body: some View {
        if showHistory {
            CosHistoryPanel(browser: browser) { showHistory = false }
        } else {
            catalog.onAppear { refresh() }
        }
    }

    private func select(_ entry: CosEntry?) {
        selected = entry
        records = []
        guard let entry else { return }
        do { records = try browser.db.appearances(for: entry) }
        catch { notice = error.localizedDescription }
    }

    private var catalog: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button("模特档案") { browser.showModels() }
                TextField("查找名称或别名", text: $query)
                Button("新建资料") { creating = true }.buttonStyle(.borderedProminent)
                Button("重查历史") { showHistory = true }
                Menu("更多") {
                    Button("恢复素材…", action: recover)
                    Button("刷新") { refresh() }
                    Button("导入 JSON…") {
                        choose(.json) { data, _ in
                            try library.importJSON(data)
                            query = ""
                            refresh()
                        }
                    }
                }.fixedSize()
            }.disabled(creating)
            if !notice.isEmpty { Text(notice).textSelection(.enabled).foregroundStyle(.orange) }
            HStack(spacing: 18) {
                VStack {
                    Picker("分类", selection: $filterKind) {
                        Text("全部").tag(CosEntry.Kind?.none)
                        ForEach(CosEntry.Kind.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                    }.pickerStyle(.segmented).labelsHidden()
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(items.filter(matches)) { item in
                                Button { select(item) } label: {
                                    HStack {
                                        Text(item.type.rawValue).font(.caption.bold()).foregroundStyle(.secondary)
                                        Text(item.name).bold()
                                        Spacer()
                                        if let style = item.style { Text(style).font(.caption) }
                                    }.padding(11).background(selected?.id == item.id ? Color.accentColor.opacity(0.18) : .clear,
                                                             in: RoundedRectangle(cornerRadius: 8))
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }.frame(width: 275).disabled(creating)
                Divider()
                ScrollView {
                    if creating { form }
                    else if let selected { details(selected) }
                    else {
                        ContentUnavailableView("还没有角色资料", systemImage: "theatermasks",
                            description: Text("从新建作品开始，再关联角色与服装。"))
                    }
                }.frame(maxWidth: .infinity)
            }
        }.padding(22).onChange(of: filterKind) { _, _ in select(items.first(where: matches)) }
        .onChange(of: query) { _, _ in select(items.first(where: matches)) }
    }

    private func details(_ item: CosEntry) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(item.type.rawValue + "  /  " + (item.style ?? "资料")).foregroundStyle(.secondary)
            Text(item.name).font(.largeTitle.bold())
            if item.pending { Text("待核候选　" + item.candidates.joined(separator: "、")).foregroundStyle(.orange) }
            let summary = (item.aliases ?? []) + (item.traits ?? [])
            if !summary.isEmpty { Text(summary.joined(separator: "、")).foregroundStyle(.secondary) }
            ForEach(CosEntry.Kind.allCases, id: \.self) { type in
                let related = items.filter { $0.type == type && (($0.links ?? []).contains(item.id) || (item.links ?? []).contains($0.id)) }
                if !related.isEmpty {
                    HStack {
                        Text(type.rawValue).bold()
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(related) { child in
                                    Button(child.name) { select(child) }
                                }
                            }
                        }
                    }
                }
            }
            if item.type != .costume {
                Button("＋ 添加关联" + (item.type == .series ? "作品" : item.type == .work ? "角色" : "服装")) {
                    kind = item.type == .series ? .work : item.type == .work ? .character : .costume
                    links = [item.id]
                    creating = true
                }
            }
            Divider()
            if item.authorized == true, let data = item.image, let preview = NSImage(data: data) {
                Image(nsImage: preview).resizable().scaledToFit().frame(height: 180)
            }
            if let source = item.source { Text("出处　" + source) }
            if item.type != .series {
                referenceControls(item)
                Divider()
                AppearanceGallery(browser: browser, records: records, photos: photos, catalog: items.indexed, names: names)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("新建资料", systemImage: "plus.circle.fill").font(.title2.bold())
            Picker("类型", selection: $kind) {
                ForEach(CosEntry.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            .onChange(of: kind) { _, _ in links.removeAll() }
            TextField("名称", text: $name)
            if kind == .costume {
                Picker("造型", selection: $style) {
                    ForEach(CosEntry.styles, id: \.self) { Text($0).tag($0) }
                }
            }
            Text("多项用逗号分隔").foregroundColor(.secondary)
            if kind != .series {
                Menu("从已有资料添加关联") {
                    ForEach(items.filter { allowedLink($0.type) }) { entry in
                        Button(linkName(entry.id)) {
                            if !links.contains(entry.id) { links.append(entry.id) }
                        }
                    }
                }
                ForEach(links, id: \.self) { key in
                    Button(linkName(key), systemImage: "xmark.circle") { links.removeAll { $0 == key } }
                }
            }
            TextField("多语别名", text: $aliases)
            TextField("特征", text: $traits)
            TextField("有歧义时填写待核候选名称", text: $alternatives)
            TextField("出处（附图必填）", text: $source)
            HStack {
                Button("选择参考图…") {
                    choose(.image) { image = $0; imageURL = $1; authorized = false }
                }
                if image != nil {
                    Button("移除") { image = nil; imageURL = nil; authorized = false }
                }
            }
            if image != nil { Toggle("我有权使用此参考图", isOn: $authorized) }
            HStack {
                Button("取消") { resetForm() }
                Button("保存到本机", action: save).buttonStyle(.borderedProminent)
                    .disabled(name.isEmpty || (image != nil && !authorized))
            }
        }.frame(maxWidth: 440, alignment: .leading).padding()
    }

    private func resetForm() {
        creating = false
        name = ""; links = []; aliases = ""; traits = ""; alternatives = ""
        source = ""; image = nil; imageURL = nil; authorized = false; style = "未知"
    }

    private func refresh(_ change: () throws -> Void = {}) {
        do {
            notice = ""
            try change()
            items = try library.entries()
            focused = try library.focusedWorks()
            references = try library.references()
            photos = browser.loadedPortraits
            names = Dictionary(uniqueKeysWithValues: try browser.db.profiles().map { ($0.id.uuidString, $0.profile!.cn) })
            select(items.first { $0.id == selected?.id } ?? items.first { $0.type == .work } ?? items.first)
        } catch { notice = error.localizedDescription }
    }

    @ViewBuilder private func referenceControls(_ item: CosEntry) -> some View {
        HStack {
            if item.type == .work {
                let enabled = focused.contains(item.id)
                Button(enabled ? "取消关注" : "关注作品") {
                    refresh { try library.focus(item.id, enabled: !enabled) }
                }
            }
            Menu("授权本机 AI 参考…") {
                ForEach(CosReference.Kind.allCases, id: \.self) { kind in
                    Button(kind.rawValue + "…") { grant(item, kind) }
                }
            }.fixedSize()
        }.buttonStyle(.borderless)
        ForEach(references.filter { $0.entry == item.id }) { ref in
            ReferencePreview(browser: browser, reference: ref).id(ref.id)
            HStack {
                Text([ref.kind.rawValue, ref.source, ref.url.lastPathComponent].joined(separator: " · "))
                    .help(ref.url.path)
                Spacer()
                if ref.subject == nil {
                    Button("备份素材…") { backup(ref) }.buttonStyle(.borderless)
                    Button("更新公开参考…") { grant(item, ref.kind, replacing: ref) }.buttonStyle(.borderless)
                }
                Button("撤销授权") { refresh { try library.revoke(ref.id) } }.buttonStyle(.borderless)
            }
        }
    }

    private func backup(_ ref: CosReference) {
        guard let folder = browser.folderPanel("选择参考素材备份目录（服务端每日归档请选 DATA/references）"),
              browser.confirm("单独授权备份参考素材", """
              将「\(ref.url.lastPathComponent)」的原始字节（含文件内元数据）、出处和资料关联以明文写入
              \(folder.path)
              请确认有权备份并限制目录访问。撤销本机 AI 授权不会移除已有备份。
              """, "授权并备份") else { return }
        refresh {
            let path = try library.backupMaterial(ref.id, into: folder, access: browser.currentAnalysisAccess())
            notice = "素材备份已核验 · " + path.path
        }
    }

    private func recover() {
        let picker = NSOpenPanel()
        picker.message = "选择可信的 .lumaref 素材备份。请先同步角色资料。"
        guard picker.runModal() == .OK, let url = picker.url else { return }
        refresh {
            let material = try library.restoreMaterial(url, access: browser.currentAnalysisAccess())
            guard let ext = material.fileExtension else { throw fault("素材格式不支持") }
            let save = NSSavePanel()
            save.nameFieldStringValue = "reference-" + UUID().uuidString + "." + ext
            save.message = """
            \(material.entry.name) · \(material.entry.id) · \(material.kind.rawValue)
            出处　\(material.source)
            仅提取到新文件。若要用于 AI，请核对后重新授权。
            """
            guard save.runModal() == .OK, let target = save.url else { return }
            try material.image.write(to: target, options: .withoutOverwriting)
            query = material.entry.id
        }
    }

    private func grant(_ item: CosEntry, _ kind: CosReference.Kind, replacing: CosReference? = nil) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = replacing != nil ? "选择已获授权的新版公开参考图。确认后将替换原授权，原文件保留。" :
            "选择单人" + kind.rawValue + "原文件，每次使用时会重新核验授权与内容。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let source = cosGrantSource("将「" + url.lastPathComponent + "」用于「" + item.name + "」的" +
                                          kind.rawValue + "匹配。", initial: replacing?.source ?? item.source ?? "") else { return }
        refresh {
            let access = try browser.currentAnalysisAccess()
            if let replacing {
                try library.updateReference(replacing.id, with: url, source: source, access: access)
            } else {
                try library.authorize(url, for: item.id, kind: kind, source: source, access: access)
            }
        }
    }

    private func linkName(_ id: String) -> String {
        guard let entry = items.first(where: { $0.id == id }) else { return id }
        return entry.type.rawValue + " · " + entry.name
    }

    private func allowedLink(_ type: CosEntry.Kind) -> Bool {
        switch kind {
        case .series: return false
        case .work: return type == .series
        case .character: return type == .work
        case .costume: return type == .work || type == .character
        }
    }

    private func matches(_ item: CosEntry) -> Bool {
        guard filterKind == nil || filterKind == item.type else { return false }
        return query.isEmpty || ([item.id, item.name] + (item.aliases ?? [])).contains { $0.localizedCaseInsensitiveContains(query) }
    }

    private func choose(_ type: UTType, perform: (Data, URL) throws -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [type]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try perform(browser.currentAnalysisAccess().reference(url), url) } catch { notice = error.localizedDescription }
    }

    private func save() {
        func parts(_ value: String) -> [String] {
            value.components(separatedBy: CharacterSet(charactersIn: ",，"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        do {
            notice = ""
            if let imageURL, try browser.currentAnalysisAccess().reference(imageURL) != image {
                throw fault("参考图已变化，请重新选择并确认授权")
            }
            let id = UUID().uuidString
            try library.add(CosEntry(id: id, type: kind, name: name,
                                     links: kind == .series ? [] : links, style: kind == .costume ? style : nil,
                                     aliases: parts(aliases), traits: parts(traits), alternatives: parts(alternatives),
                                     source: source.isEmpty ? nil : source, authorized: authorized, image: image))
            items = try library.entries()
            resetForm()
            select(items.first { $0.id == id })
        } catch { notice = error.localizedDescription }
    }
}

func cosGrantSource(_ description: String, initial: String) -> String? {
    let alert = NSAlert()
    alert.messageText = "授权本机 AI 参考"
    alert.informativeText = description + "仅保存来源、授权及核验信息。可在角色资料库中撤销。"
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    field.placeholderString = "填写出处或授权依据（必填）"
    field.stringValue = initial
    alert.accessoryView = field
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: "我有使用权，授权")
    return alert.runModal() == .alertSecondButtonReturn ? field.stringValue : nil
}

private struct ReferencePreview: View {
    let browser: Browser
    let reference: CosReference
    @State private var preview: CGImage?
    @State private var unavailable = false

    private func current(_ access: AnalysisAccess) -> Bool {
        guard (try? browser.currentAnalysisAccess()) == access,
              let stored = try? browser.db.cosLibrary.references().first(where: { $0.id == reference.id }),
              stored.digest == reference.digest, stored.url == reference.url else { return false }
        if let subject = reference.subject { return (try? browser.db.referenceIsCurrent(subject)) == true }
        return true
    }

    var body: some View {
        Group {
            if let preview { Image(decorative: preview, scale: 1).resizable().scaledToFit().frame(height: 150) }
            else { Text(unavailable ? "参考图无法核验" : "核验授权与参考图…").foregroundStyle(.secondary) }
        }.task {
            guard let access = try? browser.currentAnalysisAccess(), current(access) else { unavailable = true; return }
            let generation = browser.analysisGeneration
            let image = await Task.detached { [reference] in try? reference.image(access, size: 480) }.value
            guard !Task.isCancelled, generation == browser.analysisGeneration, current(access) else { return }
            preview = image
            unavailable = image == nil
        }.onReceive(NotificationCenter.default.publisher(for: .cosHistoryInvalidated)) { _ in
            preview = nil
            unavailable = true
        }
    }
}
