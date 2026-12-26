import Combine
import SwiftUI
import JavaScriptCore

struct SearchDraft {
    enum Field: String, CaseIterable {
        case text = "文件名或路径", filename = "文件名", path = "文件夹路径", camera = "相机", lens = "镜头"
        case model = "模特", work = "作品", character = "角色", costume = "服装", together = "模特同框"
        case hair = "发色", clothing = "服装颜色", iris = "瞳色", pose = "姿势"
        case pitch = "机位", background = "背景"
        case day = "拍摄日期", stars = "星级", focal = "实际焦距 (mm)", equivalent = "35 mm 等效 (mm)"

        var hint: String? {
            switch self {
            case .day: return "YYYY-MM-DD"
            case .stars: return "0 至 5"
            case .focal, .equivalent: return "毫米"
            default: return nil
            }
        }
    }

    struct Row: Identifiable {
        let id = UUID()
        var field: Field {
            didSet {
                if oldValue != field && (oldValue == .pitch || oldValue == .pose || [.pitch, .background, .pose].contains(field)) {
                    lower = ""
                    upper = ""
                }
            }
        }
        var lower = "", upper = ""
        var excluded: Bool

        init(_ rule: PhotoRule = .text(""), excluded: Bool = false) {
            self.excluded = excluded
            switch rule {
            case .model(let value): field = .model; lower = value
            case .work(let value): field = .work; lower = value
            case .character(let value): field = .character; lower = value
            case .costume(let value): field = .costume; lower = value
            case .together(let value): field = .together; lower = value
            case .hair(let value): field = .hair; lower = value
            case .clothing(let value): field = .clothing; lower = value
            case .iris(let value): field = .iris; lower = value
            case .pose(let value): field = .pose; lower = value
            case .pitch(let value): field = .pitch; lower = value.rawValue
            case .background(let value): field = .background; lower = value
            case .text(let value): field = .text; lower = value
            case .filename(let value): field = .filename; lower = value
            case .path(let value): field = .path; lower = value
            case .camera(let value): field = .camera; lower = value
            case .lens(let value): field = .lens; lower = value
            case .day(let a, let b):
                field = .day
                lower = a ?? ""
                upper = b ?? ""
            case .stars(let a, let b):
                field = .stars
                lower = a.map(String.init) ?? ""
                upper = b.map(String.init) ?? ""
            case .focalLength(let a, let b), .equivalent(let a, let b):
                if case .focalLength = rule { field = .focal } else { field = .equivalent }
                lower = a.map { String($0) } ?? ""
                upper = b.map { String($0) } ?? ""
            }
        }

        func rule() throws -> PhotoRule? {
            let first = lower.trimmingCharacters(in: .whitespacesAndNewlines)
            let last = upper.trimmingCharacters(in: .whitespacesAndNewlines)
            guard [.pitch, .background, .pose].contains(field) || !first.isEmpty || (field.hint != nil && !last.isEmpty) else { return nil }
            func range<T: Comparable>(_ convert: (String) -> T?) throws -> (T?, T?) {
                let a = convert(first), b = convert(last)
                if (a == nil && !first.isEmpty) || (b == nil && !last.isEmpty) {
                    throw fault("请检查「\(field.rawValue)」的值")
                }
                if let a, let b, a > b { throw fault("「\(field.rawValue)」下限不能大于上限") }
                return (a, b)
            }
            switch field {
            case .model: return .model(first)
            case .work: return .work(first)
            case .character: return .character(first)
            case .costume: return .costume(first)
            case .hair: return .hair(first)
            case .clothing: return .clothing(first)
            case .iris: return .iris(first)
            case .pose:
                let tag = first.precomposedStringWithCanonicalMapping
                guard ManualPose.validTag(tag) else { throw fault("每项填写一个姿势标签，限 1–40 字，不能包含路径") }
                return .pose(tag)
            case .pitch:
                guard let pitch = CameraGeometry.Pitch(rawValue: first) else { throw fault("机位请选择俯拍、平拍或仰拍") }
                return .pitch(pitch)
            case .background:
                let name = first.precomposedStringWithCanonicalMapping
                try PhotoRule.validateBackground(name)
                return .background(name)
            case .together:
                let models = first.components(separatedBy: "+")
                guard (2...12).contains(models.count), models.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                else { throw fault("同框请用 + 分隔 2 至 12 位模特名") }
                return .together(first)
            case .text: return .text(first)
            case .filename: return .filename(first)
            case .path: return .path(first)
            case .camera: return .camera(first)
            case .lens: return .lens(first)
            case .day:
                #if LUMA2
                let a = Capture.dateLimit(first, upper: false), b = Capture.dateLimit(last, upper: true)
                guard first.isEmpty || a != nil, last.isEmpty || b != nil else { throw fault("请填写有效日期，可加时分秒") }
                if let a, let b, a > b && !(b.count == 10 && a.hasPrefix(b)) { throw fault("拍摄时间范围倒置") }
                #else
                let (a, b) = try range(canonicalDate)
                #endif
                return .day(a, b)
            case .stars:
                let (a, b) = try range { Int($0).flatMap { (0...5).contains($0) ? $0 : nil } }
                return .stars(a, b)
            case .focal, .equivalent:
                let (a, b) = try range { Double($0).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
                return field == .focal ? .focalLength(a, b) : .equivalent(a, b)
            }
        }
    }

