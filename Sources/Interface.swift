import AppKit

typealias R = NSRect
extension NSColor {
    convenience init(rgb: Int) {
        self.init(
            srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}
let bg = NSColor(rgb: 0x101114)
let panelColor = NSColor(rgb: 0x1c1e22)
let bar = NSColor(rgb: 0x191b1e)
let line = NSColor(rgb: 0x303238)
let ink = NSColor(rgb: 0xf2f3f6)
let sub = NSColor(rgb: 0xb0b4bd)
let dim = NSColor(rgb: 0x858b98)
let accent = NSColor(rgb: 0x84e2cd)
let gold = NSColor(rgb: 0xffca66)
let active = NSColor(rgb: 0x28433f)
let over = NSColor(rgb: 0x303339)
func box(_ r: R, _ c: NSColor, _ radius: CGFloat = 0) {
    c.setFill()
    if radius == 0 { r.fill() } else { NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill() }
}
func border(_ r: R, _ color: NSColor, _ radius: CGFloat, _ thickness: CGFloat = 1) {
    color.setStroke()
    let p = NSBezierPath(
        roundedRect: r.insetBy(dx: thickness / 2, dy: thickness / 2), xRadius: radius, yRadius: radius)
    p.lineWidth = thickness
    p.stroke()
}
func label(
    _ s: String, _ r: R, _ size: CGFloat = 13, _ c: NSColor = ink, _ weight: NSFont.Weight = .regular,
    _ align: NSTextAlignment = .left, mono: Bool = false, lineBreak: NSLineBreakMode = .byTruncatingTail
) {
    guard r.width > 0 else { return }
    let f =
        mono
        ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        : NSFont.systemFont(ofSize: size, weight: weight)
    let p = NSMutableParagraphStyle()
    p.alignment = align
    p.lineBreakMode = lineBreak
    let attr: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: c, .paragraphStyle: p]
    let h = ceil((s as NSString).size(withAttributes: attr).height)
    (s as NSString).draw(
        in: R(x: r.minX, y: round(r.midY - h / 2), width: r.width, height: h + 2), withAttributes: attr)
}
private var glyphs = [String: NSImage]()
func icon(_ name: String, _ r: R, _ size: CGFloat = 14, _ color: NSColor = sub, _ weight: NSFont.Weight = .medium)
{
    let key = name + " \(size) \(color) \(weight.rawValue)"
    if glyphs[key] == nil {
        let conf = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(
            .init(paletteColors: [color]))
        glyphs[key] = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(conf)
    }
    if let im = glyphs[key] {
        im.draw(
            in: R(
                x: round(r.midX - im.size.width / 2), y: round(r.midY - im.size.height / 2), width: im.size.width,
                height: im.size.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
            hints: nil)
    }
}
func withClip(_ r: R, _ radius: CGFloat = 0, _ body: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).addClip()
    body()
    NSGraphicsContext.restoreGraphicsState()
}
func displayDate(_ d: String) -> String {
    let a = String(d.prefix(6))
    if a.count == 6 && Int(a) != nil {
        return String(a.dropFirst(2).prefix(2)) + " 月 " + String(a.suffix(2)) + String(d.dropFirst(6)) + " 日"
    }
    return d
}
func year(_ d: String) -> String { d.count >= 6 && Int(d.prefix(6)) != nil ? "20" + d.prefix(2) : "其他" }
struct DateRow {
    let path: String
    let title: String
    let count: Int?
    var depth = 0
    #if LUMA2
    var folder = false
    var datePath: String?
    #endif
}

func number(_ n: Int) -> String { n.formatted(.number.locale(Locale(identifier: "en_US"))) }
func pictureFrame(
    _ im: NSImage, _ area: R, _ fill: Bool = false, _ scale: CGFloat? = nil, _ offset: NSPoint = .zero
) -> R {
    let x = area.width / im.size.width
    let y = area.height / im.size.height
    let factor = scale ?? (fill ? max(x, y) : min(x, y))
    let w = round(im.size.width * factor)
    let h = round(im.size.height * factor)
    let dx = max(0, (w - area.width) * 0.5)
    let dy = max(0, (h - area.height) * 0.5)
    let r = R(
        x: round(area.midX - w * 0.5 + min(dx, max(-dx, offset.x))),
        y: round(area.midY - h * 0.5 + min(dy, max(-dy, offset.y))), width: w, height: h)
    return r
}
func picture(_ im: NSImage, _ area: R, _ fill: Bool = false, _ scale: CGFloat? = nil, _ offset: NSPoint = .zero) {
    let r = pictureFrame(im, area, fill, scale, offset)
    im.draw(
        in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
        hints: [.interpolation: NSImageInterpolation.medium])
}

// The same five controls rate a photo and set the search minimum.
struct RatingStars {
    let center: NSPoint
    let height: CGFloat
    let value: Int

    func buttons(_ each: (R, Int) -> Void) {
        for i in 1...5 {
            let frame = R(x: center.x + CGFloat(i - 3) * 30 - 15, y: center.y - height / 2,
                          width: 30, height: height)
            each(frame, i == value ? 0 : i)
        }
    }

    func draw(hover: NSPoint? = nil) {
        buttons { rect, next in
            let on = next <= value
            let color = hover.map(rect.contains) == true ? ink : on ? gold : dim
            icon(on ? "star.fill" : "star", rect, 18, color, .regular)
        }
    }
}

// Both thumbnail views use the same geometry for drawing, track clicks
// and dragging. The entire gutter is interactive, including the padding.
struct ThumbnailScrollbar {
    static let gutter: CGFloat = 20
    let horizontal: Bool
    let hitRect, track, thumb: R
    let maxOffset: CGFloat

    init?(viewport: R, horizontal: Bool, offset: CGFloat, maxOffset: CGFloat) {
        let length = horizontal ? viewport.width : viewport.height
        guard length > 60, min(viewport.width, viewport.height) >= Self.gutter else { return nil }
        self.horizontal = horizontal
        self.maxOffset = maxOffset
        hitRect = horizontal
            ? R(x: viewport.minX, y: viewport.maxY - Self.gutter, width: length, height: Self.gutter)
            : R(x: viewport.maxX - Self.gutter, y: viewport.minY, width: Self.gutter, height: length)
        let inset = (Self.gutter - 8) / 2
        track = hitRect.insetBy(dx: horizontal ? 12 : inset, dy: horizontal ? inset : 12)
        let span = horizontal ? track.width : track.height
        let size = max(36, span * length / (length + maxOffset))
        let start = maxOffset > 0 ? (span - size) * min(1, max(0, offset / maxOffset)) : 0
        thumb = horizontal
            ? R(x: track.minX + start, y: track.minY, width: size, height: track.height)
            : R(x: track.minX, y: track.minY + start, width: track.width, height: size)
    }

