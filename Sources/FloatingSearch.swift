#if LUMA2
import SwiftUI

// Keep the inspector mounted. Search overlays the photograph, so opening
// or dragging the editor never reflows the grid or recentres the strip.
final class FloatingSearch: NSView {
    private weak var browser: Browser?
    private var dragOrigin = NSPoint.zero
    private let editor: NSView
    private let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "收起搜索")!,
                                 target: nil, action: #selector(hide))
    override var isFlipped: Bool { true }

    init(_ browser: Browser, _ session: SearchSession) {
        self.browser = browser
        let host = NSHostingView(rootView: SearchEditor(session: session).tint(Color(nsColor: accent)))
        host.sizingOptions = []
        editor = host
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = panelColor.cgColor
        layer?.cornerRadius = 14
        layer?.borderColor = sub.withAlphaComponent(0.4).cgColor
        layer?.borderWidth = 1
        close.isBordered = false
        close.target = self
        close.toolTip = "收起搜索，保留草稿"
        addSubview(close)
        addSubview(browser.searchField)
        addSubview(editor)
        resize()
    }
    required init?(coder: NSCoder) { fatalError() }

    func resize() {
        guard let browser else { return }
        let size = browser.bounds.size
        let w = min(440, size.width - 24), h = min(596, size.height - 82)
        let origin = browser.searchOrigin ?? NSPoint(x: (size.width + browser.sidebar - w) / 2,
                                                    y: 58 + (size.height - 58 - h) / 3)
        frame = R(x: max(12, min(origin.x, size.width - w - 12)),
                  y: max(58, min(origin.y, size.height - h - 12)), width: w, height: h)
        close.frame = R(x: w - 42, y: 6, width: 30, height: 30)
        browser.searchField.frame = R(x: 16, y: 44, width: w - 32, height: 30)
        editor.frame = R(x: 1, y: 118, width: w - 2, height: h - 124)
    }

    private var stars: RatingStars {
        RatingStars(center: NSPoint(x: bounds.midX, y: 98), height: 36,
                    value: browser?.searchSession?.minimumStars ?? 0)
    }

    override func draw(_ dirtyRect: NSRect) {
        stars.draw()
        label("星级筛选", R(x: 20, y: 80, width: 95, height: 36), 13, ink, .medium)
        label(stars.value == 0 ? "不限" : "\(stars.value) 星及以上",
              R(x: bounds.maxX - 128, y: 80, width: 108, height: 36), 12, sub, .medium, .right)
        icon("magnifyingglass", R(x: 16, y: 0, width: 18, height: 42), 14, accent)
        label("全库搜索", R(x: 42, y: 0, width: 100, height: 42), 15, ink, .semibold)
    }

    @objc private func hide() { browser?.hideSearch() }

    override func mouseDown(with event: NSEvent) {
        dragOrigin = convert(event.locationInWindow, from: nil)
        stars.buttons { rect, value in
            if rect.contains(dragOrigin) { browser?.searchSession?.minimumStars = value }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let browser, dragOrigin.y < 43 else { return }
        let p = browser.convert(event.locationInWindow, from: nil)
        browser.searchOrigin = NSPoint(x: p.x - dragOrigin.x, y: p.y - dragOrigin.y)
        resize()
    }
}

extension Browser {
    func showSearch() {
        closeWorkspace()
        stopSlide()
        if searchPanel == nil {
            if beforeSearch == nil { beforeSearch = SearchPosition(self) }
            let session = searchSession ?? SearchSession(self)
            searchSession = session
            let panel = FloatingSearch(self, session)
            searchPanel = panel
            addSubview(panel)
            needsDisplay = true
        }
    }

    func hideSearch() {
        guard let searchPanel else { return }
        window?.makeFirstResponder(self)
        searchPanel.removeFromSuperview()
        self.searchPanel = nil
        addSubview(searchField)
        searchField.frame = searchFrame
        needsDisplay = true
    }
}

extension SearchDraft.Row {
    var minimumStars: Int? {
        guard field == .stars, !excluded, upper.isEmpty, let value = Int(lower), (1...5).contains(value) else { return nil }
        return value
    }
}