    var rows: [Row]
    var any: Bool
    var candidates: Bool
    var collection: String?
    #if LUMA2
    var albums = AlbumRules()

    mutating func toggleAlbum(_ field: String, excluding: Bool = false) {
        if let collection, collection.hasPrefix("album:") {
            albums.included.insert(collection)
            self.collection = nil
        }
        if excluding {
            albums.included.remove(field)
            if !albums.excluded.insert(field).inserted { albums.excluded.remove(field) }
        } else {
            albums.excluded.remove(field)
            if !albums.included.insert(field).inserted { albums.included.remove(field) }
        }
    }
    #endif

    init(_ search: PhotoSearch) {
        any = search.any
        candidates = search.candidates == true
        collection = search.collection
        #if LUMA2
        albums = search.albums ?? AlbumRules()
        #endif
        rows = search.include.map { Row($0) } + search.exclude.map { Row($0, excluded: true) }
        if rows.isEmpty { rows.append(Row()) }
    }

    mutating func parse(_ source: String, parser: URL, library: CosLibrary? = nil,
                        wholeDescription: Bool = false) throws -> String {
        // Only the new text is free-form. Existing strict rules remain part of search().
        if wholeDescription { return source.trimmingCharacters(in: .whitespacesAndNewlines) }
        struct Parsed: Decodable {
            let query: String
            let search: PhotoSearch
        }
        let script = try String(contentsOf: parser, encoding: .utf8)
        guard let context = JSContext() else { throw fault("无法启动条件解析") }
        context.evaluateScript(script)
        var characters = [[String]]()
        if let library, context.objectForKeyedSubscript("lumaNeedsCharacters")?.call(withArguments: [source])?.toBool() == true {
            characters = try library.entries().filter { $0.type == .character }.map { [$0.name] + ($0.aliases ?? []) }
        }
        guard let result = context.objectForKeyedSubscript("parseLumaQuery")?.call(withArguments: [source, characters]),
              context.exception == nil, let value = result.toDictionary() else {
            throw fault(context.exception?.toString() ?? "请检查搜索条件")
        }
        let parsed = try JSONDecoder().decode(Parsed.self, from: JSONSerialization.data(withJSONObject: value))
        var current = try search()
        current.include += parsed.search.include
        current.exclude += parsed.search.exclude
        current.any = current.any || parsed.search.any
        self = SearchDraft(current)
        #if LUMA2
        if current.include.isEmpty && current.exclude.isEmpty { rows = [] }
        #endif
        return parsed.query
    }

    func search() throws -> PhotoSearch {
        var search = PhotoSearch(any: any, collection: collection, candidates: candidates ? true : nil)
        #if LUMA2
        search.albums = albums.isEmpty ? nil : albums
        #endif
        for row in rows {
            guard let rule = try row.rule() else { continue }
            if row.excluded { search.exclude.append(rule) } else { search.include.append(rule) }
        }
        return search
    }
}

final class StudioSearchField: NSSearchField, NSSearchFieldDelegate {
    private weak var browser: Browser?

