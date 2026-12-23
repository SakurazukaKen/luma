import AppKit

// One explicit inspection per picture. Invalidate on navigation, closing
// the inspector, policy changes or edits to the annotated people.
final class PhotographyInspection {
    private let shot: Shot
    private let policy: AnalysisAccess
    private let generation: UUID
    private(set) var preview: PhotographyPreview?
    private(set) var study: PhotographicStudy?
    private(set) var rendition: NSImage?

    init(browser: Browser, shot: Shot) throws {
        self.shot = shot
        generation = browser.analysisGeneration
        policy = try browser.currentAnalysisAccess()
        guard policy.allows(shot) else { throw fault("当前副本已排除或删除") }
    }

    func current(in browser: Browser) -> Bool {
        browser.inspection === self && browser.showInfo && browser.current?.cacheID == shot.cacheID &&
        generation == browser.analysisGeneration && !browser.clearingAnalysis &&
        browser.sharedSync == nil && !browser.transfers.busy && browser.aiExclusion(shot.folder) == nil
    }

    func load(in browser: Browser) {
        let directory = browser.db.directory
        DispatchQueue.global(qos: .userInitiated).async { [self, weak browser] in
            let result = Result {
                try SemanticIndex(directory: directory).photographyPreview(on: shot, access: policy) {
                    try DispatchQueue.main.sync {
                        guard let browser, current(in: browser) else { return false }
                        return try browser.currentAnalysisAccess() == policy
                    }
                }
            }
            DispatchQueue.main.async { [self, weak browser] in
                guard let browser, browser.inspection === self else { return }
                defer { browser.needsDisplay = true }
                do {
                    try show(result.get(), in: browser)
                } catch {
                    browser.inspection = nil
                    browser.toast(error.localizedDescription)
                }
            }
        }
    }

    func show(_ verified: PhotographyPreview, in browser: Browser) throws {
        guard current(in: browser), try browser.currentAnalysisAccess() == policy,
              let value = try browser.db.photography(on: shot, verified: verified.frame)
        else { throw fault("分析授权或画面已变化") }
        let people = try browser.db.people(on: shot)
        study = value
        preview = verified
        preview?.layers = []
        rendition = NSImage(cgImage: verified.image, size: .zero)
        recheck(browser, people: people, stamps: verified.stamps)
    }

    func toggle(_ layer: PhotographyPreview.Layer, in browser: Browser) {
        guard browser.inspection === self else { return }
        defer { browser.needsDisplay = true }
        guard current(in: browser), (try? browser.currentAnalysisAccess()) == policy else {
            browser.inspection = nil
            return
        }
        if preview?.layers.remove(layer) == nil { preview?.layers.insert(layer) }
    }

    var layerSummary: String? {
        guard let layers = preview?.layers, !layers.isEmpty, let study else { return nil }
        var notes = ["已校正方向的分析画面"]
        if layers.contains(.thirds) { notes.append("白色三分线") }
        if layers.contains(.regions) {
            notes.append(study.subjects.isEmpty ? "暂无主体人工框" : "青色主体人工框")
        }
        if layers.contains(.directions) {
            notes.append(study.light.camera.lines.isEmpty ? "未找到候选竖边" : "金线为候选竖边")
            if !study.subjects.isEmpty { notes.append("序号标示相对方位") }
        }
        return notes.joined(separator: " · ")
    }

