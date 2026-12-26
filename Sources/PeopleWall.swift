#if LUMA2
import SwiftUI

/// The management wall can contain thousands of groups. Keep the document
/// geometry independent of cell creation, image delivery and pagination.
struct PeopleWall: NSViewRepresentable {
    @ObservedObject var session: PeopleSession

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = WallScroll()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.horizontalScrollElasticity = .none
        let wall = PeopleWallDocument(session)
        scroll.documentView = wall
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(wall, selector: #selector(PeopleWallDocument.viewportChanged),
                                               name: NSView.boundsDidChangeNotification, object: clip)
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        (view.documentView as? PeopleWallDocument)?.update()
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: ()) {
        (view.documentView as? PeopleWallDocument)?.stop()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

// SwiftUI can install a zero-size scroll view before the first layout.
// A clip bounds notification alone does not cover that first resize.
private final class WallScroll: NSScrollView {
    override func layout() {
        super.layout()
        (documentView as? PeopleWallDocument)?.viewportChanged()
    }
}

final class PeopleWallDocument: NSView {
    private let session: PeopleSession
    private var revision: UUID?
    private var columns = 1
    private var strideX: CGFloat = 0
    private var strideY: CGFloat = 1
    private var size: CGFloat = 0
    private var cells = [Int: WallCell]()
    private var shown = 0..<0
    private var visible = 0..<0
    private var selected = Set<String>()
    private var ignored = false
    private var updating = false
    private var enabled = false
    private var paging: Task<Void, Never>?
    private var settled: Task<Void, Never>?
    private let footer = NSTextField(labelWithString: "")
    override var isFlipped: Bool { true }

    init(_ session: PeopleSession) {
        self.session = session
        super.init(frame: .zero)
        footer.alignment = .center
        footer.textColor = sub
        footer.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        addSubview(footer)
    }

    required init?(coder: NSCoder) { fatalError() }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        enabled = false
        paging?.cancel()
        settled?.cancel()
        for cell in cells.values { cell.cancel() }
    }

    func update() {
        let active = session.detail == nil && session.mergeDraft == nil && !session.groups.isEmpty
        guard active else {
            if enabled {
                enabled = false
                paging?.cancel()
                paging = nil
                settled?.cancel()
                for cell in cells.values { cell.cancel() }
            }
            return
        }
        let refresh = !enabled || revision != session.wallRevision || ignored != session.showingIgnored
        enabled = true
        revision = session.wallRevision
        ignored = session.showingIgnored
        let next = Set(session.selection.groups.map(\.id))
        let changed = selected.symmetricDifference(next)
        selected = next
        layoutCells(refresh: refresh)
        if !changed.isEmpty {
            for (i, cell) in cells where session.groups.indices.contains(i) && changed.contains(session.groups[i].id) {
                cell.avatar.selected = selected.contains(session.groups[i].id)
            }
        }
    }

    @objc func viewportChanged() { layoutCells(refresh: false) }

    private func layoutCells(refresh: Bool) {
        guard enabled, !updating, let scroll = enclosingScrollView else { return }
        updating = true
        defer { updating = false }
        let width = scroll.contentView.bounds.width
        let height = scroll.contentView.bounds.height
        guard width > 40, height > 0 else { return }
        let resized = width != frame.width || size != session.wallSize
        let count = session.groups.count
        let more = count < session.total
        if resized || refresh {
            size = session.wallSize
            columns = max(1, Int((width - 30) / (size + 17)))
            strideX = (width - 30) / CGFloat(columns)
            strideY = size + (ignored ? 42 : 57)
            let bottom = 18 + CGFloat((count + columns - 1) / columns) * strideY
            footer.isHidden = !more
            if more {
                footer.stringValue = "\(count) / \(session.total)"
                footer.frame = R(x: 0, y: bottom, width: width, height: 24)
            }
            let extent = NSSize(width: width, height: bottom + (more ? 36 : 0))
            if frame.size != extent { setFrameSize(extent) }
        }
        let viewport = scroll.documentVisibleRect
        if more && viewport.maxY + min(210, height * 0.24) >= footer.frame.minY {
            if !session.busy && !session.paging && paging == nil && session.issue.isEmpty {
                paging = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
                    guard let self else { return }
                    paging = nil
                    guard enabled, session.detail == nil, session.groups.count == count,
                          !session.busy, !session.paging else { return }
                    session.nextPage()
                }
            }
        } else {
            paging?.cancel()
            paging = nil
        }
        // Keep a fixed-size window with a spare row on either side. Shift
        // it inward at the ends instead of destroying and recreating rows.
        let windowRows = Int(ceil(height / strideY)) + 3
        let lastStart = max(0, (count + columns - 1) / columns - windowRows)
        let start = min(lastStart, max(0, Int((viewport.minY - 18) / strideY) - 1))
        let range = (start * columns)..<min(count, (start + windowRows) * columns)
        if range != shown || resized || refresh {
            var spare = [WallCell]()
            for i in shown where !range.contains(i) {
                if let cell = cells.removeValue(forKey: i) {
                    cell.cancel()
                    spare.append(cell)
                }
            }
            for i in range where refresh || resized || !shown.contains(i) {
                let cell = cells[i] ?? spare.popLast() ?? WallCell(session)
                let group = session.groups[i]
                let x = 15 + (CGFloat(i % columns) + 0.5) * strideX
                cell.frame = R(x: round(x - (size + 9) / 2), y: 14 + CGFloat(i / columns) * strideY,
                               width: size + 9, height: strideY - 8)
                cell.configure(group, size: size, selected: selected.contains(group.id), ignored: ignored)
                if cell.superview == nil { addSubview(cell) }
                cells[i] = cell
            }
            for cell in spare { cell.removeFromSuperview() }
            shown = range
        }
        // At either end the reuse window can stay fixed while new rows
        // become visible. Schedule cold misses by visible row, independently.
        let first = max(0, Int((viewport.minY - 14) / strideY))
        let end = max(first, Int(ceil((viewport.maxY - 14) / strideY)))
        let next = min(count, first * columns)..<min(count, end * columns)
        guard refresh || resized || visible != next else { return }
        visible = next
        settled?.cancel()
        settled = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(190)) } catch { return }
            guard let self, enabled else { return }
            // Bound cold downloads to visible, stationary rows. Disk reads
            // have their own queue and never wait for this batch.
            var attempt = 0
            while !Task.isCancelled && enabled {
                let missing = visible.compactMap { self.cells[$0] }.filter { $0.missingCover?.shot != nil }
                var waiting = false
                for start in stride(from: 0, to: missing.count, by: 4) {
                    guard !Task.isCancelled else { return }
                    let batch = missing[start..<min(start + 4, missing.count)]
                    let result = await session.fetchPortraits(batch.compactMap(\.missingCover))
                    guard !Task.isCancelled else { return }
                    for cell in batch {
                        if result == .local { await cell.generateIfMissing() }
                        else { cell.showCached() }
                    }
                    if result == .offline { waiting = true; break }
                    if result == .pending { waiting = true }
                    if result == .unavailable { return }
                }
                guard waiting else { return }
                let delay = [1, 3, 7, 15, 30][min(attempt, 4)]
                attempt += 1
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }
}