extension Browser {
    func drawSearchTags(_ session: SearchSession, at start: CGFloat) -> CGFloat {
        let tags = session.tags
        let limit = min(7, max(2, Int((bounds.height - 572) / 26)))
        session.firstTag = min(session.firstTag, max(0, tags.count - limit))
        var y = start
        let pending = session.changed
        label(pending ? "待提交" : query.isEmpty ? "搜索条件" : "已生效",
              R(x: 18, y: y, width: 72, height: 26), 12, pending ? gold : sub, .medium)
        if tags.count > limit {
            button(R(x: 83, y: y, width: 26, height: 26), "chevron.up") {
                session.firstTag = max(0, session.firstTag - limit)
            }
            button(R(x: 109, y: y, width: 26, height: 26), "chevron.down") {
                session.firstTag += limit
            }
        }
        button(R(x: 138, y: y, width: 66, height: 26), "trash", "清空", false, session.clear)
        y += 28
        for item in tags.dropFirst(session.firstTag).prefix(limit) {
            let frame = R(x: 14, y: y, width: sidebar - 28, height: 23)
            box(frame, frame.contains(hover) ? over : active, 7)
            label(item.title, R(x: 22, y: y, width: frame.width - 35, height: 23), 12, ink)
            icon("xmark", R(x: frame.maxX - 24, y: y, width: 22, height: 23), 10, sub)
            hit(frame, item.remove)
            y += 26
        }
        if searchPanel == nil && pending {
            button(R(x: 10, y: y, width: 80, height: 30), "arrow.uturn.backward", "撤销", false, session.discard)
            button(R(x: 94, y: y, width: 110, height: 30), "return", "提交搜索", true) { session.parse(applyNow: true) }
            y += 32
        }
        return y + 4
    }
}

// Capture navigation, never the old result set. Refilter the current library
// on return so a removed photo cannot reappear after an index update.
struct SearchPosition {
    let root, path, previous: String
    let day, photo, source: String?
    let onMac, unified, grid, strip, sidebar, zoom: Bool
    let index: Int
    let offset: NSPoint
    let gridY, stripX, sideY: CGFloat
    let folded, checked: Set<String>
    let location: LocationFilter
    let filter: Filter

    init(_ b: Browser) {
        root = b.root
        source = b.currentSource?.folder.relative
        path = b.folderPath
        previous = b.previousFolderPath
        day = b.day
        photo = b.current?.id
        onMac = b.onMac
        unified = b.unified
        grid = b.grid
        strip = b.strip
        sidebar = b.side
        zoom = b.zoom
        index = b.index
        offset = b.offset
        gridY = b.gridY
        stripX = b.stripX
        sideY = b.sideY
        folded = b.folded
        checked = b.checkedPhotos
        location = b.locationFilter
        filter = b.filter
    }

    func restore(_ b: Browser) {
        guard b.root == root else { return }
        if let indexing = b.indexingFolders, b.scanning === indexing {
            b.stopSourceNavigation()
            b.indexingFolders = nil
        }
        b.onMac = onMac
        b.unified = unified
        b.folderPath = path
        if let source, b.loadedSource == nil {
            // A completed full-library inventory supersedes the old page.
            b.unified = true
            b.folderPath = source.isEmpty ? root : root + "/" + source
        }
        b.previousFolderPath = previous
        b.day = day
        b.locationFilter = location
        b.filter = filter
        b.grid = grid
        b.strip = strip
        b.side = sidebar
        b.folded = folded
        b.sideY = sideY
        b.needsLayout = true
        b.rebuild(photo, at: index) {
            b.checkedPhotos = checked.intersection(b.list.map(\.cacheID))
            guard photo == b.current?.id else { return }
            b.zoom = zoom
            b.offset = offset
            b.gridY = gridY
            b.stripX = stripX
            b.needsDisplay = true
        }
    }
}

extension Browser {
    func resetSearchEditor() {
        hideSearch()
        searchSession?.people.cancelSearch()
        searchSession = nil
        beforeSearch = nil
        activeAlbum = nil
        searchField.stringValue = ""
        needsDisplay = true
    }

    func exitSearch() {
        let position = beforeSearch
        query = ""
        if let position { position.restore(self) }
        else { rebuild(current?.id) }
    }
}
#endif