    init(_ browser: Browser) {
        self.browser = browser
        super.init(frame: .zero)
        placeholderString = "搜索照片 ⌘F"
        setAccessibilityLabel("搜索照片与组合筛选")
        controlSize = .large
        font = .systemFont(ofSize: 13)
        focusRingType = .none
        sendsWholeSearchString = true
        delegate = self
        #if !LUMA2
        target = self
        action = #selector(submit)
        #endif
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseDown(with event: NSEvent) {
        #if LUMA2
        if browser?.searchPanel == nil { browser?.search(); return }
        #else
        if browser?.searchSession == nil { browser?.openInspector(.search) }
        #endif
        super.mouseDown(with: event)
    }

    #if LUMA2
    func controlTextDidChange(_ obj: Notification) {
        browser?.searchSession?.people.cancelSearch()
        browser?.needsDisplay = true
        browser?.searchPanel?.needsDisplay = true
    }
    #endif

    func controlTextDidBeginEditing(_ obj: Notification) {
        #if LUMA2
        if browser?.searchPanel == nil { browser?.showSearch() }
        #else
        if browser?.searchSession == nil {
            let value = stringValue
            browser?.openInspector(.search)
            stringValue = value
        }
        #endif
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        #if LUMA2
        // NSSearchField also sends its action for the × button. Only Return
        // or the explicit submit button may commit the entire draft.
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submit()
            return true
        }
        #endif
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            #if LUMA2
            browser?.exitSearch()
            #else
            browser?.closeInspector()
            #endif
            return true
        }
        return false
    }

    @objc private func submit() { browser?.searchSession?.parse(applyNow: true) }
}

// The query belongs to the browsing session. Advancing the filmstrip
// updates the count and reference target without rebuilding the draft.
final class SearchSession: ObservableObject {
    private weak var browser: Browser?
    #if LUMA2
    let people: PeopleSession
    private var subscriptions = Set<AnyCancellable>()
    private var committedKeyword = ""
    @Published var order: SavedView.Order
    var firstTag = 0
    lazy var availableAlbums: [String] = {
        guard let identities = browser?.db.identities else { return [] }
        return Set(identities.fields.values.flatMap { $0.filter { $0.hasPrefix("album:") } })
            .union(draft.albums.included).union(draft.albums.excluded).sorted()
    }()
    #endif
    @Published var draft: SearchDraft
    @Published var reference: SemanticQuery?
    @Published var pending: Bool
    @Published var error = ""
    @Published var scope = ""
    @Published var summary = ""
    @Published private(set) var profile: SemanticProfile?
    var enabled: Bool { profile != nil }
    var canSearchIndex: Bool { enabled || browser?.sharedCheckpoint?.protected == true }
    #if LUMA2
    // Only inspect the in-memory filenames on submit, never while typing.
    static func isFilename(_ text: String, in browser: Browser) -> Bool {
        guard !text.isEmpty else { return false }
        let suffix = ext(text)
        if rawTypes.contains(suffix) || otherTypes.contains(suffix) || ["xmp", "acr"].contains(suffix) ||
            text.contains("/") || text.contains("\\") { return true }
        if text.range(of: #"(?i)^_?(?:dsc[a-z]?|img|dji|gopr|pict|pxl|sam|mov|vid|rimg)[_-]?\d+[\w.-]*$"#,
                      options: .regularExpression) != nil { return true }
        let key = text.lowercased()
        let prefix = key.utf8.count >= 3 && key.utf8.allSatisfy { (97...122).contains($0) }
        func matches(_ shot: Shot) -> Bool {
            let stem = shot.stem.lowercased()
            return stem == key || (prefix && stem.hasPrefix(key) && stem.dropFirst(key.count).first?.isNumber == true)
        }
        return browser.library.contains(where: matches) || browser.mac.photos.contains(where: matches)
    }
    #else
    @Published var wholeDescription = false
    var semanticText: Bool { enabled }
    var canUseDescription: Bool { semanticText && !pending && reference == nil }
    var usesDescription: Bool { canUseDescription && wholeDescription }
    #endif