private final class WallAvatar: NSButton {
    var selected = false {
        didSet {
            guard selected != oldValue else { return }
            setAccessibilityValue(selected ? "已选" : "未选")
            needsDisplay = true
        }
    }
    var portrait: NSImage? { didSet { needsDisplay = true } }
    var unavailable = false { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 4, dy: 4)
        box(r, over, r.width / 2)
        if let portrait {
            withClip(r, r.width / 2) { picture(portrait, r, true) }
        } else {
            icon(unavailable ? "person.crop.circle" : "person.fill", r, r.width * 0.29, dim)
        }
        border(r, .white.withAlphaComponent(0.08), r.width / 2)
        if selected {
            border(bounds.insetBy(dx: 1, dy: 1), accent, bounds.width / 2, 2)
            let check = R(x: bounds.maxX - 26, y: bounds.maxY - 26, width: 22, height: 22)
            box(check, bg, 11)
            icon("checkmark.circle.fill", check, 19, accent)
        }
    }
}

private final class WallCell: NSView, NSTextFieldDelegate {
    private let session: PeopleSession
    private var group: PeopleGroup?
    let avatar = WallAvatar()
    private let dots = NSButton()
    private let name = NSButton()
    private var editor: NSTextField?
    private var tile: Task<Void, Never>?
    private var ignored = false
    private var loaded = false
    override var isFlipped: Bool { true }

