import AppKit

enum Filter: Int, CaseIterable {
    case all, unrated, rated, three, four, five, pairs, done, catalogued, lrZero, unmanaged
    var title: String {
        [
            "全部照片", "未评分", "已评分", "3 星及以上", "4 星及以上", "5 星", "RAW + JPG", "已拷到 Mac", "已导入 LrC", "LrC 0 星",
            "未导入 LrC",
        ][rawValue]
    }
    var requiresCatalog: Bool { [.catalogued, .unmanaged, .lrZero].contains(self) }
    var usesRating: Bool {
        [.unrated, .rated, .three, .four, .five, .lrZero].contains(self)
    }
    func accepts(_ s: Shot, _ db: Ratings) -> Bool {
        let v = db.value(s)
        switch self {
        case .all: return true
        case .unrated: return v == 0
        case .rated: return v > 0
        case .three: return v >= 3
        case .four: return v >= 4
        case .five: return v == 5
        case .pairs: return s.paired
        case .done: return db.onDisk(s)
        case .catalogued: return db.catalogStars[s.id] != nil
        case .lrZero: return db.catalogStars[s.id] == 0 && v == 0
        case .unmanaged: return db.catalogStars[s.id] == nil
        }
    }
}
final class Browser: NSView {
    var root = prefs.string(forKey: "root") ?? ""
    var target = importRoot(prefs.string(forKey: "target"))
    let db: Ratings
    let pipe = Pipeline()
    var excluded = Set(LibrarySettings().exclusions)
    var eligibleCount = 0, macEligibleCount = 0
    var library = [Shot](), list = [Shot]()
    var byDate = [String: [Shot]](), dates = [String]()
    var filter = Filter.all, day: String?, query = ""
    var countRated = 0, countCopied = 0
    var lrZeroCount = 0
    var mac = LocalIndex(), macDays = [String: [Shot]](), macDates = [String]()
    var macLoading = false, macGeneration = UUID(), macRated = 0, onMac = false
    var history = [(Shot, Int)]()
    var index = 0, direction = 1
    var current: Shot? { list.indices.contains(index) ? list[index] : nil }
    var infoOpen = prefs.bool(forKey: "photoInfo")
    var showInfo: Bool { infoOpen && !grid }
    var infoScroll: CGFloat = 0, infoLimit: CGFloat = 0
    var moreInfo = false
    var markedDates: Set<String> { onMac ? markedLocal : markedRemote }
    var markedLocal = Set<String>(), markedRemote = Set<String>()
    var folderRows = [(R, String)]()
    var grid = false, zoom = false, auto = prefs.bool(forKey: "auto")
    var side = true { didSet { stopSlide() } }
    var strip = true { didSet { stopSlide() } }
    var stroke: Stroke?
    var slide: Slide?
    var lastSwitch: TimeInterval = 0
    var offset = NSPoint.zero, pan = NSPoint.zero
    var sideY: CGFloat = 0, gridY: CGFloat = 0, stripX: CGFloat = 0, maxSide: CGFloat = 0
    var folded = Set<String>()
    var hits = [(NSRect, () -> Void)](), hover = NSPoint(x: -10, y: -10)
    var media = NSRect.zero, rail = NSRect.zero
    var notice = "", status = "正在打开图库", job = "", batchStatus = ""
    var scanning: StopFlag?, copying: StopFlag?, warming: StopFlag?
    var warmStatus = ""
    var online = false, firstOpen = true
    var toastID = 0
    var sidebar: CGFloat { side ? 214 : 0 }
    var width: CGFloat { bounds.width - sidebar }
    var columns: Int { max(2, Int((width - 24) / 192)) }
    var cell: CGFloat { (width - 24) / CGFloat(columns) }
    var gridStep: CGFloat { floor(cell * 0.69) + 32 }
    var gridMax: CGFloat { max(0, CGFloat((list.count + columns - 1) / columns) * gridStep + 24 - media.height) }
    var stripMax: CGFloat { max(0, CGFloat(list.count) * 112 + 24 - width) }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    init(_ db: Ratings) {
        self.db = db
        super.init(frame: NSRect(x: 0, y: 0, width: 1330, height: 840))
        wantsLayer = true
        if let depth = prefs.object(forKey: "depth") as? Int, [0, 4, 8, 16].contains(depth) {
            pipe.preload = depth
        }
        pipe.changed = { [weak self] in self?.needsDisplay = true }
    }
    required init?(coder: NSCoder) { fatalError() }
    func toast(_ text: String) {
        notice = text
        toastID += 1
        let n = toastID
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.toastID == n else { return }
            self.notice = ""
            self.needsDisplay = true
        }
    }
    func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
    func load(_ refresh: Bool = false) {
        guard !root.isEmpty else { settings(); return }
        cancelWarm()
        scanning?.stop()
        let flag = StopFlag()
        let path = root
        scanning = flag
        job = refresh ? "正在重新扫描" : "正在加载索引"
        needsDisplay = true
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let url = indexURL(path)
            let cache = refresh ? nil : try? JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
            do {
                let rows: Snapshot
                if let cache {
                    rows = cache
                } else {
                    rows = try scan(
                        path,
                        progress: { rel in
                            DispatchQueue.main.async {
                                if self.scanning === flag {
                                    self.job = "扫描中  " + rel
                                    self.needsDisplay = true
                                }
                            }
                        }, cancelled: { flag.value })
                    if flag.value { return }
                    try JSONEncoder().encode(rows).write(to: url, options: .atomic)
                }
                let photos = assemble(rows, root: path)
                let days = Dictionary(grouping: photos, by: \.date)
                DispatchQueue.main.async { [self] in
                    guard scanning === flag else { return }
                    if refresh { pipe.reset(path) }
                    scanning = nil
                    job = ""
                    library = photos
                    byDate = days
                    dates = days.keys.sorted(by: >)
                    recount()

                    let last = firstOpen ? prefs.string(forKey: lastKey) : current?.id
                    if firstOpen {
                        if !onMac { day = prefs.string(forKey: dayKey) }
                        firstOpen = false
                    }
                    if !onMac {
                        if let d = day, days[d] == nil { day = nil }
                        rebuild(last)
                    }
                    status = "本机索引"
                    needsDisplay = true
                }
                let connected = access(path, R_OK) == 0
                DispatchQueue.main.async { [self] in
                    guard root == path else { return }
                    online = connected
                    status = connected ? (path.hasPrefix("/Volumes/") ? "已连接" : "本机图库") : "离线 · 使用缓存"
                    needsDisplay = true
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    guard scanning === flag else { return }
                    scanning = nil
                    job = ""
                    online = false
                    status = library.isEmpty ? "离线或不可读" : "离线 · 使用缓存"
                    if !onMac { toast("请连接 NAS 或更换照片目录，也可按 ⌘2 浏览本机") }
                    needsDisplay = true
                }
            }
        }
    }
    func rebuild(_ keep: String? = nil, at fallback: Int = 0) {
        let source = day.flatMap { scopeDays[$0] } ?? scopePhotos
        if onMac && mac.catalog == nil && filter.requiresCatalog {
            list = []
        } else {
            list = filter == .all ? source : source.filter { filter.accepts($0, db) }
        }
        if filter.usesRating {
            list.removeAll { exclusion($0.folder) != nil }
        }
        if !query.isEmpty { list = list.filter { $0.id.localizedCaseInsensitiveContains(query) } }
        let idx = keep.flatMap { id in list.firstIndex { $0.id == id } } ?? fallback
        index = 0
        gridY = 0
        stripX = 0
        direction = 1
        select(idx, reset: true)
    }
    func setDay(_ d: String?) {
        day = d
        prefs.set(d, forKey: dayKey)
        query = ""
        filter = .all
        rebuild()
    }
    func setFilter(_ f: Filter) {
        if f == .done {
            switchLibrary(true)
            return
        }
        filter = f
        rebuild(current?.id)
    }
    func select(_ idx: Int, reset: Bool = false, removed: Shot? = nil, gesture: Bool = false) {
        let old = removed ?? current
        let next = min(max(0, idx), max(0, list.count - 1))
        if next != index || removed != nil { direction = next >= index ? 1 : -1 }
        if reset {
            stopSlide()
        } else if next != index || removed != nil {
            animateChange(
                from: old, to: list.indices.contains(next) ? list[next] : nil, step: direction, gesture: gesture)
        }
        index = next
        if reset {
            zoom = false
            offset = .zero
        }
        if let s = current { prefs.set(s.id, forKey: lastKey) }
        reveal()
        needsDisplay = true
    }
    func reveal() {
        stripX = min(stripMax, max(0, CGFloat(index) * 112 + 68 - width * 0.5))
        let y = CGFloat(index / columns) * gridStep
        if y < gridY { gridY = y }
        if y + gridStep + 24 > gridY + media.height { gridY = y + gridStep + 24 - media.height }
        gridY = min(gridMax, max(0, gridY))
    }
    func switchMode(_ value: Bool) {
        stopSlide()
        grid = value
        zoom = false
        offset = .zero
        reveal()
        needsDisplay = true
    }
    func toggleZoom() {
        stopSlide()
        grid = false
        zoom.toggle()
        offset = .zero
        reveal()
        needsDisplay = true
    }
    func save(_ s: Shot, _ v: Int) -> Bool {
        let old = db.value(s)
        do { try db.set(s.id, v) } catch {
            alert("评分未保存", error.localizedDescription)
            return false
        }
        if exclusion(s.folder) != nil { return true }
        let change = (v > 0 ? 1 : 0) - (old > 0 ? 1 : 0)
        if onMac {
            macRated += change
            if db.catalogStars[s.id] == 0 { lrZeroCount -= change }
        } else {
            countRated += change
        }
        return true
    }
    func rate(_ v: Int, advance: Bool = false) {
        guard let s = current else { return }
        let old = db.value(s)
        if old != v {
            guard save(s, v) else { return }
            history.append((s, old))
        }
        if !filter.accepts(s, db) {
            list.remove(at: index)
            select(index, removed: s)
        } else if auto || advance {
            select(index + 1)
        }
        needsDisplay = true
    }
    func undo() {
        guard let (s, old) = history.last else {
            toast("没有可撤销的评分")
            return
        }
        guard save(s, old) else { return }
        history.removeLast()
        if let d = day, d != s.date {
            day = s.date
            prefs.set(day, forKey: dayKey)
        }
        if !filter.accepts(s, db) || (filter.usesRating && exclusion(s.folder) != nil) { filter = .all }
        if !query.isEmpty && !s.id.localizedCaseInsensitiveContains(query) { query = "" }
        rebuild(s.id)
        toast("已撤销  " + s.stem)
    }
    func toggleAuto() {
        auto.toggle()
        prefs.set(auto, forKey: "auto")
        needsDisplay = true
    }
    func search() {
        let a = NSAlert()
        a.messageText = "搜索当前范围"
        let t = NSSearchField(frame: NSRect(x: 0, y: 0, width: 310, height: 26))
        t.stringValue = query
        t.placeholderString = "文件名或文件夹"
        a.accessoryView = t
        a.window.initialFirstResponder = t
        a.addButton(withTitle: "搜索")
        a.addButton(withTitle: "取消")
        if a.runModal() == .alertFirstButtonReturn {
            query = t.stringValue
            rebuild()
        }
    }
    func folderPanel(_ title: String) -> URL? {
        let p = NSOpenPanel()
        p.title = title
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        return p.runModal() == .OK ? p.url : nil
    }
    func source() {
        guard copying == nil else {
            toast("拷贝完成后可切换图库")
            return
        }
        guard let u = folderPanel("选择已挂载的 NAS 或本机照片文件夹") else { return }
        var draft = LibrarySettings()
        if draft.source != u.path { draft.name = "" }
        draft.source = u.path
        draft.save()
        applySettings()
    }
    func connect() {
        guard let url = LibrarySettings().share else { settings(tab: 2); return }
        NSWorkspace.shared.open(url)
        toast("挂载后点击刷新，或选择新的照片文件夹")
    }
    func help() {
        alert(
            "Luma   ·   快捷键",
            "↑ ↓   或   ← →       上一张 / 下一张\n双指滑动                 单张模式切图\n1 – 5                        评分\n·  或  0                    清除评分（1 左侧键）\n⇧ 数字                    评分并前进\nA                               切换评分后前进\n⌘ Z                          撤销上次评分并返回\nG  /  E                      网格 / 单张\n空格                         切换网格与单张\nZ                               原大查看，拖动平移\nI                               照片信息栏\nTab  /  F                  隐藏侧栏 / 胶片带\n⌘ F                          搜索文件名或路径\n⌘ P                          预读设置和缓存当天预览\n⌘ 1 / 2                    照片来源 / 已拷到 Mac\n⌘ 3                          LrC 0 星\n⌘ R                          刷新当前来源\n⌘ ⇧ E                      拷到 Mac 或同步到 NAS\n\n评分保存在本机。按 ? 随时打开此窗口。"
        )
    }
    override func keyDown(with e: NSEvent) {
        let k = e.keyCode
        let shift = e.modifierFlags.contains(.shift)
        if e.modifierFlags.contains(.command) {
            super.keyDown(with: e)
            return
        }
        // The key to the left of 1 can produce a middle dot or a grave accent, depending on the input source.
        if !e.modifierFlags.contains(.control)
            && (k == 50 || k == 10 || e.characters == "·" || e.charactersIgnoringModifiers == "·")
        {
            if !e.isARepeat { rate(0, advance: shift) }
            return
        }
        let values: [UInt16: Int] = [
            29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 82: 0, 83: 1, 84: 2, 85: 3, 86: 4, 87: 5,
        ]
        if let n = values[k] {
            if !e.isARepeat { rate(n, advance: shift) }
            return
        }
        switch k {
        case 123, 126: select(index - 1)
        case 124, 125: select(index + 1)
        case 115: select(0)
        case 119: select(list.count - 1)
        case 116: select(index - columns * 3)
        case 121: select(index + columns * 3)
        case 48:
            side.toggle()
            reveal()
        case 49: switchMode(!grid)
        case 36: switchMode(false)
        case 53:
            if zoom {
                toggleZoom()
            } else if grid {
                switchMode(false)
            } else if !query.isEmpty {
                query = ""
                rebuild(current?.id)
            }
        default:
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "i": toggleInfo()
            case "g": switchMode(true)
            case "e": switchMode(false)
            case "z": toggleZoom()
            case "a": toggleAuto()
            case "f": strip.toggle()
            case "?", "/": help()
            default: super.keyDown(with: e)
            }
        }
        needsDisplay = true
    }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? {
        let info =
            current.map {
                "\($0.stem) · \($0.format) · \(db.value($0)) 星 · 第 \(index+1) 张，共 \(list.count) 张"
            } ?? "没有照片"
        let source =
            onMac
            ? mac.catalog == nil ? "本机 · LrC 导入状态未知" : "本机 · \(filter.title) · LrC \(mac.catalogIDs.count) 组 · LrC 0 星 \(lrZeroCount) 组"
            : "照片来源 · " + status
        return (grid ? "网格 " : "单张 ") + info + " · " + source + " " + batchStatus
    }
    override func isAccessibilityElement() -> Bool { true }
    override func setFrameSize(_ newSize: NSSize) {
        stopSlide()
        super.setFrameSize(newSize)
        reveal()
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner as AnyObject? === self { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited],
                owner: self, userInfo: nil))
    }
    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if hits.last(where: { $0.0.contains(p) })?.0 != hits.last(where: { $0.0.contains(hover) })?.0 {
            needsDisplay = true
        }
        hover = p
    }
    override func mouseExited(with event: NSEvent) {
        hover = NSPoint(x: -1, y: -1)
        needsDisplay = true
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        if grid && media.contains(p) && event.clickCount == 2 {
            switchMode(false)
            return
        }
        if let h = hits.last(where: { $0.0.contains(p) }) {
            h.1()
            needsDisplay = true
            return
        }
        if p.y >= 0, p.y < 58, let window, !window.styleMask.contains(.fullScreen) {
            if event.clickCount == 2 {
                window.performZoom(self)
            } else if event.clickCount == 1 {
                window.performDrag(with: event)
            }
            return
        }
        if media.contains(p) && !grid {
            if event.clickCount == 2 { toggleZoom() }
            pan = NSPoint(x: p.x - offset.x, y: p.y - offset.y)
        }
    }
    override func mouseDragged(with event: NSEvent) {
        if zoom {
            let p = convert(event.locationInWindow, from: nil)
            offset = NSPoint(x: p.x - pan.x, y: p.y - pan.y)
            needsDisplay = true
        }
    }
    override func scrollWheel(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let dy = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 24)
        let dx = event.scrollingDeltaX * (event.hasPreciseScrollingDeltas ? 1 : 24)
        if showInfo && inspector.contains(p) {
            infoScroll = min(infoLimit, max(0, infoScroll - dy))
            needsDisplay = true
            return
        }
        if event.hasPreciseScrollingDeltas && !grid && !zoom && (stroke != nil || media.contains(p)) {
            swipeDelta(dx, dy, phase: event.phase, momentum: event.momentumPhase, time: event.timestamp)
            return
        }
        if p.x < sidebar {
            sideY = min(maxSide, max(0, sideY - dy))
        } else if grid {
            gridY = min(gridMax, max(0, gridY - dy))
        } else if rail.contains(p) {
            stripX = min(stripMax, max(0, stripX - (abs(dx) > abs(dy) ? dx : dy)))
        } else if zoom {
            offset.x += dx
            offset.y += dy
        }
        needsDisplay = true
    }
}
