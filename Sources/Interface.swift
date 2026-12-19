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
    _ align: NSTextAlignment = .left, mono: Bool = false
) {
    guard r.width > 0 else { return }
    let f =
        mono
        ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        : NSFont.systemFont(ofSize: size, weight: weight)
    let p = NSMutableParagraphStyle()
    p.alignment = align
    p.lineBreakMode = .byTruncatingTail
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

extension Browser {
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
        let w = bounds.width
        let h = bounds.height
        let x = sidebar
        let railHeight: CGFloat = strip && !grid ? 104 : 0
        let bottom = h - 32 - railHeight - 56
        media = R(x: x, y: 58, width: width - (showInfo && current != nil ? Self.inspectorWidth : 0), height: bottom - 58)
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
        pipe.update(list, index, direction, visible, zoom, grid, info: showInfo)
        if let s = current {
            if grid { drawGrid(visible) } else { drawPhoto(s) }
            if !grid && strip { drawFilm(visible) }
            drawControls(s, bottom)
            if showInfo { drawInspector(s) }
        } else {
            let y = media.midY
            icon("photo.on.rectangle.angled", R(x: x, y: y - 58, width: width, height: 42), 32, dim)
            label(
                (onMac ? macLoading : scanning != nil)
                    ? "正在读取照片目录" : onMac && mac.catalog == nil && filter.requiresCatalog ? "LrC 导入状态未知" : scopePhotos.isEmpty ? "没有可用的照片" : "当前范围没有符合条件的照片",
                R(x: x, y: y, width: width, height: 30), 17, ink, .medium, .center)
            label(
                onMac ? (mac.warnings.first ?? "已拷到 Mac") : (job.isEmpty ? status : job),
                R(x: x + 40, y: y + 31, width: width - 80, height: 24), 12, sub,
                .regular, .center)
            if onMac ? !macLoading : scanning == nil {
                button(
                    R(x: x + width / 2 - 65, y: y + 76, width: 130, height: 32), "arrow.counterclockwise",
                    scopePhotos.isEmpty ? (onMac ? "刷新本机" : "选择文件夹") : "显示全部照片", true
                ) { [unowned self] in
                    if scopePhotos.isEmpty { if onMac { loadMac() } else { source() } } else { setDay(nil) }
                }
            }
        }
        box(R(x: 0, y: 0, width: w, height: 58), bar)
        if side { drawSidebar() }
        drawTop()
        drawFooter()
        if !notice.isEmpty {
            let toast = R(x: x + width / 2 - 156, y: media.maxY - 56, width: 312, height: 36)
            box(toast, over.withAlphaComponent(0.97), 10)
            label(notice, toast, 13, ink, .medium, .center)
        }
    }
    func drawTop() {
        let w = bounds.width
        let left = side ? sidebar + 12 : 84
        button(R(x: left, y: 13, width: 34, height: 32), "sidebar.left") { [unowned self] in
            side.toggle()
            reveal()
        }
        box(R(x: left + 45, y: 12, width: 77, height: 34), bg, 9)
        for i in 0...1 {
            let r = R(x: left + 48 + CGFloat(i * 36), y: 15, width: 35, height: 28)
            let on = (i == 0) == grid
            if on || r.contains(hover) { box(r, on ? NSColor(rgb: 0x383c42) : over, 6) }
            icon(i == 0 ? "square.grid.2x2" : "rectangle", r, 13, on ? ink : dim, .semibold)
            hit(r) { [unowned self] in switchMode(i == 0) }
        }
        let title = day.map { year($0) + " 年 " + displayDate($0) } ?? (onMac ? "本机照片" : "照片来源")
        if !grid {
            button(R(x: w - 345, y: 13, width: 34, height: 32), "info.circle", "", infoOpen) {
                [unowned self] in toggleInfo()
            }
        }
        let space = w - left - 495
        label(
            query.isEmpty ? title : "“" + query + "”", R(x: left + 142, y: 5, width: space, height: 26), 14, ink,
            .semibold)
        label(
            number(list.count) + (onMac ? " 组 · Mac" : " 组"), R(x: left + 142, y: 29, width: space, height: 18),
            11, dim, .medium)
        button(
            R(x: w - 305, y: 13, width: 34, height: 32), query.isEmpty ? "magnifyingglass" : "xmark.circle.fill",
            "", !query.isEmpty
        ) { [unowned self] in
            if query.isEmpty {
                search()
            } else {
                query = ""
                rebuild(current?.id)
            }
        }
        button(
            R(x: w - 265, y: 13, width: 123, height: 32), "line.3.horizontal.decrease.circle",
            filter == .all ? "全部星级" : filter.title, filter != .all
        ) { [unowned self] in filterMenu() }
        icon("chevron.down", R(x: w - 162, y: 13, width: 17, height: 32), 9, dim)
        let send = R(x: w - 134, y: 13, width: 116, height: 32)
        box(send, send.contains(hover) ? NSColor(rgb: 0xa8f4df) : accent, 8)
        icon(
            copying == nil ? (onMac ? "square.and.arrow.up" : "square.and.arrow.down") : "stop.fill",
            R(x: w - 130, y: 13, width: 29, height: 32),
            13, bg, .semibold)
        label(
            copying == nil ? (onMac ? "同步到 NAS…" : "拷到 Mac…") : "停止传输", R(x: w - 99, y: 13, width: 81, height: 32),
            13, bg, .semibold)
        hit(send) { [unowned self] in
            if let c = copying {
                c.stop()
                toast("当前组完成后停止")
            } else {
                exportDialog()
            }
        }
        box(R(x: 0, y: 57, width: w, height: 1), line)
    }
    func drawSidebar() {
        let w = sidebar
        let h = bounds.height
        box(R(x: 0, y: 0, width: w, height: h), panelColor)
        icon("camera.aperture", R(x: 82, y: 0, width: 32, height: 58), 19, accent)
        label("Luma", R(x: 117, y: 0, width: 85, height: 58), 19, ink, .bold)
        box(R(x: 0, y: 57, width: w, height: 1), line)
        label("照片来源", R(x: 20, y: 65, width: 110, height: 25), 11, dim, .semibold)
        let sources = [
            ("照片来源", "externaldrive.connected.to.line.below", library.count),
            ("已拷到 Mac", "desktopcomputer", countCopied),
        ]
        func row(
            _ index: Int, _ text: String, _ symbol: String, _ count: Int?, _ on: Bool, action: @escaping () -> Void
        ) {
            let r = R(x: 10, y: 93 + CGFloat(index) * 33, width: w - 20, height: 31)
            if on || r.contains(hover) { box(r, on ? active : over, 7) }
            icon(symbol, R(x: 16, y: r.minY, width: 30, height: 31), 13, on ? accent : sub)
            label(text, R(x: 49, y: r.minY, width: 100, height: 31), 13, on ? accent : ink, .medium)
            label(
                count.map(number) ?? "—", R(x: 140, y: r.minY, width: w - 162, height: 31), 11, on ? accent : dim, .medium,
                .right, mono: true)
            hit(r, action)
        }
        for (i, source) in sources.enumerated() {
            row(i, source.0, source.1, source.2, onMac == (i == 1)) { [unowned self] in switchLibrary(i == 1) }
        }
        var groups: [(Filter, String, Int)] = [
            (.unrated, "circle.dashed", (onMac ? macEligibleCount : eligibleCount) - scopeRated), (.rated, "star", scopeRated),
        ]
        if onMac {
            groups.append((.catalogued, "photo.stack", mac.catalogIDs.count))
            groups.append((.lrZero, "star.slash", lrZeroCount))
            groups.append((.unmanaged, "folder", mac.photos.count - mac.catalogIDs.count))
        }
        for (i, item) in groups.enumerated() {
            let count = item.0.requiresCatalog && mac.catalog == nil ? nil : item.2
            row(i + 2, item.0.title, item.1, count, day == nil && filter == item.0) { [unowned self] in
                day = nil
                prefs.removeObject(forKey: dayKey)
                query = ""
                filter = item.0
                rebuild()
            }
        }
        let start = CGFloat(2 + groups.count) * 33 + 104
        box(R(x: 18, y: start, width: w - 36, height: 1), line)
        label(onMac ? "本机拍摄日期" : "来源拍摄日期", R(x: 20, y: start + 7, width: 160, height: 24), 11, dim, .semibold)
        let clip = R(x: 0, y: start + 35, width: w, height: h - start - 35 - 98)
        let dates = scopeDates
        let years = Set(dates.map(year)).sorted(by: >)
        let length = CGFloat(years.count) * 32 + CGFloat(dates.filter { !folded.contains(year($0)) }.count) * 31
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
                for d in dates where year(d) == yr {
                    let r = R(x: 10, y: y, width: w - 20, height: 30)
                    defer { y += 31 }
                    if !clip.intersects(r) { continue }
                    folderRows.append((r.intersection(clip), d))
                    if markedDates.contains(d) {
                        icon("minus.circle", R(x: 15, y: y, width: 20, height: 30), 12, gold)
                    }
                    let on = day == d
                    if on || r.contains(hover) { box(r, on ? active : over, 6) }
                    label(
                        displayDate(d), R(x: 40, y: y, width: 100, height: 30), 13, on ? accent : sub,
                        on ? .semibold : .regular)
                    label(
                        number(scopeDays[d]?.count ?? 0), R(x: 131, y: y, width: w - 153, height: 30), 11,
                        on ? accent : dim, .regular, .right, mono: true)
                    hit(r.intersection(clip)) { [unowned self] in setDay(d) }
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
        icon("externaldrive.connected.to.line.below", R(x: 14, y: h - 82, width: 32, height: 36), 16, sub)
        label(
            sourceTitle,
            R(x: 50, y: h - 85, width: w - 95, height: 26), 13, ink, .semibold)
        box(R(x: 51, y: h - 55, width: 6, height: 6), online ? accent : gold, 3)
        label(status, R(x: 63, y: h - 62, width: w - 78, height: 20), 11, sub)
        button(
            R(x: w - 42, y: h - 79, width: 30, height: 30),
            (onMac || scanning == nil) ? "arrow.clockwise" : "stop.circle"
        ) { [unowned self] in refresh() }
        button(R(x: 11, y: h - 36, width: 90, height: 28), "folder", "换目录") { [unowned self] in source() }
        button(R(x: 104, y: h - 36, width: 100, height: 28), "network", "连接 NAS") { [unowned self] in connect() }
        box(R(x: w - 1, y: 0, width: 1, height: h), line)
    }
}

extension Browser {
    func drawPhoto(_ s: Shot) {
        let sharp = zoom ? pipe.get(s, .detail) : nil
        let normal = pipe.get(s, .view)
        let area = media.insetBy(dx: 14, dy: 12)
        if let im = sharp ?? normal ?? pipe.get(s, .tile) {
            withClip(media) {
                let factor = 1 / (window?.backingScaleFactor ?? 2)
                picture(
                    im, area, false,
                    zoom
                        ? (sharp != nil
                            ? factor : max(area.width / im.size.width, area.height / im.size.height) * 2) : nil,
                    offset)
            }
        }
        let q: Quality = zoom ? .detail : .view
        if (zoom && sharp == nil) || normal == nil && sharp == nil {
            let error = pipe.failed(s, q)
            let message = error ? "读取失败 · 点此重试" : zoom ? "读取原大照片…" : "读取预览…"
            let r = R(x: media.midX - 76, y: media.midY - 18, width: 152, height: 36)
            box(r, panelColor.withAlphaComponent(0.9), 10)
            label(message, r, 13, sub, .medium, .center)
            if error { hit(r) { [unowned self] in pipe.retry() } }
        }
    }
    func thumb(_ s: Shot, _ r: R, _ selected: Bool, _ large: Bool) {
        box(r, panelColor, 5)
        if let im = pipe.get(s, .view) ?? pipe.get(s, .tile) {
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
    func drawFilm(_ visible: [Int]) {
        box(rail, bar)
        withClip(rail) {
            for i in visible {
                let r = R(x: sidebar + 16 + CGFloat(i) * 112 - stripX, y: rail.minY + 13, width: 102, height: 76)
                thumb(list[i], r, i == index, false)
                hit(r.insetBy(dx: -4, dy: -6).intersection(rail)) { [unowned self] in select(i) }
            }
        }
    }
    func drawGrid(_ visible: [Int]) {
        withClip(media) {
            for i in visible {
                let s = list[i]
                let r = R(
                    x: sidebar + 18 + CGFloat(i % columns) * cell,
                    y: media.minY + 16 + CGFloat(i / columns) * gridStep - gridY, width: cell - 12,
                    height: gridStep - 34)
                thumb(s, r, index == i, true)
                label(
                    s.stem, R(x: r.minX + 1, y: r.maxY + 3, width: r.width - 3, height: 25), 11,
                    index == i ? accent : sub, .medium, .center)
                hit(r.insetBy(dx: -4, dy: -6).intersection(media)) { [unowned self] in
                    index = i
                    direction = 1
                    stripX = min(stripMax, max(0, CGFloat(i) * 112 + 68 - width * 0.5))
                    prefs.set(s.id, forKey: lastKey)
                }
            }
        }
        if gridMax > 0 {
            let h = max(28, media.height * media.height / (media.height + gridMax))
            box(
                R(x: media.maxX - 7, y: media.minY + (media.height - h) * gridY / gridMax, width: 4, height: h),
                dim.withAlphaComponent(0.5), 2)
        }
    }
    func drawControls(_ s: Shot, _ y: CGFloat) {
        let x = sidebar
        let w = bounds.width
        let mid = sidebar + width / 2
        box(R(x: x, y: y, width: width, height: 56), panelColor)
        box(R(x: x, y: y, width: width, height: 1), line)
        let len = min(285, width / 2 - 144)
        label(s.stem, R(x: x + 19, y: y + 6, width: len, height: 24), 14, ink, .semibold)
        label(
            s.format + "   ·   " + s.date
                + (onMac ? (mac.catalog == nil ? "   ·   导入状态未知" : db.catalogStars[s.id] == nil ? "   ·   本机" : "   ·   LrC") : ""),
            R(x: x + 19, y: y + 29, width: len, height: 20), 11, sub, .medium)
        hit(R(x: x, y: y, width: len + 20, height: 56)) { [unowned self] in revealFile() }
        let rating = db.value(s)
        for i in 1...5 {
            let r = R(x: mid + CGFloat(i - 3) * 30 - 15, y: y + 9, width: 30, height: 38)
            let on = rating >= i
            icon(on ? "star.fill" : "star", r, 18, r.contains(hover) ? ink : on ? gold : dim, .regular)
            hit(r) { [unowned self] in rate(rating == i ? 0 : i) }
        }
        button(R(x: mid - 126, y: y + 11, width: 34, height: 34), "chevron.left") { [unowned self] in
            select(index - 1)
        }
        button(R(x: mid + 92, y: y + 11, width: 34, height: 34), "chevron.right") { [unowned self] in
            select(index + 1)
        }
        label(
            number(index + 1) + " / " + number(list.count), R(x: w - 225, y: y + 10, width: 122, height: 36), 12,
            sub, .medium, .right, mono: true)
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
        box(R(x: x, y: y, width: width, height: 32), panelColor)
        box(R(x: x, y: y, width: width, height: 1), line)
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
            label(
                onMac && mac.catalog == nil ? "LrC 导入状态未知 · 请检查目录后按 ⌘R 刷新" : "↑ ↓  或双指滑动切换      1–5  评分      · / 0  清除      ⌘ Z  撤销",
                R(x: x + 147, y: y, width: width - 343, height: 32), 11, dim, .medium)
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
}