    init(_ browser: Browser) {
        self.browser = browser
        #if LUMA2
        people = PeopleSession(browser)
        order = browser.searchOrder ?? .timeDescending
        #endif
        let semantic = browser.semanticQuery
        draft = SearchDraft(browser.photoSearch)
        profile = browser.semantic.settings?.profile
        pending = semantic == .pending
        reference = semantic?.text == nil && !pending ? semantic : nil
        #if LUMA2
        if browser.photoSearch.include.isEmpty && browser.photoSearch.exclude.isEmpty { draft.rows = [] }
        #else
        wholeDescription = semantic?.text != nil
        #endif
        browser.searchField.stringValue = semantic?.text ?? ""
        #if LUMA2
        // A submission includes the whole draft. Typing into another field
        // while the inventory is pending must keep that editor open.
        $draft.combineLatest($reference, $pending, $order).dropFirst().sink { [weak people] _ in
            people?.cancelSearch()
        }.store(in: &subscriptions)
        objectWillChange.merge(with: people.objectWillChange).sink { [weak browser] in
            browser?.needsDisplay = true
            browser?.searchPanel?.needsDisplay = true
        }.store(in: &subscriptions)
        #endif
        updateSummary()
    }

    func update() {
        guard let browser, browser.searchSession === self else { return }
        let current = browser.semantic.settings?.profile
        if profile != current {
            profile = current
            #if !LUMA2
            wholeDescription = false
            if current == nil {
                pending = false
                reference = nil
            }
            #endif
        }
        updateSummary()
    }

    // Advancing the filmstrip should never reread the settings file.
    func updateSummary() {
        guard let browser else { return }
        let source = browser.libraryTitle
        let location = browser.locationFilter == .all ? nil : browser.locationTitle(browser.locationFilter)
        let value = [source, browser.day, location, browser.filter.title].compactMap { $0 }.joined(separator: " · ")
        if scope != value { scope = value }
        if summary != browser.searchSummary { summary = browser.searchSummary }
    }

    func openSemanticSettings() {
        guard let browser, browser.searchSession === self else { return }
        browser.semanticPanel()
    }

    func openPhotography() {
        guard let browser, browser.searchSession === self else { return }
        browser.showPhotographySearch()
    }

    func useCurrent() {
        guard let current = browser?.current, let frame = current.frameVersion else {
            error = "请先选择已分析的照片"
            return
        }
        reference = .reference(id: current.id, frame: frame)
        pending = false
        error = ""
    }

    func apply(_ search: PhotoSearch, _ semantic: SemanticQuery? = nil, grouped: Bool = false) {
        guard let browser, browser.searchSession === self else { return }
        #if LUMA2
        let keyword = browser.searchField.stringValue, submittedOrder = order
        people.resolve { [weak self, weak browser] filter in
            guard let self, let browser, browser.searchSession === self,
                  browser.searchField.stringValue == keyword else { return }
            self.committedKeyword = keyword
            browser.hideSearch()
            browser.locationFilter = .all
            browser.filter = .all
            browser.switchMode(true)
            browser.folded.removeAll()
            browser.searchOrder = submittedOrder
            browser.applyPeople(filter, search: search, semantic: semantic, grouped: grouped)
        }
        #else
        if grouped { browser.window?.makeFirstResponder(browser) }
        else { browser.closeInspector() }
        browser.applySearch(search, semantic: semantic, grouped: grouped)
        #endif
    }

    #if LUMA2
    var minimumStars: Int {
        get { draft.rows.compactMap(\.minimumStars).first ?? 0 }
        set {
            draft.rows.removeAll { $0.minimumStars != nil }
            if newValue > 0 { draft.rows.append(SearchDraft.Row(.stars(newValue, nil))) }
        }
    }