    func grabOffset(at point: NSPoint) -> CGFloat {
        let grab = horizontal ? point.x - thumb.minX : point.y - thumb.minY
        let size = horizontal ? thumb.width : thumb.height
        return (0...size).contains(grab) ? grab : size / 2
    }

    func offset(at point: NSPoint, grabOffset: CGFloat) -> CGFloat {
        let travel = horizontal ? track.width - thumb.width : track.height - thumb.height
        guard travel > 0 else { return 0 }
        let position = horizontal ? point.x - track.minX : point.y - track.minY
        return min(1, max(0, (position - grabOffset) / travel)) * maxOffset
    }

    func draw(hover: NSPoint) {
        box(track, line, 4)
        let color = maxOffset > 0 ? (hitRect.contains(hover) ? accent : dim) : dim.withAlphaComponent(0.25)
        box(thumb, color, 4)
    }
}

extension Browser: NSViewToolTipOwner {
    var thumbnailScrollbar: ThumbnailScrollbar? {
        guard workspace == nil, current != nil, grid || strip else { return nil }
        return ThumbnailScrollbar(viewport: grid ? media : rail, horizontal: !grid,
                                  offset: grid ? gridY : stripX, maxOffset: grid ? gridMax : stripMax)
    }

    var photoPoseButton: NSRect { R(x: bounds.width - 140, y: 13, width: 124, height: 32) }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        guard workspace == nil, setPicker == nil, photoPoseButton.contains(point) else { return "" }
        #if LUMA2
        if convertingPose { return "停止" }
        return "照片转白模 ⇧⌘P · 用本机 SAM 原生网格展示姿势，多人时请选择人物"
        #else
        if convertingPose { return "停止识别" }
        return "照片转白模 ⇧⌘P · 在「图库 → 白模识别方式」选择三维姿态，可用 SAM 原生网格"
        #endif
    }