    init(_ session: PeopleSession) {
        self.session = session
        super.init(frame: .zero)
        for button in [avatar, dots, name] {
            button.isBordered = false
            button.title = ""
            button.target = self
            addSubview(button)
        }
        avatar.action = #selector(choose)
        dots.action = #selector(openGroup)
        dots.imagePosition = .imageOnly
        dots.image = NSImage(systemSymbolName: "ellipsis.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 20, weight: .medium)
                .applying(.init(paletteColors: [accent, panelColor])))
        dots.toolTip = "整理人脸"
        name.action = #selector(editName)
        name.font = .systemFont(ofSize: 12)
        name.lineBreakMode = .byTruncatingTail
    }

    required init?(coder: NSCoder) { fatalError() }

    func cancel() {
        tile?.cancel()
        tile = nil
    }

    func configure(_ item: PeopleGroup, size: CGFloat, selected: Bool, ignored: Bool) {
        let same = group.map { PeopleGroup.sameOption($0, item) } == true && self.ignored == ignored
        if same && avatar.frame.width == size + 8 && (loaded || tile != nil || item.cover.shot == nil) {
            avatar.selected = selected
            return
        }
        avatar.frame = R(x: 0, y: 0, width: size + 8, height: size + 8)
        dots.frame = R(x: size - 24, y: 3, width: 28, height: 28)
        name.frame = R(x: 0, y: size + 5, width: bounds.width, height: 24)
        editor?.frame = name.frame
        avatar.selected = selected
        avatar.setAccessibilityValue(selected ? "已选" : "未选")
        if !same {
            cancel()
            if editor != nil { endEditing(save: false) }
            self.ignored = ignored
            group = item
            avatar.portrait = nil
            avatar.unavailable = item.cover.shot == nil
            loaded = false
            avatar.toolTip = item.title + " · \(item.count) 张人脸"
            avatar.setAccessibilityLabel((ignored ? "恢复" : "选择") + item.title)
            dots.isHidden = ignored
            dots.setAccessibilityLabel("整理人脸，" + item.title)
            name.title = ignored ? "恢复 \(item.count) 张" : item.title
            name.contentTintColor = ignored ? accent : ink
            name.setAccessibilityLabel((ignored ? "恢复" : "修改组名，") + item.title)
            name.toolTip = ignored ? item.title : "点击修改组名 · " + item.title
            needsDisplay = true
        }
        guard !loaded, tile == nil, item.cover.shot != nil else { return }
        if let cached = session.cachedPortrait(item.cover) { display(cached); return }
        tile = Task { [weak self, session] in
            let image = await session.storedPortrait(item.cover)
            guard let self, !Task.isCancelled else { return }
            tile = nil
            loaded = true
            if let image { display(image) }
        }
    }

    private func display(_ image: CGImage) {
        loaded = true
        avatar.portrait = NSImage(cgImage: image, size: .zero)
    }

    var missingCover: PeopleFace? { avatar.portrait == nil ? group?.cover : nil }

    func showCached() {
        if let face = missingCover, let image = session.cachedPortrait(face) { display(image) }
    }

    func generateIfMissing() async {
        guard let face = group?.cover, face.shot != nil, avatar.portrait == nil else { return }
        if let tile { await tile.value }
        guard !Task.isCancelled, avatar.portrait == nil else { return }
        let image = await session.portrait(face, fetchRemote: false)
        guard !Task.isCancelled, group?.cover.id == face.id else { return }
        if let image { display(image) } else { avatar.unavailable = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !ignored, let group else { return }
        label("\(number(group.count)) 张人脸", R(x: 0, y: name.frame.maxY, width: bounds.width, height: 16),
              11, sub, .regular, .center, mono: true)
    }

    @objc private func choose() {
        guard let group, !session.busy else { return }
        if ignored { session.restore(group) } else { session.toggle(group) }
    }

    @objc private func openGroup() {
        guard let group, !session.busy, !ignored else { return }
        session.open(group)
    }

    @objc private func editName() {
        guard let group, !session.busy, editor == nil else { return }
        if ignored { session.restore(group); return }
        let field = NSTextField(frame: name.frame)
        field.stringValue = group.name
        field.alignment = .center
        field.delegate = self
        field.placeholderString = "人物组名"
        editor = field
        name.isHidden = true
        addSubview(field)
        field.selectText(nil)
    }

    private func endEditing(save: Bool) {
        guard let field = editor else { return }
        editor = nil
        field.delegate = nil
        field.removeFromSuperview()
        name.isHidden = false
        if save, let group, !session.busy { session.rename(group, field.stringValue) }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        let movement = obj.userInfo?["NSTextMovement"] as? Int
        endEditing(save: movement != NSTextMovement.cancel.rawValue)
    }
}
#endif
