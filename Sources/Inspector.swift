import AppKit

extension Browser {
    func toggleInfo() {
        guard !grid else { return }
        stopSlide()
        infoOpen.toggle()
        prefs.set(infoOpen, forKey: "photoInfo")
        needsDisplay = true
    }

    var inspector: R {
        R(x: media.maxX, y: media.minY, width: 280, height: media.height)
    }

    func drawInspector(_ shot: Shot) {
        let area = inspector
        let x = area.minX + 16
        let w = area.width - 32
        let fields = pipe.photoInfo
        let missing = fields == nil ? "…" : "—"
        func value(_ key: String) -> String { fields?[key] ?? missing }
        var y = area.minY + 12 - infoScroll
        func row(_ height: CGFloat) -> R {
            defer { y += height }
            return R(x: x, y: y, width: w, height: height)
        }
        func section(_ title: String) {
            y += 10
            box(row(1), line)
            label(title, row(32), 12, accent, .semibold)
        }
        func wrapped(_ text: String, size: CGFloat = 12, color: NSColor = ink) {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byCharWrapping
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: color, .paragraphStyle: style
            ]
            let string = text as NSString
            let height = string.boundingRect(with: NSSize(width: w, height: 10000),
                options: .usesLineFragmentOrigin, attributes: attrs).height
            string.draw(in: row(ceil(height) + 4), withAttributes: attrs)
        }
        func field(_ title: String, _ text: String? = nil) {
            let r = row(23)
            label(title, r, 12, sub)
            label(text ?? value(title), r, 13, ink, .medium, .right, mono: true)
        }
        box(area, panelColor)
        box(R(x: area.minX, y: area.minY, width: 1, height: area.height), line)
        let start = hits.count
        withClip(area) {
            let title = row(30)
            label("照片信息", title, 15, ink, .semibold)
            button(R(x: title.maxX - 28, y: title.minY, width: 28, height: 28), "xmark") {
                [unowned self] in toggleInfo()
            }
            y += 6
            wrapped(shot.main, size: 14)
            label(value("尺寸") + "   ·   " + value("大小"), row(20), 12, sub)
            if fields?.isEmpty == true {
                label(onMac || !online ? "离线，暂无拍摄信息" : "无法读取拍摄信息", row(24), 12, gold)
            }
            section("拍摄参数")
            let equivalent = fields?["等效"].map { "（等效 " + $0 + "）" } ?? ""
            field("焦距", value("焦距") + equivalent)
            for name in ["光圈", "快门", "ISO", "曝光补偿"] { field(name) }
            section("拍摄设备")
            wrapped("机型    " + value("机型"), size: 13)
            wrapped("镜头    " + value("镜头"), color: sub)
            field("拍摄时间")
            button(row(30), moreInfo ? "chevron.down" : "chevron.right", "更多拍摄信息") {
                [unowned self] in moreInfo.toggle()
            }
            if moreInfo {
                for name in ["曝光模式", "测光模式", "白平衡", "闪光灯"] { field(name) }
            }
            section("文件位置")
            for name in shot.files where !["acr", "xmp"].contains(ext(name)) {
                let path = shot.path(name)
                wrapped(path, color: sub)
                let actions = row(28)
                button(R(x: x, y: actions.minY, width: 115, height: 28), "doc.on.doc", "复制路径") {
                    [unowned self] in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                    toast("已复制路径")
                }
                button(R(x: x + 120, y: actions.minY, width: 128, height: 28), "folder", "在访达显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([file(path)])
                }
                y += 8
            }
            let rule = exclusion(shot.folder)
            if let rule { wrapped("已排除 · " + rule, color: gold) }
            button(row(30), rule == nil ? "folder.badge.minus" : "folder.badge.plus",
                   rule == nil ? "排除此文件夹" : "取消排除") { [unowned self] in
                setExcluded(rule ?? shot.folder, rule == nil)
            }
        }
        for i in start..<hits.count { hits[i].0 = hits[i].0.intersection(area) }
        infoLimit = max(0, y + infoScroll + 16 - area.maxY)
        if infoScroll > infoLimit { infoScroll = infoLimit; DispatchQueue.main.async { self.needsDisplay = true } }
        if infoLimit > 0 {
            let height = area.height * area.height / (area.height + infoLimit)
            box(R(x: area.maxX - 5, y: area.minY + (area.height - height) * infoScroll / infoLimit,
                  width: 3, height: height), dim, 1.5)
        }
    }
}