    func hit(_ r: R, _ action: @escaping () -> Void) { hits.append((r, action)) }
    func button(
        _ r: R, _ symbol: String, _ title: String = "", _ selected: Bool = false, _ action: @escaping () -> Void
    ) {
        let c = selected ? accent : r.contains(hover) ? ink : sub
        if selected || r.contains(hover) { box(r, selected ? active : over, 7) }
        if title.isEmpty {
            icon(symbol, r, 14, c)
        } else {
            icon(symbol, R(x: r.minX + 4, y: r.minY, width: 26, height: r.height), 13, c)
            label(title, R(x: r.minX + 32, y: r.minY, width: r.width - 34, height: r.height), 12, c, .medium)
        }
        hit(r, action)
    }
    override func draw(_ dirtyRect: NSRect) {
        folderRows.removeAll(keepingCapacity: true)
        hits.removeAll(keepingCapacity: true)
        box(bounds, bg)
        if let workspace {
            #if LUMA2
            visibleThumbnails.cancel()
            #endif
            drawWorkspaceHeader(workspace)
            return
        }
        let w = bounds.width
        let h = bounds.height
        let x = sidebar
        let railHeight: CGFloat = strip && !grid ? 92 + ThumbnailScrollbar.gutter : 0
        let bottom = h - (embedded ? 0 : 32) - railHeight - 56
        let top: CGFloat = embedded ? 0 : 58
        media = R(x: x, y: top, width: width, height: max(0, bottom - top))
        rail = R(x: x, y: bottom + 56, width: width, height: railHeight)
        var visible = [Int]()
        if !list.isEmpty {
            if grid {
                gridY = min(gridMax, gridY)
                let low = max(0, Int(gridY / gridStep) * columns)
                let high = min(list.count, (Int((gridY + media.height) / gridStep) + 1) * columns)
                if high > low { visible = Array(low..<high) }
            } else if strip {
                stripX = min(stripMax, stripX)
                let low = max(0, Int(stripX / 112) - 1)
                let high = min(list.count, Int((stripX + width) / 112) + 1)
                if high > low { visible = Array(low..<high) }
            }
        }
        if let inspection, !inspection.current(in: self) { self.inspection = nil }
        #if LUMA2
        // A row label can still be in the clip after its image has scrolled out.
        let shown = visible.filter { thumbnailFrame($0).intersects(grid ? media : rail) }
        if embedded { requestMoreMembers(visible: shown) }
        let tiles = visibleThumbnails.update(self, visible: shown)
        pipe.update(list, index, direction, shown, zoom, grid, info: showInfo, tiles: tiles)
        #else
        pipe.update(list, index, direction, visible, zoom, grid, info: showInfo)
        #endif
        if let s = current {
            if grid { drawGrid(visible) } else { drawPhoto(s) }
            if !grid && strip { drawFilm(visible) }
            thumbnailScrollbar?.draw(hover: hover)
            drawControls(s, bottom)
        } else if embedded {
            #if LUMA2
            let text = faceSession?.busy == true || faceSession?.paging == true ? "正在读取照片…" : "当前没有可用的照片"
            label(text, media, 15, sub, .medium, .center)
            #endif
        } else if welcomesSelection || awaitsConnection {
            drawWelcome()
        } else {
            let y = media.midY
            icon("photo.on.rectangle.angled", R(x: x, y: y - 58, width: width, height: 42), 32, dim)
            #if LUMA2
            let noMatch = incompleteSearch ?? (scopePhotos.isEmpty ? "没有可用的照片" : "当前范围没有符合条件的照片")
            #else
            let noMatch = scopePhotos.isEmpty ? "没有可用的照片" : "当前范围没有符合条件的照片"
            #endif
            label(
                searching ? "正在筛选…" : (onMac ? macLoading : scanning != nil)
                    ? "正在读取照片目录" : mac.catalog == nil && filter.requiresCatalog ? "LrC 导入状态未知" : noMatch,
                R(x: x, y: y, width: width, height: 30), 17, ink, .medium, .center)
            #if LUMA2
            let fallback = onMac ? (mac.warnings.first ?? "本机照片") : (job.isEmpty ? librarySubtitle : job)
            let detail = peopleFilter.flatMap { $0.detail.isEmpty ? nil : $0.detail } ?? fallback
            let clear = "清除筛选"
            #else
            let detail = onMac ? (mac.warnings.first ?? "本机照片") : (job.isEmpty ? status : job)
            let clear = "显示全部照片"
            #endif
            label(
                detail,
                R(x: x + 40, y: y + 31, width: width - 80, height: 24), 12, sub,
                .regular, .center)
            if onMac ? !macLoading : scanning == nil {
                button(
                    R(x: x + width / 2 - 65, y: y + 76, width: 130, height: 32), "arrow.counterclockwise",
                    scopePhotos.isEmpty ? (onMac ? "刷新本机" : "选择文件夹") : clear, true
                ) { [unowned self] in
                    if setPicker != nil { setFilter(.all); return }
                    #if LUMA2
                    if scopePhotos.isEmpty && !onMac && sourceFolder != nil { showSourceFolders(); return }
                    #endif
                    if scopePhotos.isEmpty { if onMac { loadMac() } else { source() } }
                    else {
                        locationFilter = .all
                        #if LUMA2
                        setDay(day)
                        #else
                        setDay(nil)
                        #endif
                    }
                }
            }
        }
        if !embedded {
            box(R(x: 0, y: 0, width: w, height: 58), bar)
            drawInspectorHeader()
            if let current, showInfo { drawInspector(current) }
            if sidebar > 0 { drawSidebar() }
            drawTop()
            drawFooter()
        }
        if !notice.isEmpty {
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byCharWrapping
            let message = NSAttributedString(string: notice, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: ink, .paragraphStyle: style
            ])
            let size = message.boundingRect(with: NSSize(width: min(530, width - 76), height: media.height - 60),
                                            options: .usesLineFragmentOrigin)
            let toast = R(x: round(media.midX - size.width / 2) - 15, y: round(media.maxY - size.height) - 36,
                          width: ceil(size.width) + 30, height: ceil(size.height) + 20)
            box(toast, over.withAlphaComponent(0.97), 10)
            message.draw(in: toast.insetBy(dx: 14, dy: 9))
        }
    }
    var compactTools: Bool { bounds.width - sidebar < 920 }
    var libraryTitle: String {
        #if LUMA2
        if singlePhoto { return sourceTitle }
        return "照片图库"
        #else
        return unified ? "去重全库" : onMac ? "本机" : sourceTitle
        #endif
    }
    #if LUMA2
    var librarySubtitle: String {
        if singlePhoto || welcomesSelection || awaitsConnection { return status }
        if root.isEmpty { return "本地" }
        if let current, current.sharedDigests != nil, !online || pipe.failed(current, zoom ? .detail : .view) {
            return "原片暂不可用"
        }
        if !online {
            if scanning != nil { return "正在读取图库" }
            return (hasNAS ? "NAS" : "文件夹") + "离线"
        }
        if hasNAS { return "本地与 NAS" }
        return mac.photos.isEmpty ? "所选文件夹" : "本地与所选文件夹"
    }
    #endif
    var recycleSelectionWidth: CGFloat {
        #if LUMA2
        if !singlePhoto && !checkedPhotos.isEmpty { return compactTools ? 38 : 101 }
        #endif
        return 0
    }
    var transferWidth: CGFloat {
        #if LUMA_PREVIEW
        return 0
        #else
        return (compactTools ? 40 : 116) + recycleSelectionWidth
        #endif
    }
    var taskButton: R {
        R(x: bounds.width - 146 - transferWidth - 73, y: 13, width: 72, height: 32)
    }
    var compactFilter: Bool {
        let left = sidebar > 0 ? sidebar + 12 : 84
        return compactTools || bounds.width - left - transferWidth < 880
    }
    var filterButton: R {
        if setPicker != nil { return R(x: bounds.width - 154, y: 13, width: 134, height: 32) }
        let size: CGFloat = compactFilter ? 36 : 116
        return R(x: bounds.width - 325 - transferWidth - size, y: 13, width: size, height: 32)
    }
    var searchFrame: R {
        let start = (sidebar > 0 ? sidebar + 12 : 84) + 204
        let end = filterButton.minX - 44
        let available = end - start
        #if LUMA2
        let size = available >= 270 ? min(460, max(136, available - 220)) : available
        #else
        let size = available > 352 ? min(460, max(176, available - 220)) : available
        #endif
        return R(x: end - size, y: 15, width: max(100, size), height: 28)
    }
    func drawWelcome() {
        let offline = awaitsConnection
        let middle = floor(bounds.midY)
        func row(_ y: CGFloat, _ h: CGFloat) -> R {
            R(x: media.minX + 12, y: middle + y, width: media.width - 24, height: h)
        }
        icon(offline ? "externaldrive.badge.wifi" : "photo.on.rectangle.angled", row(-132, 66), 46, accent, .regular)
        label(offline ? sourceTitle + " 未连接" : "从一张照片开始", row(-47, 36), 25, ink, .semibold, .center)
        label(offline ? root : "也可以打开文件夹，浏览全部照片或单选任意子目录。", row(-4, 24), 14, sub, .regular, .center)
        let open = R(x: media.midX - 116, y: middle + 43, width: 232, height: 42)
        box(open, open.contains(hover) ? NSColor(rgb: 0xa8f4df) : accent, 10)
        icon(offline ? "network" : "folder", R(x: open.minX + 13, y: open.minY, width: 27, height: 42), 15, bg)
        label(offline ? "连接 NAS" : "打开照片或文件夹", open.insetBy(dx: 42, dy: 0), 14, bg, .semibold, .center)
        label(offline ? "⌘K" : "⌘O", R(x: open.maxX - 49, y: open.minY, width: 34, height: 42), 13, bg, .medium, .right)
        hit(open) { [unowned self] in if offline { connect() } else { source() } }
        if offline {
            label("挂载后按 ⌘R 刷新", row(97, 24), 12, dim, .regular, .center)
            button(R(x: media.midX - 99, y: middle + 135, width: 198, height: 32),
                   "folder", "打开照片或其他文件夹    ⌘O") { [unowned self] in source() }
        } else {
            label("评分与标注保存在本机。打开照片不会移动原片或导入 Lightroom。", row(102, 24), 12, dim, .regular, .center)
        }
    }
    private var titleSpace: CGFloat {
        max(0, searchFrame.minX - (sidebar > 0 ? sidebar + 12 : 84) - 222)
    }

    #if LUMA2
    private var compactDate: String? {
        if let day { return SourceDate(day)?.date ?? day }
        guard let source = currentSource else { return nil }
        return SourceDate((source.datePath as NSString).lastPathComponent)?.date ?? source.heading
    }
    #endif
    func drawTop() {
        let w = bounds.width
        let left: CGFloat = setPicker == nil ? (sidebar > 0 ? sidebar + 12 : 84) : 174
        box(R(x: left + 45, y: 12, width: 77, height: 34), bg, 9)
        for i in 0...1 {
            let r = R(x: left + 48 + CGFloat(i * 36), y: 15, width: 35, height: 28)
            let on = (i == 0) == grid
            if on || r.contains(hover) { box(r, on ? NSColor(rgb: 0x383c42) : over, 6) }
            icon(i == 0 ? "square.grid.2x2" : "rectangle", r, 13, on ? ink : dim, .semibold)
            hit(r) { [unowned self] in switchMode(i == 0) }
        }
        if let picker = setPicker {
            button(R(x: 84, y: 13, width: 126, height: 32), "chevron.left", "返回套图列表") { [unowned self] in
                showPhotoSets()
            }
            label(picker.title, R(x: left + 138, y: 13, width: w - 815, height: 32), 14, ink, .semibold)
            let right = filterButton.minX
            label("\(list.count) 张", R(x: right - 340, y: 13, width: 90, height: 32), 13, sub, .medium, .right)
            #if LUMA2
            let batch = checkedPhotos.isEmpty ? "批量修改" : "批量修改 \(checkedPhotos.count)"
            #else
            let batch = "批量修改"
            #endif
            button(R(x: right - 234, y: 13, width: 142, height: 32), "checklist", batch) { [unowned self] in batchEdit() }
            button(R(x: right - 84, y: 13, width: 74, height: 32), "arrow.uturn.backward", "撤销") { [unowned self] in undo() }
            drawFilterButton()
            box(R(x: 0, y: 57, width: w, height: 1), line)
            return
        }
        button(R(x: left, y: 13, width: 34, height: 32), "sidebar.left") { [unowned self] in
            toggleSidebar()
        }
        button(R(x: left + 128, y: 13, width: 66, height: 32), "square.stack", "套图") { [unowned self] in
            showPhotoSets()
        }
        #if LUMA2
        var title = day.map { SourceDate($0)?.heading ?? $0 } ?? currentSource?.heading ?? libraryTitle
        #else
        let title = day.map { year($0) + " 年 " + displayDate($0) } ?? (unified ? "全部照片" : onMac ? "本机照片" : "照片来源")
        #endif
        let tools = w - 146 - transferWidth
        let review = current.map { copies(of: $0).contains { reviewReason($0) != nil } } ?? false
        button(R(x: tools - 173, y: 13, width: 34, height: 32),
               review ? "exclamationmark.triangle.fill" : "info.circle", "", showInfo) { [unowned self] in
            if grid { switchMode(false) }
            toggleInfo()
        }
        button(R(x: tools - 137, y: 13, width: 62, height: 32),
               "person.crop.rectangle", "标注", inspectorMode == .people) { [unowned self] in togglePeople() }
        let count = taskCount
        button(taskButton, "list.bullet",
               count == 0 ? "任务" : "任务 \(count)", inspectorMode == .tasks || count > 0) { [unowned self] in toggleTasks() }
        let space = titleSpace
        var titleWidth = space
        #if LUMA2
        if let progress = currentDateProgress, space > 0 {
            let width = ceil((progress.label as NSString).size(withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            ]).width) + 2
            titleWidth = max(0, space - width - 6)
            if titleWidth < 150, let date = compactDate {
                title = titleWidth < 90 ? String(date.suffix(5)) : date
            }
            label(progress.label, R(x: left + 208 + space - min(space, width), y: 5,
                                    width: min(space, width), height: 26), 12, accent, .medium, .right, mono: true)
        }
        #endif
        label(title, R(x: left + 208, y: 5, width: titleWidth, height: 26), 14, ink, .semibold)
        #if LUMA2
        if editingSearch {
            label("Esc  返回选片", searchFrame, 12, sub, .medium, .right)
        }
        #endif
        label(toolbarSummary, R(x: left + 208, y: 29, width: space, height: 18), 11, dim, .medium)
        button(
            R(x: filterButton.minX - 38, y: 13, width: 34, height: 32), "slider.horizontal.3", "", editingSearch || !query.isEmpty
        ) { [unowned self] in if editingSearch { closeInspector() } else { search() } }
        drawFilterButton()
        let pose = photoPoseButton
        box(pose, pose.contains(hover) ? NSColor(rgb: 0xa8f4df) : accent, 8)
        icon(convertingPose ? "stop.circle" : "figure.stand", R(x: pose.minX + 4, y: 13, width: 29, height: 32), 14, bg, .semibold)
        #if LUMA2
        let poseProgress = "打开中 · 停止"
        #else
        let poseProgress = "识别中 · 停止"
        #endif
        label(convertingPose ? poseProgress : "照片转白模", R(x: pose.minX + 34, y: 13, width: 88, height: 32), 13, bg, .semibold)
        hit(pose) { [unowned self] in
            if convertingPose { cancelPhotoPose() } else { showPhotoPose() }
        }
        #if !LUMA_PREVIEW
        #if LUMA2
        if recycleSelectionWidth > 0 {
            button(R(x: tools, y: 13, width: recycleSelectionWidth - 2, height: 32),
                   "trash", compactTools ? "" : "回收所选…") { [unowned self] in archiveChecked() }
        }
        #endif
        let send = R(x: tools + recycleSelectionWidth, y: 13, width: transferWidth - recycleSelectionWidth - 1, height: 32)
        if send.contains(hover) { box(send, over, 8) }
        #if LUMA2
        let manage = transfers.busy || (singlePhoto && copying != nil)
        #else
        let manage = copying != nil
        #endif
        let queue = !manage && transfers.hasQueue
        icon(
            manage ? "list.bullet" : queue ? "text.badge.plus" : singlePhoto ? "folder" : backingUpSelection ? "square.and.arrow.up" : "square.and.arrow.down",
            R(x: send.minX + 4, y: 13, width: 29, height: 32),
            13, sub, .semibold)
        label(
            compactTools ? "" : manage ? "传输管理" : queue ? "加入队列…" : singlePhoto ? "打开…" : backingUpSelection ? "同步到 NAS…" : "拷到 Mac…", R(x: send.minX + 35, y: 13, width: 80, height: 32),
            12, ink, .medium)
        hit(send) { [unowned self] in
            if manage {
                transfers.show()
            } else if singlePhoto {
                source()
            } else {
                exportDialog()
            }
        }
        #endif
        box(R(x: 0, y: 57, width: w, height: 1), line)
    }
    private func drawFilterButton() {
        let compact = setPicker == nil && compactFilter
        let title = setPicker == nil && filter == .all
            ? (locationFilter == .all ? "筛选" : locationTitle(locationFilter)) : filter.title
        button(filterButton, "line.3.horizontal.decrease.circle", compact ? "" : title,
               filter != .all || locationFilter != .all) { [unowned self] in filterMenu() }
        if !compact { icon("chevron.down", R(x: filterButton.maxX - 16, y: 13, width: 17, height: 32), 9, dim) }
    }

    func drawSidebar() {
        let w = sidebar
        let h = bounds.height
        box(R(x: 0, y: 0, width: w, height: h), panelColor)
        var brandHeight: CGFloat = 58
        #if LUMA2
        // At the minimum window width, the search field occupies the whole
        // toolbar title area. Keep the current day visible above the outline.
        if titleSpace == 0, let date = compactDate, let progress = currentDateProgress {
            brandHeight = 36
            let value = progress.label.replacingOccurrences(of: " / ", with: "/")
            let shortDate = date.count == 10 ? String(date.suffix(5)) : date
            label(shortDate + " · " + value, R(x: 76, y: 30, width: w - 120, height: 20), 11,
                  accent, .medium, .center, mono: true)
        }
        #endif
        icon("camera.aperture", R(x: 76, y: 0, width: 28, height: brandHeight), 19, accent)
        #if LUMA_PREVIEW
        label("Luma 试用", R(x: 115, y: 0, width: 92, height: 58), 16, gold, .bold)
        #else
        label(applicationName, R(x: 106, y: 0, width: 66, height: brandHeight), 19, ink, .bold)
        #endif
        box(R(x: 0, y: 57, width: w, height: 1), line)
        #if LUMA2
        drawLibrarySidebar()
        #else
        label("图库与筛选", R(x: 20, y: 65, width: 110, height: 25), 11, dim, .semibold)
        var rowY: CGFloat = 93
        func nextRow() -> R {
            defer { rowY += 33 }
            return R(x: 10, y: rowY, width: w - 20, height: 31)
        }
        func row(
            _ text: String, _ symbol: String, _ count: Int?, _ on: Bool, action: @escaping () -> Void
        ) {
            let r = nextRow()
            if on || r.contains(hover) { box(r, on ? active : over, 7) }
            icon(symbol, R(x: 16, y: r.minY, width: 30, height: 31), 13, on ? accent : sub)
            label(text, R(x: 49, y: r.minY, width: 100, height: 31), 13, on ? accent : ink, .medium)
            label(
                count.map(number) ?? "—", R(x: 140, y: r.minY, width: w - 162, height: 31), 11, on ? accent : dim, .medium,
                .right, mono: true)
            hit(r, action)
        }
        let showFilters = true
        #if LUMA_PREVIEW
        row("当前图库", "photo.stack", combined.count, true) { [unowned self] in showUnifiedLibrary() }
        row("内置示例", "photo", nil, root == LibrarySettings.demo) { [unowned self] in openDemo() }
        row("共享图库…", "network", nil, sharedCheckpoint != nil) { [unowned self] in sharedDialog() }
        #else
        row("全部照片", "photo.stack", combined.count, unified && day == nil) { [unowned self] in showUnifiedLibrary() }
        row("照片来源", "externaldrive.connected.to.line.below", library.count, !unified && !onMac) {
            [unowned self] in switchLibrary(false)
        }
        if !singlePhoto && showFilters {
            let position = nextRow()
            let choosePosition = { [unowned self] in
                _ = self.filterOptions(locationsOnly: true).popUp(positioning: nil,
                    at: NSPoint(x: position.minX, y: position.maxY), in: self)
            }
            button(position, "mappin.and.ellipse", "位置 · " + locationFilter.title, locationFilter != .all, choosePosition)
            icon("chevron.down", R(x: position.maxX - 25, y: position.minY, width: 20, height: 30), 10, sub)
        }
        #endif
        var groups: [(Filter, String, Int)] = [
            (.unrated, "circle.dashed", scopeUnrated), (.rated, "star", scopeRated),
        ]
        if onMac {
            groups.append((.catalogued, "photo.stack", mac.catalogIDs.count))
            groups.append((.lrZero, "star.slash", lrZeroCount))
            groups.append((.unmanaged, "folder", mac.photos.count - mac.catalogIDs.count))
        }
        for item in groups where showFilters {
            let count = searching || (item.0.requiresCatalog && mac.catalog == nil) ? nil : item.2
            row(item.0.title, item.1, count, filter == item.0) { [unowned self] in
                query = ""
                setFilter(item.0)
            }
        }
        row("收藏与相册", "heart.text.square", nil, inspectorMode == .organize || photoSearch.hasCollections) {
            [unowned self] in showCollections()
        }
        row("智能相册与续选", "rectangle.stack.badge.play", nil, inspectorMode == .albums) {
            [unowned self] in showSavedViews()
        }
        if !db.legacy.unmatched.isEmpty {
            row("未匹配旧评分", "star.bubble", db.legacy.unmatched.count, false) {
                [unowned self] in reviewLegacyRatings()
            }
        }
        let start = rowY + 11
        box(R(x: 18, y: start, width: w - 36, height: 1), line)
        label(unified ? "全部拍摄日期" : onMac ? "本机拍摄日期" : "来源拍摄日期", R(x: 20, y: start + 7, width: 160, height: 24), 11, dim, .semibold)
        let syncHeight: CGFloat = sharedCheckpoint == nil ? 0 : 60
        let clip = R(x: 0, y: start + 35, width: w, height: h - start - 35 - 98 - syncHeight)
        if let state = sharedCheckpoint {
            let sync = R(x: 12, y: h - 156, width: w - 24, height: 40)
            let time = state.lastSync?.formatted(date: .numeric, time: .shortened) ?? "尚未完成"
            label("共享索引  \(library.count) / \(state.total)" + (state.complete ? "" : " · 待续传"),
                  R(x: 16, y: sync.minY, width: w - 30, height: 20), 12, state.complete ? accent : gold)
            label("上次同步  " + time, R(x: 16, y: sync.minY + 20, width: w - 30, height: 20), 11, sub)
            hit(sync) { [unowned self] in sharedDialog() }
            let rating = R(x: 16, y: sync.maxY, width: w - 30, height: 20)
            label("评分 " + sharedRatingStatus, rating, 11, combined.sharedConflicts.isEmpty ? sub : gold)
            hit(rating) { [unowned self] in showSharedRatingSync() }
        }
        var dates = [String: [DateRow]]()
        if dates.isEmpty {
            for d in scopeDates {
                dates[year(d), default: []].append(DateRow(path: d, title: displayDate(d), count: scopeDays[d]?.count))
            }
        }
        let years = dates.keys.sorted { $0 == "其他" ? false : $1 == "其他" || $0 > $1 }
        let length = years.reduce(CGFloat.zero) { total, yr in
            total + 32 + (folded.contains(yr) ? 0 : CGFloat(dates[yr]?.count ?? 0) * 31)
        }
        maxSide = max(0, length - clip.height)
        sideY = min(sideY, maxSide)
        var y = clip.minY - sideY
        withClip(clip) {
            for yr in years {
                let fold = folded.contains(yr)
                let header = R(x: 12, y: y, width: w - 24, height: 32)
                if header.intersects(clip) {
                    icon(
                        fold ? "chevron.right" : "chevron.down", R(x: 16, y: y, width: 20, height: 32), 9, sub,
                        .bold)
                    label(yr, R(x: 40, y: y, width: 100, height: 32), 13, ink, .semibold)
                    hit(header.intersection(clip)) { [unowned self] in
                        if fold { folded.remove(yr) } else { folded.insert(yr) }
                    }
                }
                y += 32
                if fold { continue }
                for item in dates[yr] ?? [] {
                    let d = item.path
                    let r = R(x: 10, y: y, width: w - 20, height: 30)
                    defer { y += 31 }
                    if !clip.intersects(r) { continue }
                    folderRows.append((r.intersection(clip), item))
                    let marked = markedDates.contains(d)
                    let on = day == d
                    if on || r.contains(hover) { box(r, on ? active : over, 6) }
                    if marked { icon("minus.circle", R(x: 15, y: y, width: 20, height: 30), 12, gold) }
                    let x = 40 + CGFloat(min(3, item.depth)) * 13
                    let end = item.count == nil ? w - 17 : w - 65
                    label(item.title, R(x: x, y: y, width: end - x, height: 30), 13, on ? accent : sub,
                          on ? .semibold : .regular)
                    if let count = item.count {
                        label(number(count), R(x: w - 62, y: y, width: 42, height: 30), 11,
                              on ? accent : dim, .regular, .right, mono: true)
                    }
                    hit(r.intersection(clip)) { [unowned self] in
                        setDay(d)
                    }
                }
            }
        }
        if maxSide > 0 {
            let thumb = max(25, clip.height * clip.height / length)
            box(
                R(x: w - 5, y: clip.minY + (clip.height - thumb) * sideY / maxSide, width: 3, height: thumb), line,
                1.5)
        }
        box(R(x: 0, y: h - 91, width: w, height: 1), line)
        let symbol = "externaldrive.connected.to.line.below", title = sourceTitle, subtitle = status
        let available = online
        icon(symbol, R(x: 14, y: h - 82, width: 32, height: 36), 16, sub)
        label(title, R(x: 50, y: h - 85, width: w - 95, height: 26), 13, ink, .semibold)
        box(R(x: 51, y: h - 55, width: 6, height: 6), available ? accent : gold, 3)
        label(subtitle, R(x: 63, y: h - 62, width: w - 78, height: 20), 11, sub)
        button(
            R(x: w - 42, y: h - 79, width: 30, height: 30),
            (onMac || scanning == nil) ? "arrow.clockwise" : "stop.circle"
        ) { [unowned self] in refresh() }
        #if LUMA_PREVIEW
        button(R(x: 11, y: h - 36, width: 90, height: 28), "photo", "打开照片") { [unowned self] in source() }
        button(R(x: 104, y: h - 36, width: 100, height: 28), "network", "配对设备") { [unowned self] in pairPreview() }
        #else
        button(R(x: 11, y: h - 36, width: 90, height: 28), "folder", "换目录") { [unowned self] in source() }
        button(R(x: 104, y: h - 36, width: 100, height: 28), "network", "连接 NAS") { [unowned self] in connect() }
        #endif
        #endif
        box(R(x: w - 1, y: 0, width: 1, height: h), line)
    }
}