    var tags: [(title: String, remove: () -> Void)] {
        var items: [(String, () -> Void)] = []
        if let browser, !browser.searchField.stringValue.isEmpty {
            items.append(("关键词 " + browser.searchField.stringValue, { [weak browser] in
                browser?.searchSession?.people.cancelSearch()
                browser?.searchField.stringValue = ""
                browser?.searchPanel?.needsDisplay = true
            }))
        }
        if let collection = draft.collection {
            items.append((PhotoCollection.title(collection), { [weak self] in self?.draft.collection = nil }))
        }
        for field in draft.albums.included.sorted() {
            items.append((PhotoCollection.title(field), { [weak self] in self?.draft.albums.included.remove(field) }))
        }
        for field in draft.albums.excluded.sorted() {
            items.append(("排除 " + PhotoCollection.title(field), { [weak self] in self?.draft.albums.excluded.remove(field) }))
        }
        for row in draft.rows {
            let name = row.minimumStars.map { "\($0) 星及以上" } ??
                (row.field.rawValue + " " + row.lower + (row.upper.isEmpty ? "" : " 至 " + row.upper))
            items.append(((row.excluded ? "排除 " : "") + name, { [weak self] in
                self?.draft.rows.removeAll { $0.id == row.id }
            }))
        }
        for group in people.selection.groups {
            let title = (people.selection.excluded.contains(group.id) ? "排除人物 " : "人物 ") + group.title
            items.append((title, { [weak self] in self?.people.removeFromSelection(group.id) }))
        }
        if pending { items.append(("未分析", { [weak self] in self?.pending = false })) }
        if let reference { items.append((reference.title, { [weak self] in self?.reference = nil })) }
        return items
    }

    var changed: Bool {
        guard let browser, var search = try? draft.search() else { return true }
        let text = browser.searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let semanticText = !(text == committedKeyword && browser.semanticQuery == nil)
        if !semanticText && !text.isEmpty { search.include.append(.text(text)) }
        let semantic: SemanticQuery? = pending ? .pending : reference ?? (!semanticText || text.isEmpty ? nil : .similar(text))
        let saved = browser.peopleFilter?.selection ?? PeopleSelection()
        return order != (browser.searchOrder ?? .timeDescending) || search != browser.photoSearch || semantic != browser.semanticQuery ||
            saved.groups.map(\.id) != people.selection.groups.map(\.id) || saved.mode != people.selection.mode ||
            saved.excluded != people.selection.excluded
    }

    func exit() { browser?.exitSearch() }

    func discard() {
        guard let browser else { return }
        browser.hideSearch()
        if browser.query.isEmpty { browser.resetSearchEditor() }
        else {
            let restored = SearchSession(browser)
            // Offline keywords compile to a strict rule. Return this rule
            // to its original input without moving other explicit text rules.
            if browser.semanticQuery == nil, !committedKeyword.isEmpty,
               browser.photoSearch.include.last == .text(committedKeyword) {
                restored.draft.rows.remove(at: browser.photoSearch.include.count - 1)
                browser.searchField.stringValue = committedKeyword
                restored.committedKeyword = committedKeyword
            }
            browser.searchSession = restored
        }
        browser.needsDisplay = true
    }
    #endif

    func clear() {
        #if LUMA2
        browser?.searchField.stringValue = ""
        draft = SearchDraft(PhotoSearch())
        draft.rows = []
        people.clearSelection()
        order = .timeDescending
        pending = false
        reference = nil
        error = ""
        #else
        apply(PhotoSearch())
        #endif
    }

    func parse(applyNow: Bool = false, conditionsOnly: Bool = false, grouped: Bool = false) {
        guard let browser, browser.searchSession === self else { return }
        var text = browser.searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let previous = try draft.search()
            if !text.isEmpty && !conditionsOnly {
                #if LUMA2
                // Explicit field syntax still works. Otherwise only the
                // separate split command should turn prose into conditions.
                let whole = applyNow && text.range(of: #"^(?:排除)?(?:文件名|文件夹|路径|关键词)\s*[:：]"#,
                                                    options: .regularExpression) == nil
                #else
                let whole = usesDescription
                #endif
                text = try draft.parse(text, parser: Bundle.main.resourceURL!.appendingPathComponent("conditions.js"),
                                       library: browser.db.cosLibrary, wholeDescription: whole)
                browser.searchField.stringValue = text
            }
            var search = try draft.search()
            error = ""
            #if LUMA2
            if !applyNow && search != previous { return }
            #else
            if search != previous { error = "已拆分条件，请核对后应用"; return }
            #endif
            if conditionsOnly { apply(search); return }
            #if LUMA2
            let semanticText = canSearchIndex && !Self.isFilename(text, in: browser)
            #endif
            if !semanticText && !text.isEmpty { search.include.append(.text(text)) }
            if pending || reference != nil, !text.isEmpty { throw fault("请清空剩余描述或取消参考") }
            if reference == .personCandidates, !search.usesPeople || !draft.candidates {
                throw fault("请添加模特或角色条件并纳入候选")
            }
            if applyNow {
                let semantic: SemanticQuery? = pending ? .pending : reference ?? (!semanticText || text.isEmpty ? nil : .similar(text))
                apply(search, semantic, grouped: grouped)
            }
        } catch { self.error = error.localizedDescription }
    }
}

