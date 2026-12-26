import AppKit

extension Browser {
    func toggleInfo() {
        guard !grid else { return }
        openInspector(infoOpen ? nil : .info)
        prefs.set(infoOpen, forKey: "photoInfo")
    }

    func drawInspector(_ shot: Shot) {
        let area = inspectorBody
        let x = area.minX + 16
        let w = area.width - 32
        let fields = pipe.photoInfo
        let scene = shot.evidence == nil ? nil : SceneMarks(db, on: shot)
        let missing = fields == nil ? "…" : "—"
        func value(_ key: PhotoField) -> String { fields?[key] ?? missing }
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
        func wrapped(_ text: String, size: CGFloat = 12, color: NSColor = ink, trailing: CGFloat = 0) {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byCharWrapping
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: color, .paragraphStyle: style
            ]
            let string = text as NSString
            let height = string.boundingRect(with: NSSize(width: w - trailing, height: 10000),
                options: .usesLineFragmentOrigin, attributes: attrs).height
            var rect = row(ceil(height) + 4)
            rect.size.width -= trailing
            string.draw(in: rect, withAttributes: attrs)
        }
        func field(_ title: String, _ key: PhotoField) {
            let r = row(23)
            label(title, r, 12, sub)
            label(value(key), r, 13, ink, .medium, .right, mono: true)
        }
        box(area, panelColor)
        box(R(x: area.minX, y: area.minY, width: 1, height: area.height), line)
        let start = hits.count
        withClip(area) {
            wrapped(shot.main, size: 14)
            label(value(.dimensions) + "   ·   " + value(.size), row(20), 12, sub)
            if fields?.isEmpty == true {
                label(pipe.infoUnavailable ? "离线，暂无拍摄信息" : "无法读取拍摄信息", row(24), 12, gold)
            }
            let positions = copies(of: shot)
            for copy in positions {
                if let reason = reviewReason(copy) {
                    wrapped(copy.main + " · " + reason, color: gold)
                    if positions.count > 1 { wrapped(copy.folder, color: sub) }
                    if copy.frameVersion != nil {
                        button(row(28), "rectangle.split.2x1", "复核画面…") { [unowned self] in reviewPair(copy) }
                    }
                }
            }
            if let conflicts = db.conflict(shot) {
                section("评分冲突 · 请核对后重新打分")
                for (path, stars) in conflicts.sorted(by: { $0.key < $1.key }) {
                    wrapped((stars == 0 ? "未评分" : "\(stars) 星") + " · " + path, color: gold)
                }
            }
            section("拍摄参数 · EXIF")
            if shot.paired { wrapped("以 RAW 为准，缺失项由 JPG 补充", color: sub) }
            field("光圈", .aperture)
            field("快门", .shutter)
            field("实际焦距", .focalLength)
            field("ISO", .iso)
            field("35 mm 等效焦距", .equivalent)
            field("曝光补偿", .compensation)
            section("拍摄设备")
            wrapped("机型    " + value(.camera), size: 13)
            wrapped("镜头    " + value(.lens), color: sub)
            field("拍摄时间", .captured)
            button(row(30), moreInfo ? "chevron.down" : "chevron.right", "更多拍摄信息") {
                [unowned self] in moreInfo.toggle()
            }
            if moreInfo {
                field("曝光模式", .program)
                field("测光模式", .metering)
                field("白平衡", .whiteBalance)
                field("闪光灯", .flash)
            }
            if shot.needsIdentity {
                button(row(30), "tag", "查看照片身份与机位、背景标签") { [unowned self] in withIdentified([shot]) }
            }
            if let scene {
                for field in scene.otherFields.sorted() { wrapped(PhotoCollection.title(field), color: accent) }
                section("整张照片 · 机位与背景")
                wrapped("同一照片身份共用标签，按设置同步。", color: sub)
                label("相机俯仰", row(24), 12, ink, .medium)
                if scene.pitchConflict {
                    button(row(30), "exclamationmark.triangle", "机位冲突 · 核对标签…") { [unowned self] in showCollections() }
                } else {
                    let selected = scene.selectedPitches
                    if selected.count > 1 {
                        wrapped(selected.map(\.rawValue).joined(separator: "、") + " 同时存在，请重新选择。", color: gold)
                    }
                    let angles = row(32)
                    let choices: [CameraGeometry.Pitch?] = SceneMarks.pitches + [nil]
                    for (index, pitch) in choices.enumerated() {
                        let rect = R(x: x + CGFloat(index)*w/4, y: angles.minY, width: w/4, height: angles.height)
                        sceneOption(rect, pitch?.rawValue ?? "未知", selected: selected.count <= 1 && pitch == scene.pitch) {
                            [unowned self] in chooseScene(.pitch(pitch), on: shot)
                        }
                    }
                }
                let backgrounds = scene.backgrounds
                let heading = row(28)
                let note = scene.backgroundConflict ? "待核对" : backgrounds.isEmpty ? "未知" : "多选"
                label("背景元素 · " + note, heading, 12, ink, .medium)
                if !backgrounds.isEmpty && !scene.backgroundConflict {
                    button(R(x: heading.maxX - 64, y: heading.minY, width: 64, height: 28), "xmark", "清空") {
                        [unowned self] in chooseScene(.clearBackgrounds, on: shot)
                    }
                }
                let presets = ["枫叶", "月亮", "花朵"]
                let options = row(32)
                for (index, name) in presets.enumerated() {
                    let rect = R(x: x + CGFloat(index)*w/4, y: options.minY, width: w/4, height: options.height)
                    let included = backgrounds.contains(name)
                    sceneOption(rect, name, selected: included) { [unowned self] in
                        chooseScene(.background(name, !included), on: shot)
                    }
                }
                let add = R(x: x + 3*w/4, y: options.minY, width: w/4, height: options.height)
                sceneOption(add, "添加…", selected: false) { [unowned self] in addBackground(to: shot) }
                for name in backgrounds.subtracting(presets).sorted() {
                    let top = y
                    y += 6
                    wrapped(name, color: accent, trailing: 32)
                    button(R(x: x + w - 28, y: top, width: 28, height: 28), "xmark.circle") { [unowned self] in
                        chooseScene(.background(name, false), on: shot)
                    }
                    y = max(top + 28, y)
                }
                if scene.backgroundConflict {
                    button(row(30), "exclamationmark.triangle", "背景冲突 · 核对标签…") { [unowned self] in showCollections() }
                }
            }
            section("摄影分析 · 本机实验")
            if shot.frameVersion == nil && !shot.needsIdentity {
                wrapped("请先核验照片组及配对文件。", color: sub)
            } else if aiExclusion(shot.folder) != nil {
                wrapped("此文件夹已排除 AI 分析。", color: sub)
            } else {
                let action = inspection == nil ? "查看或分析画面与人物姿势" : inspection?.study == nil ? "正在分析 · 取消" : "收起分析并关闭图层"
                button(row(30), inspection == nil ? "camera.metering.matrix" : "xmark", action) {
                    [unowned self] in
                    withIdentified([shot]) { [weak self] photos in
                        if self?.infoOpen == true { self?.togglePhotography(photos[0]) }
                    }
                }
                if let inspection, let study = inspection.study {
                    let controls = row(30)
                    for (i, layer) in PhotographyPreview.Layer.allCases.enumerated() {
                        let r = R(x: x + CGFloat(i)*w/3, y: controls.minY, width: w/3, height: 30)
                        let on = inspection.preview?.layers.contains(layer) == true
                        button(r, on ? "checkmark.square" : "square", layer.rawValue, on) {
                            [unowned self, weak inspection] in
                            inspection?.toggle(layer, in: self)
                        }
                    }
                    if let note = inspection.layerSummary { wrapped(note, color: gold) }
                    for detail in study.details { wrapped(detail) }
                }
            }
            if shot.evidence != nil {
                section("照片身份")
                button(row(28), "clock.arrow.circlepath", "关联依据与历史…") { [unowned self] in showEvidence(shot) }
                if (try? editSources()[db.identity(shot)]) != nil {
                    wrapped("成片 · 已关联原片", color: sub)
                    if let original = editSource(shot) { wrapped(original.path(original.main)) }
                    button(row(28), "arrow.uturn.backward", "在全部照片中打开原片") { [unowned self] in
                        guard let original = editSource(shot) else { toast("当前图库中找不到原片"); return }
                        showUnifiedLibrary()
                        rebuild(original.id)
                    }
                    button(row(28), "link.badge.minus", "解除成片关联") { [unowned self] in
                        saveCorrection("已解除关联，评分保留") { try unlinkEdit(shot) }
                    }
                } else if let original = editOriginal {
                    wrapped("已选原片 · " + original.path(original.main), color: sub)
                    if db.identity(shot) != db.identity(original) {
                        button(row(28), "link", "关联为这张原片的成片") { [unowned self] in
                            saveCorrection("成片已关联 · 两张照片独立评分") {
                                try linkEdit(shot, to: original)
                                editOriginal = nil
                            }
                        }
                    }
                    button(row(28), "xmark", "取消选择原片") { [unowned self] in editOriginal = nil; needsDisplay = true }
                } else {
                    button(row(28), "pin", "选作原片，再去选择成片") { [unowned self] in
                        editOriginal = shot
                        toast("请在成片的照片信息栏完成关联")
                    }
                }
            }
            section("文件位置 · \(positions.count) 份")
            if positions.count > 1 {
                let extra = duplicateCount(for: shot)
                wrapped(extra > 0 ? "同卷主照片完全重复 · \(extra) 份" : "跨卷副本 · 不计为重复", color: sub)
            }
            for shot in positions {
                #if LUMA2
                let storage = hasNAS ? "NAS" : "所选文件夹"
                let volume = db.present.contains(shot.id) ? "Mac" : online ? storage : storage + "（离线）"
                #else
                let volume = db.present.contains(shot.id) ? "Mac" : online ? "照片来源" : "照片来源（离线）"
                #endif
                wrapped([volume, copyStatus(shot)].compactMap { $0 }.joined(separator: " · "), color: accent)
                if positions.count > 1 {
                    button(row(28), "arrow.triangle.branch", "拆分此位置…") { [unowned self] in
                        let description = "此位置单独在本机评分，首次拆分为未评分。原身份及其评分保留，文件不变。"
                        guard confirm("拆分这份副本？", shot.path(shot.main) + "\n" + description, "拆分") else { return }
                        saveCorrection("已拆分副本") { try splitCopy(shot) }
                    }
                } else if shot.evidence != nil && db.identities.corrections.sharedDigest(shot) == nil {
                    wrapped("已拆分 · 此评分仅留本机", color: gold)
                    button(row(28), "arrow.uturn.backward", "撤销拆分…") { [unowned self] in
                        guard confirm("恢复原照片身份？", "重新使用原身份的评分。独立评分历史保留，再次拆分时恢复。", "撤销拆分")
                        else { return }
                        saveCorrection("已撤销拆分") { try undoSplit(shot) }
                    }
                }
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
                if let rule = aiExclusion(shot.folder) { wrapped("AI 已排除 · " + rule, color: gold) }
                let rule = exclusion(shot.folder)
                if let rule { wrapped("已排除 · " + rule, color: gold) }
                button(row(30), rule == nil ? "folder.badge.minus" : "folder.badge.plus",
                       rule == nil ? "排除此文件夹" : "取消排除") { [unowned self] in
                    setExcluded(rule ?? shot.folder, rule == nil)
                }
            }
            for path in recycledLocations(of: shot) { wrapped("已回收 · " + path, color: sub) }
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