extension Browser {
    func drawPhoto(_ s: Shot) {
        let sharp = zoom ? pipe.get(s, .detail) : nil
        let normal = pipe.get(s, .view)
        let area = media.insetBy(dx: 14, dy: 12)
        if !zoom && inspectorMode == .people && peopleEditor?.draw(in: area) == true { return }
        if let inspection, inspection.preview?.layers.isEmpty == false, let im = inspection.rendition {
            withClip(media) {
                let scale = zoom ? 1 / (window?.backingScaleFactor ?? 2) : nil
                picture(im, area, false, scale, offset)
                inspection.draw(on: pictureFrame(im, area, false, scale, offset))
            }
            return
        }
        if let im = sharp ?? normal ?? pipe.get(s, .tile) {
            withClip(media) {
                let factor = 1 / (window?.backingScaleFactor ?? 2)
                let scale: CGFloat? = zoom
                    ? (sharp != nil ? factor : max(area.width / im.size.width, area.height / im.size.height) * 2) : nil
                picture(im, area, false, scale, offset)
                #if LUMA2
                if displayedFaces.indices.contains(index), displayedFaces[index].frame == s.frameVersion,
                   let rect = displayedFaces[index].outline(in: pictureFrame(im, area, false, scale, offset)) {
                    border(rect, .black.withAlphaComponent(0.66), 4, 4)
                    border(rect, accent, 4, 2)
                }
                #endif
            }
        }
        let q: Quality = zoom ? .detail : .view
        if (zoom && sharp == nil) || normal == nil && sharp == nil {
            let error = pipe.failed(s, q)
            #if LUMA2
            if !zoom && !error && pipe.hasCameraFrame(s) { return }
            if s.sharedDigests != nil && !online && pipe.get(s, .tile) != nil { return }
            #endif
        #if LUMA2
            let failure = s.sharedDigests != nil ? "原片暂不可用" : "读取失败 · 点此重试"
        #elseif LUMA_PREVIEW
            let failure = s.sharedDigests != nil ? "原片离线 · 暂无缓存" : "读取失败 · 点此重试"
        #else
            let failure = s.sharedDigests != nil && !online ? "原片离线 · 暂无缓存" : "读取失败 · 点此重试"
        #endif
            let message = error ? failure : zoom ? "读取原大照片…" : "读取预览…"
            let r = R(x: media.midX - 76, y: media.midY - 18, width: 152, height: 36)
            box(r, panelColor.withAlphaComponent(0.9), 10)
            label(message, r, 13, sub, .medium, .center)
            if error { hit(r) { [unowned self] in pipe.retry() } }
        }
    }
    func thumb(_ s: Shot, _ r: R, _ selected: Bool, _ large: Bool) {
        box(r, panelColor, 5)
        #if LUMA2
        let thumbnail = visibleThumbnail(s)
        #else
        let thumbnail = pipe.get(s, .view) ?? pipe.get(s, .tile)
        #endif
        if let im = thumbnail {
            withClip(r, 5) { picture(im, r, false) }
        } else {
            icon(pipe.failed(s, .tile) ? "icloud.slash" : "photo", r, 14, dim.withAlphaComponent(0.6))
        }
        if selected {
            border(r.insetBy(dx: -3, dy: -3), accent, 7, 2)
        } else if r.contains(hover) {
            border(r.insetBy(dx: -2, dy: -2), sub, 7)
        }
        if s.paired {
            let tag = R(x: r.minX + 5, y: r.minY + 5, width: 20, height: 17)
            box(tag, bg.withAlphaComponent(0.65), 4)
            icon("square.on.square", tag, 9, ink)
        }
        if !onMac && db.onDisk(s) {
            icon("checkmark.circle.fill", R(x: r.maxX - 24, y: r.minY + 3, width: 20, height: 20), 13, accent)
        }
        let stars = db.value(s)
        if stars > 0 {
            let tag = R(x: r.minX + 4, y: r.maxY - 20, width: CGFloat(stars * 12 + 6), height: 16)
            box(tag, bg.withAlphaComponent(0.8), 4)
            for j in 0..<stars {
                icon(
                    "star.fill", R(x: tag.minX + 3 + CGFloat(j) * 12, y: tag.minY, width: 12, height: 16), 9, gold)
            }
        }
    }
    func thumbnailFrame(_ i: Int) -> R {
        if grid {
            return R(x: sidebar + 12 + CGFloat(i % columns) * cell,
                     y: media.minY + 16 + CGFloat(i / columns) * gridStep - gridY,
                     width: cell - 12, height: gridStep - 34)
        }
        let start = max(16, round((width - CGFloat(list.count) * 112) * 0.5) + 5)
        return R(x: sidebar + start + CGFloat(i) * 112 - stripX, y: rail.minY + 8, width: 102, height: 76)
    }
    func drawFilm(_ visible: [Int]) {
        box(rail, bar)
        withClip(rail) {
            for i in visible {
                let r = thumbnailFrame(i)
                thumb(list[i], r, i == index, false)
                hit(r.insetBy(dx: -4, dy: -6).intersection(rail)) { [unowned self] in select(i) }
            }
        }
    }
    #if LUMA2
    private func drawCheck(_ shot: Shot, at position: Int, in rect: R) {
        let face = displayedFaces.indices.contains(position) ? displayedFaces[position] : nil
        let checked = face.map { faceSession?.checked.contains($0.id) == true } ?? checkedPhotos.contains(shot.cacheID)
        box(rect.insetBy(dx: 2, dy: 2), bg.withAlphaComponent(0.85), 6)
        icon(checked ? "checkmark.square.fill" : "square", rect, 16, checked ? accent : sub)
        hit(rect) { [unowned self] in
            if let face, let faceSession {
                faceSession.check(face, extending: NSEvent.modifierFlags.contains(.shift))
                return
            }
            if !checkedPhotos.insert(shot.cacheID).inserted { checkedPhotos.remove(shot.cacheID) }
        }
    }
    #endif