struct SearchEditor: View {
    @ObservedObject var session: SearchSession
    @FocusState private var focus: UUID?

    @ViewBuilder private func editor(_ item: Binding<SearchDraft.Row>) -> some View {
        let field = item.wrappedValue.field
        let id = item.wrappedValue.id
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker("字段", selection: item.field) {
                    ForEach(SearchDraft.Field.allCases, id: \.self) { field in
                        Text(field.rawValue).tag(field)
                    }
                }.labelsHidden()
                Toggle("排除", isOn: item.excluded).fixedSize()
                Button { session.draft.rows.removeAll { $0.id == id } }
                    label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).help("移除此条件")
            }
            if field == .pitch {
                Picker("机位", selection: item.lower) {
                    Text("请选择").tag("")
                    ForEach(SceneMarks.pitches, id: \.self) { pitch in Text(pitch.rawValue).tag(pitch.rawValue) }
                }.pickerStyle(.segmented).labelsHidden()
            } else if let hint = field.hint {
                HStack {
                    TextField("下限 " + hint, text: item.lower).focused($focus, equals: id)
                    Text("至")
                    TextField("上限 " + hint, text: item.upper)
                }
            } else {
                let hint = field == .background ? "一个背景元素，如枫叶" : field == .pose ? "一个人工姿势，如持剑"
                    : field == .together ? "同框的另一人，如 甲+乙" : "关键词、名称或别名"
                TextField(hint, text: item.lower).focused($focus, equals: id)
            }
        }.id(id)
    }

    @ViewBuilder private var semantic: some View {
        Toggle("只看未分析", isOn: $session.pending)
        HStack {
            Button("以当前照片搜相似") { session.useCurrent() }
            Button("临时截图…") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.png, .jpeg]
                panel.resolvesAliases = false
                panel.message = "仅在本机临时处理，不加入图库。请勿选择排除内容。"
                if panel.runModal() == .OK, let url = panel.url { session.reference = .temporary(url) }
            }
            .disabled(!session.enabled)
        }.disabled(session.pending)
        if let reference = session.reference {
            HStack {
                Text(reference.title)
                Button("取消参考") { session.reference = nil }
            }
        }
        if session.enabled && session.draft.candidates {
            Toggle("重查本机 AI 候选", isOn: Binding(get: { session.reference == .personCandidates }, set: { value in
                session.reference = value ? .personCandidates : nil
                session.pending = false
            }))
            Text("仅本次生效，跳过 AI 排除目录。相似度不是概率。").font(.caption).foregroundStyle(.secondary)
        }
    }

    #if LUMA2
    private func add(_ field: SearchDraft.Field, excluding: Bool = false) {
        var row = SearchDraft.Row(excluded: excluding)
        row.field = field
        session.draft.rows.append(row)
        focus = row.id
    }

    private var addConditions: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("筛选条件").font(.headline)
                Spacer()
                Button("拆分文字") { session.parse() }
                    .buttonStyle(.borderless)
                    .help("识别四星以上、85mm、背景枫叶等条件")
            }
            if let field = session.draft.collection {
                HStack {
                    Text(PhotoCollection.title(field)).foregroundStyle(Color(nsColor: accent))
                    Button("移除") { session.draft.collection = nil }
                }
            }
            let albums = session.availableAlbums
            if !albums.isEmpty {
                HStack {
                    Menu("普通相册") {
                        ForEach(albums, id: \.self) { field in
                            let included = session.draft.albums.included.contains(field) || session.draft.collection == field
                            Button((included ? "✓ " : "") + field.dropFirst(6)) { session.draft.toggleAlbum(field) }
                        }
                    }
                    Menu("排除相册") {
                        ForEach(albums, id: \.self) { field in
                            let excluded = session.draft.albums.excluded.contains(field)
                            Button((excluded ? "✓ " : "") + field.dropFirst(6)) { session.draft.toggleAlbum(field, excluding: true) }
                        }
                    }
                }
                if session.draft.albums.included.count > 1 {
                    Picker("普通相册", selection: $session.draft.albums.requireAll) {
                        Text("任一命中").tag(false)
                        Text("全部满足").tag(true)
                    }.pickerStyle(.segmented)
                }
            }
            HStack(spacing: 7) {
                Button("日期") { add(.day) }
                Button("排除") { add(.text, excluding: true) }
                Button("模特标注") { add(.model) }
                Menu("更多") {
                    ForEach(SearchDraft.Field.allCases, id: \.self) { field in
                        Button(field.rawValue) { add(field) }
                    }
                }.fixedSize()
            }
            if session.draft.any {
                Toggle("同类备选条件命中任一，不同类别须同时满足", isOn: $session.draft.any)
            }
            if session.draft.rows.contains(where: { $0.field == .day }) {
                Text("按相机当地时间，可加 HH:mm 或 HH:mm:ss。单日请两端填同一天，多行日期命中任一即可。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach($session.draft.rows) { item in
                editor(item)
                Divider()
            }
            if !session.draft.rows.isEmpty || session.draft.candidates {
                Toggle("纳入人工候选", isOn: $session.draft.candidates)
                Text("模特与角色条件核对同一主体的标注。多人请用「模特同框」，如 甲+乙。排除项始终生效。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var quickSearch: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        PeopleSearchSection(session: session.people)
                        Divider()
                        addConditions
                        SortPicker(order: $session.order)
                        Text("语义和以图搜图按相似度排列。").font(.caption).foregroundStyle(.secondary)
                        Divider()
                        if session.canSearchIndex { semantic }
                        Button(action: session.openPhotography) {
                            Label("摄影相似检索", systemImage: "viewfinder")
                        }.help("比较当前结果的构图、光影、机位或动作")
                    }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }.onChange(of: session.draft.rows.count) { old, new in
                    if new > old, let last = session.draft.rows.last { proxy.scrollTo(last.id) }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if !session.error.isEmpty { Text(session.error).foregroundStyle(Color(nsColor: gold)) }
                Label("全部文件夹", systemImage: "folder").font(.callout)
                Text(session.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                HStack {
                    Button("清空", action: session.clear).buttonStyle(.borderless)
                    Spacer()
                    Menu("更多") {
                        Button("按套图检索") { session.parse(applyNow: true, grouped: true) }
                        if session.reference == nil && !session.pending {
                            Button("仅查条件，忽略描述") { session.parse(conditionsOnly: true) }
                        }
                    }.fixedSize()
                    Button("撤销", action: session.discard)
                    Button("提交搜索") { session.parse(applyNow: true) }.buttonStyle(.borderedProminent)
                }.padding(.top, 4)
            }.padding(14)
        }
    }
    #endif

    var body: some View {
        #if LUMA2
        quickSearch.onExitCommand { session.exit() }
        #else
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(session.scope).font(.headline)
                        Text(session.summary).foregroundStyle(.secondary)
                        Button(action: session.openPhotography) {
                            Label("摄影相似检索", systemImage: "viewfinder")
                        }.help("比较当前结果的构图、光影、机位或动作")
                        Divider()
                        if session.canUseDescription {
                            Toggle("整句作为画面描述", isOn: $session.wholeDescription)
                        }
                        Text(session.usesDescription
                             ? "顶栏文字只用于画面排序。下方已设置的筛选和排除条件仍生效。"
                             : "在顶栏输入「四星以上、85mm、背景枫叶」等条件。")
                        HStack {
                            Button("拆分条件") { session.parse() }
                                .disabled(session.usesDescription)
                            if session.reference == nil && !session.pending {
                                Button("仅查条件") { session.parse(conditionsOnly: true) }.help("忽略顶栏的剩余描述")
                            }
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(session.enabled ? "画面描述在本机按相似度排序，跳过 AI 排除文件夹。"
                                 : "未启用语义模型，剩余文字匹配文件名或路径。")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("设置", action: session.openSemanticSettings)
                                .buttonStyle(.borderless).fixedSize().help("设置本机语义搜索")
                        }
                        if let profile = session.profile {
                            Text("当前模型 · " + profile.title).font(.caption).foregroundStyle(.secondary)
                        }
                        if let collection = session.draft.collection {
                            HStack {
                                Text(PhotoCollection.title(collection)).foregroundStyle(Color(nsColor: accent))
                                Button("移除") { session.draft.collection = nil }
                            }
                        }
                        Picker("匹配", selection: $session.draft.any) {
                            Text("全部包含条件").tag(false)
                            Text("任一包含条件").tag(true)
                        }.pickerStyle(.segmented).labelsHidden()
                        ForEach($session.draft.rows) { item in
                            editor(item)
                            Divider()
                        }
                        Button("＋ 添加条件") {
                            let row = SearchDraft.Row()
                            session.draft.rows.append(row)
                            focus = row.id
                        }
                        Toggle("纳入人工候选", isOn: $session.draft.candidates)
                        Text("模特、角色、服装、颜色与姿势匹配同一主体。另一个人用「模特同框」填写甲+乙。机位、背景按整张照片匹配，每项填一个人工标签。")
                            .font(.caption).foregroundStyle(.secondary)
                        if session.enabled { semantic }
                        Text("范围包含两端，可留空一端。0 星表示未评分。星级筛选跳过已排除文件夹。未知字段不满足条件，排除项始终生效。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }.onChange(of: session.draft.rows.count) { old, new in
                    if new > old, let last = session.draft.rows.last { proxy.scrollTo(last.id) }
                }
            }
            Divider()
            if !session.error.isEmpty { Text(session.error).foregroundStyle(.orange).padding([.horizontal,.top], 12) }
            HStack {
                Button("清除条件", action: session.clear)
                Spacer()
                Button("按套图检索") { session.parse(applyNow: true, grouped: true) }
                    .help("先应用当前条件，再按套图浏览命中照片")
                Button("应用筛选") { session.parse(applyNow: true) }.buttonStyle(.borderedProminent)
            }.padding(14)
        }
        #endif
    }
}