    private func recheck(_ browser: Browser, people: [PeopleEdit], stamps: [FileStamp]) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self, weak browser] in
            guard let self else { return }
            let valid = (try? policy.stamps(shot)) == stamps
            DispatchQueue.main.async { [self, weak browser] in
                guard let browser, browser.inspection === self else { return }
                guard valid, self.current(in: browser), (try? browser.currentAnalysisAccess()) == self.policy,
                      (try? browser.db.people(on: self.shot)) == people else {
                    browser.inspection = nil
                    browser.needsDisplay = true
                    return
                }
                self.recheck(browser, people: people, stamps: stamps)
            }
        }
    }

    func draw(on rect: R) {
        guard let preview, let study else { return }
        func point(_ p: CGPoint) -> CGPoint {
            CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height)
        }
        func segment(_ a: CGPoint, _ b: CGPoint, _ color: NSColor) {
            let path = NSBezierPath()
            path.move(to: point(a))
            path.line(to: point(b))
            for (width, ink) in [(3.0, NSColor.black.withAlphaComponent(0.5)), (1.0, color)] {
                ink.setStroke()
                path.lineWidth = width
                path.stroke()
            }
        }
        if preview.layers.contains(.thirds) {
            for t in [1.0/3, 2.0/3] {
                segment(CGPoint(x: t, y: 0), CGPoint(x: t, y: 1), .white)
                segment(CGPoint(x: 0, y: t), CGPoint(x: 1, y: t), .white)
            }
        }
        let directions = preview.layers.contains(.directions)
        if directions {
            for edge in study.light.camera.lines { segment(edge.top, edge.bottom, gold) }
        }
        for (index, person) in study.subjects.enumerated() {
            let r = person.region
            let region = R(origin: point(r.origin), size: CGSize(width: r.width*rect.width, height: r.height*rect.height))
            if preview.layers.contains(.regions) {
                box(region, accent.withAlphaComponent(0.12))
                border(region, accent, 2, 2)
            }
            guard directions || preview.layers.contains(.regions) else { continue }
            let badge = R(x: min(region.minX, rect.maxX - 135), y: region.minY, width: directions ? 135 : 30, height: 22)
            box(badge, bg.withAlphaComponent(0.85), 4)
            let detail = person.viewpoint.map { $0 + " · 低可信" } ?? "方位未知"
            label("\(index+1)" + (directions ? "   " + detail : ""), badge, 11, directions ? gold : accent, .medium, .center)
        }
    }
}

extension Browser {
    func togglePhotography(_ shot: Shot) {
        stopSlide()
        defer { needsDisplay = true }
        if inspection != nil { inspection = nil; return }
        do {
            inspection = try PhotographyInspection(browser: self, shot: shot)
            inspection?.load(in: self)
        } catch { toast(error.localizedDescription) }
    }
}

extension PhotographicStudy {
    var details: [String] {
        func percent(_ value: Double) -> String { String(format: "%.0f%%", value * 100) }
        let orientation = visual.width == visual.height ? "方幅" : visual.width > visual.height ? "横幅" : "竖幅"
        let camera = light.camera
        let angle = camera.rollDegrees.map { String(format: "%+.1f°（顺时针为正）", $0) }
        var rows = [
            "实测 · \(visual.source.rawValue) · \(orientation) \(visual.width) × \(visual.height)",
            "画面 \(visual.digest.prefix(10)) · \(visual.preprocessing)",
            "像素统计 · \(light.model)",
            "亮度 \(percent(light.brightness)) · 反差 \(percent(light.contrast)) · \(light.lightBias)",
            "\(light.color) · 饱和度 \(percent(light.saturation))",
        ]
        if subjects.isEmpty {
            rows.append("先在「人物与模特档案」保存主要或次要人物框，再查看景别、构图和背景。")
        } else {
            if let background {
                rows.append("框外背景亮度 \(percent(background.mean)) · 局部反差 \(percent(background.detail))")
                rows.append("低反差留白估计占全图 \(percent(background.negativeSpace)) · 低可信")
            } else { rows.append("框外区域过小，背景与留白未知") }
            rows.append("人工框 · 景别和相对方位为低可信推算 · \(PoseDetection.version)")
            for (index, subject) in subjects.enumerated() {
                let edges = subject.edges
                let crop = edges.isEmpty ? "未贴边" : edges.joined(separator: "、") + "侧可能裁切"
                rows.append("\(index+1) · \(subject.position) · 框高 \(percent(subject.region.height)) · \(crop)")
                rows.append("景别 \(subject.framing?.rawValue ?? "未知") · 相对机位 \(subject.viewpoint ?? "未知")")
            }
            rows.append("遮挡或人物匹配不足时保留未知。贴边不能证明有后期裁切。")
        }
        rows += [
            "竖边几何推算 · 低可信 · \(camera.lines.count) 条候选",
            "相机俯仰估计 \(camera.pitch?.rawValue ?? "未知")",
            "画面倾斜估计 \(angle ?? "未知")",
        ]
        if camera.pitch == nil { rows.append("竖边不足、汇聚不一致或角度不明确。") }
        rows.append("相机高度与距离未知 · 单图缺少可靠尺度和深度")
        return rows
    }
}