    func drawGrid(_ visible: [Int]) {
        withClip(media) {
            for i in visible {
                let s = list[i]
                let r = thumbnailFrame(i)
                thumb(s, r, index == i, true)
                label(
                    (searchEvidence[s.id] == nil ? "" : "候选 · ") + s.stem, R(x: r.minX + 1, y: r.maxY + 3, width: r.width - 3, height: 25), 11,
                    index == i ? accent : sub, .medium, .center)
                hit(r.insetBy(dx: -4, dy: -6).intersection(media)) { [unowned self] in
                    select(i)
                }
                #if LUMA2
                if displayedFaces.indices.contains(i), displayedFaces[i].id == faceSession?.detail?.cover.id {
                    let badge = R(x: r.maxX - 50, y: r.minY + 5, width: 44, height: 22)
                    box(badge, bg.withAlphaComponent(0.85), 6)
                    label("封面", badge, 11, accent, .medium, .center)
                }
                let check = R(x: r.minX + 4, y: r.minY + 4, width: 26, height: 26)
                if media.contains(check) { drawCheck(s, at: i, in: check) }
                #endif
            }
        }
    }
    func copyStatus(_ shot: Shot) -> String? {
        #if LUMA2
        if singlePhoto { return "单张 · 原片只读" }
        if mac.previousOnly.contains(shot.id) { return "本机副本 · 原片只读" }
        if !onMac && !unified && filter != .unchecked { return db.backupState[shot.id]?.title }
        #endif
        return (db.backupState[shot.id] ?? .unchecked).title
    }
    func drawControls(_ s: Shot, _ y: CGFloat) {
        let x = sidebar
        let w = sidebar + width
        let mid = sidebar + width / 2
        box(R(x: x, y: y, width: width, height: 56), panelColor)
        box(R(x: x, y: y, width: width, height: 1), line)
        let previous = R(x: mid - 126, y: y + 11, width: 34, height: 34)
        #if LUMA2
        let fileX = x + 24
        drawCheck(s, at: index, in: R(x: x + 5, y: y + 15, width: 26, height: 26))
        #else
        let fileX = x
        #endif
        let fileArea = R(x: fileX + 8, y: y, width: min(297, previous.minX - fileX - 12), height: 56)
        let len = fileArea.width - 12
        let warning = db.conflict(s) != nil ? "评分冲突 · " : s.unidentified == true ? "身份待确认 · " : ""
        let prefix = warning + (searchEvidence[s.id] == nil ? "" : "候选 · ")
        label(prefix + s.stem, R(x: fileX + 19, y: y + 6, width: len, height: 24), 14, ink, .semibold,
              lineBreak: prefix.isEmpty ? .byTruncatingMiddle : .byTruncatingTail)
        #if LUMA_PREVIEW
        label("原片只读 · " + s.format + " · " + s.date,
              R(x: fileX + 19, y: y + 29, width: len, height: 20), 11, gold, .medium)
        #else
        label(
            [copyStatus(s), s.format, s.date].compactMap { $0 }.joined(separator: " · ")
                + (onMac ? (mac.catalog == nil ? "   ·   导入状态未知" : db.catalogStars[s.id] == nil ? "   ·   本机" : "   ·   LrC") : ""),
            R(x: fileX + 19, y: y + 29, width: len, height: 20), 11, sub, .medium)
        #endif
        hit(fileArea) { [unowned self] in revealFile() }
        let stacked = width < 720
        let stars = RatingStars(center: NSPoint(x: mid, y: y + (stacked ? 19 : 28)),
                                height: stacked ? 34 : 38, value: db.value(s))
        stars.draw(hover: hover)
        stars.buttons { r, rating in hit(r) { [unowned self] in rate(rating) } }
        button(previous, "chevron.left") { [unowned self] in
            select(index - 1)
        }
        button(R(x: mid + 92, y: y + 11, width: 34, height: 34), "chevron.right") { [unowned self] in
            select(index + 1)
        }
        let compare: CGFloat = embedded || list.count < 2 || width < 660 ? 0 : width >= 790 ? 74 : 40
        if compare > 0 {
            button(R(x: w - 88 - compare, y: y + 12, width: compare - 6, height: 32),
                   "rectangle.split.2x1", compare > 40 ? "对比" : "") { [unowned self] in compareDetails() }
        }
        let position = stacked
            ? R(x: mid - 75, y: y + 36, width: 150, height: 16)
            : R(x: mid + 130, y: y + 10, width: width / 2 - 223 - compare, height: 36)
        label(number(index + 1) + " / " + number(list.count), position, 12, sub, .medium,
              stacked ? .center : .right, mono: true)
        button(
            R(x: w - 88, y: y + 12, width: 34, height: 32),
            zoom ? "minus.magnifyingglass" : "plus.magnifyingglass", "", zoom
        ) { [unowned self] in toggleZoom() }
        button(R(x: w - 48, y: y + 12, width: 34, height: 32), "film", "", strip && !grid) { [unowned self] in
            if grid {
                switchMode(false)
                strip = true
            } else {
                strip.toggle()
            }
        }
    }
    func drawFooter() {
        let x = sidebar
        let y = bounds.height - 32
        let w = bounds.width
        let width = w - x
        box(R(x: x, y: y, width: width, height: 32), panelColor)
        box(R(x: x, y: y, width: width, height: 1), line)
        #if LUMA2
        if readingSourceFolder {
            label(job, R(x: x + 18, y: y, width: width - 146, height: 32), 12, accent, .medium, mono: true)
            button(R(x: w - 118, y: y + 3, width: 108, height: 26), "stop.circle", "停止   Esc", true) {
                [unowned self] in refresh()
            }
            return
        }
        #endif
        let sourceJob = onMac ? (macLoading ? "正在更新本机照片和 LrC 星级…" : "") : job
        let task = batchStatus.isEmpty ? (sourceJob.isEmpty ? warmStatus : sourceJob) : batchStatus
        if !task.isEmpty {
            label(task, R(x: x + 18, y: y, width: width - 240, height: 32), 12, accent, .medium)
        } else {
            var ready = 0
            for j in 1...max(1, pipe.preload) {
                let i = index + j * direction
                if !list.indices.contains(i) || pipe.get(list[i], .view) == nil { break }
                ready += 1
            }
            if R(x: x + 8, y: y + 3, width: 128, height: 26).contains(hover) {
                box(R(x: x + 8, y: y + 3, width: 128, height: 26), over, 6)
            }
            icon("bolt.fill", R(x: x + 13, y: y, width: 21, height: 32), 10, accent)
            label(
                grid ? "预读设置" : zoom ? "原大 · 拖动查看" : "已预读 \(ready) 张", R(x: x + 36, y: y, width: 103, height: 32),
                11, sub, .medium)
            icon("chevron.up", R(x: x + 110, y: y, width: 18, height: 32), 9, dim)
            drawFooterHint(R(x: x + 147, y: y, width: width - 322, height: 32))
        }
        if task.isEmpty || (batchStatus.isEmpty && job.isEmpty) {
            hit(R(x: x + 7, y: y, width: task.isEmpty ? 130 : width - 220, height: 32)) { [unowned self] in
                preloadMenu()
            }
        }
        button(
            R(x: w - 169, y: y + 3, width: 123, height: 26), auto ? "checkmark.square.fill" : "square", "评分后前进",
            auto
        ) { [unowned self] in toggleAuto() }
        button(R(x: w - 41, y: y + 3, width: 31, height: 26), "questionmark.circle") { [unowned self] in help() }
    }
    func drawFooterHint(_ frame: R) {
        if setPicker != nil {
            label("G  网格    E  单张    1–5  评分    0  清除    ⌘ Z  撤销    Esc  返回", frame, 11, sub, .medium)
            return
        }
        #if LUMA2
        if !query.isEmpty {
            label(searchSummary, frame, 11, indexCoverage == nil ? sub : gold, .medium)
            return
        }
        if let currentSource { drawSourceFooter(currentSource, in: frame); return }
        if (unified || onMac) && sourceFolder != nil {
            let back = R(x: frame.maxX - 148, y: frame.minY + 3, width: 148, height: 26)
            label(indexCoverage ?? (folderPath.isEmpty ? "全部" : folderPath),
                  R(x: frame.minX, y: frame.minY, width: frame.width - 153, height: frame.height),
                  11, sub, .medium, lineBreak: .byTruncatingHead)
            button(back, "arrow.uturn.backward", "返回文件夹  ⌘1") { [unowned self] in returnToDates() }
            return
        }
        #endif
        label(onMac && mac.catalog == nil ? "LrC 导入状态未知 · 请检查目录后按 ⌘R 刷新" : "↑ ↓  或双指滑动切换      1–5  评分      · / 0  清除      ⌘ Z  撤销",
              frame, 11, dim, .medium)
    }
}