extension Browser {
    var toolbarSummary: String {
        if let current, let evidence = searchEvidence[current.id] { return evidence.joined(separator: "，") }
        #if LUMA2
        if !searching && locationFilter == .all && filter == .all && photoSearch.isEmpty && semanticQuery == nil && peopleFilter == nil {
            var parts = ["\(list.count) 组"]
            if offlineCount > 0 { parts.append("离线 \(offlineCount)") }
            if migratableCount > 0 { parts.append("可迁移 \(migratableCount)") }
            return parts.joined(separator: " · ")
        }
        #endif
        return searchSummary
    }

    var searchSummary: String {
        if searching { return "正在筛选…" }
        #if LUMA2
        if let incompleteSearch { return incompleteSearch }
        if !query.isEmpty {
            let counts = "命中 \(list.count) · 原片可用 \(list.count - offlineCount) · 可迁移 \(migratableCount)"
            return [resultCounts.encoding, counts, indexCoverage, "离线 \(offlineCount)"].compactMap { $0 }.joined(separator: " · ")
        }
        #endif
        #if LUMA_PREVIEW
        let scope = root == LibrarySettings.demo ? "试用 · 原片只读" : "试用 · 仅本机"
        if semanticQuery != nil && semanticQuery != .personCandidates {
            return "\(scope) · 命中 \(list.count) · 覆盖 \(resultCounts.coverage)/\(resultCounts.eligible) · 离线 \(offlineCount)"
        }
        return "\(scope) · 命中 \(list.count) · 离线 \(offlineCount)"
        #else
        if semanticQuery != nil && semanticQuery != .personCandidates {
            let p = resultCounts
            return "命中 \(list.count) · 覆盖 \(p.coverage)/\(p.eligible) · 未分析 \(p.eligible - p.coverage) · 离线 \(offlineCount) · 可迁移 \(migratableCount)"
        }
        let position = locationFilter == .all ? "" : locationTitle(locationFilter) + " · "
        return position + "命中 \(list.count) · 原片可用 \(list.count - offlineCount) · 离线 \(offlineCount) · 可迁移 \(migratableCount) 组"
        #endif
    }

    func search() {
        if setPicker != nil { filterMenu(); return }
        #if LUMA2
        showSearch()
        #else
        if inspectorMode != .search { openInspector(.search) }
        #endif
        window?.makeFirstResponder(searchField)
        searchField.selectText(nil)
    }
}
