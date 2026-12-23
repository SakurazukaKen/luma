import Foundation
import CoreGraphics

func checkSceneMarks(_ base: URL, jpg: Data) throws {
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let browser = Browser(db)
    let files = ["A.jpg", "B.jpg"]
    for name in files { try jpg.write(to: base.appendingPathComponent(name)) }
    let shots = assemble(files.map { ["", $0] }, root: base.path).map { $0.identified(nil) }
    let shot = shots[0], copy = shots[1]
    try db.index(shots, receipts: [:])
    browser.library = shots
    browser.recount()
    browser.rebuild()
    browser.localAIExcluded = [base.path]
    try db.set(shot, 4)
    let kept: Set<String> = ["favorite", "album:秋季", "tag:机位：远景", "tag:道具：扇子", "tag:背景：枫叶"]
    for field in kept { try db.mark(shot, field, true) }
    try db.mark(shot, "tag:机位：仰拍", true)
    try browser.editScene(.pitch(.down), on: shot)
    let reopened = try Ratings(db.url)
    precondition(reopened.collections(copy) == kept.union(["tag:机位：俯拍"]))
    let report = try browser.preferenceScope().report(threshold: 4, by: .angle)
    precondition(report.groups.map(\.key.title) == ["俯拍"] && report.summary.high == 1)
    browser.undo()
    precondition(db.collections(copy) == kept.union(["tag:机位：仰拍"]))
    try browser.editScene(.pitch(nil), on: shot)
    let unknown = try browser.preferenceScope().report(threshold: 4, by: .angle)
    precondition(unknown.omitted == 1 && unknown.groups.isEmpty && db.value(copy) == 4)
    precondition(db.collections(copy) == kept)

    // A contested mark plus one undisputed mark still has no confirmed pitch.
    let delayed = try db.batch([shot], mode: .append, tags: ["机位：平拍"])[0].edits[0]
    try db.mark(copy, "tag:机位：平拍", false)
    try db.apply(delayed)
    try db.mark(shot, "tag:机位：仰拍", true)
    let disputed = try browser.preferenceScope().report(threshold: 4, by: .angle)
    guard disputed.omitted == 1 && disputed.groups.isEmpty else { throw fault("待决机位不能进入偏好统计") }
    func accepts(_ include: [PhotoRule], excluding exclude: [PhotoRule] = [], any: Bool = false) -> Bool {
        let search = PhotoSearch(include: include, exclude: exclude, any: any)
        return search.matches(copy, ratings: RatingSnapshot(db), sharedRoot: nil)
    }
    precondition(!accepts([.pitch(.up)]) && !accepts([], excluding: [.pitch(.down)]))
    precondition(accepts([.pitch(.up), .background("枫叶")], any: true))
    guard (try? browser.editScene(.pitch(.down), on: shot)) == nil else { throw fault("请先核对标签冲突") }
    precondition(db.collections(copy) == kept.union(["tag:机位：仰拍"]))
    try db.mark(copy, "tag:机位：平拍", true)
    let duplicate = try browser.preferenceScope().report(threshold: 4, by: .angle)
    precondition(duplicate.groups.isEmpty)
    precondition(!accepts([.pitch(.up)]) && !accepts([], excluding: [.pitch(.down)]))
    try browser.editScene(.pitch(.level), on: shot)
    precondition(db.collections(copy) == kept.union(["tag:机位：平拍"]))
    browser.applySearch(PhotoSearch(include: [.pitch(.level)]))
    try browser.editScene(.pitch(.up), on: shot)
    guard browser.list.isEmpty else { throw fault("改机位后应立即重新筛选") }
    browser.undo()
    precondition(browser.list.count == 2 && browser.photoSearch.include == [.pitch(.level)])
    browser.applySearch(PhotoSearch())

    try browser.editScene(.background("月亮", true), on: shot)
    try browser.editScene(.background("花朵", true), on: shot)
    try browser.editScene(.background("  星云  ", true), on: shot)
    try browser.editScene(.background("星云", true), on: shot)
    browser.undo()
    precondition(SceneMarks(db, on: copy).backgrounds == ["枫叶", "月亮", "花朵"])
    try browser.editScene(.background("星云", true), on: shot)
    var draft = SearchDraft(PhotoSearch(collection: "album:秋季"))
    let remainder = try draft.parse("四星以上、机位平拍、背景枫叶、背景：月亮、背景花朵、背景星云",
                                    parser: URL(fileURLWithPath: "deploy/web/conditions.js"))
    guard remainder.isEmpty, draft.rows.count == 6 else { throw fault("每个背景和机位都应是可编辑的严格条件") }
    var change = SearchDraft.Row(.focalLength(85, 85))
    change.field = .pitch
    guard change.lower.isEmpty && change.upper.isEmpty else { throw fault("改为机位时应清除原来的焦距") }
    change.lower = "平拍"
    change.field = .background
    guard change.lower.isEmpty else { throw fault("新背景不能沿用机位值") }
    for name in ["", "   ", "月\n亮", "/Users/private", String(repeating: "叶", count: 78)] {
        var invalid = draft
        invalid.rows[2].lower = name
        guard (try? invalid.search()) == nil else { throw fault("无效背景不可静默省略") }
        let album = SavedView(name: "无效", search: PhotoSearch(exclude: [.background(name)]))
        precondition((try? db.saveView(album)) == nil)
    }
    let unnormalized = SavedView(name: "无效", search: PhotoSearch(include: [.background("e\u{301}")]))
    precondition((try? db.saveView(unnormalized)) == nil)
    var invalid = draft
    invalid.rows[1].lower = ""
    precondition((try? invalid.search()) == nil)
    browser.applySearch(try draft.search())
    precondition(browser.list.count == 1 && browser.photoSearch.collection == "album:秋季")
    draft.rows[5].lower = "星"
    browser.applySearch(try draft.search())
    precondition(browser.list.isEmpty, "背景须精确命中完整名称")
    draft.rows[5].lower = "星云"
    browser.applySearch(try draft.search())
    try browser.editScene(.background("枫叶", false), on: shot)
    precondition(browser.list.isEmpty, "移除任一已选的背景应更新结果")
    browser.applySearch(PhotoSearch(collection: "tag:背景：星云"))
    precondition(browser.list.count == 1)
    try browser.editScene(.clearBackgrounds, on: shot)
    precondition(browser.list.isEmpty && SceneMarks(db, on: copy).backgrounds.isEmpty)
    guard !accepts([.pitch(.level)], excluding: [.background("月亮")]) else {
        throw fault("背景未知不能满足排除条件")
    }
    browser.undo()
    precondition(browser.current?.cacheID == shot.cacheID)
    precondition(accepts([.pitch(.level)], excluding: [.background("枫叶")]))
    let delayedLeaf = try db.batch([shot], mode: .append, tags: ["背景：枫叶"])[0].edits[0]
    try db.mark(copy, "tag:背景：枫叶", false)
    try db.apply(delayedLeaf)
    precondition(accepts([.background("月亮")]) && !accepts([.background("枫叶")]))
    precondition(!accepts([.pitch(.level), .background("花朵")], excluding: [.background("枫叶")], any: true))
    precondition((try? browser.editScene(.background(" ", true), on: shot)) == nil)
    precondition((try? browser.editScene(.background(String(repeating: "晴", count: 78), true), on: shot)) == nil)
    let saved = try Ratings(db.url)
    let person = Occurrence(frame: saved.annotationFrame(shot)!, box: [0,0,0.5,1], role: .primary)
    _ = try saved.savePerson(person, on: shot)
    let sessions = try saved.shootingSessions([shot], access: AnalysisAccess(folders: []))
    precondition(sessions.first?.frames.first?.backgrounds == ["月亮", "花朵", "星云"])
    precondition(sessions.first?.frames.first?.props == ["扇子"])
    let after = try Data(contentsOf: base.appendingPathComponent(shot.main))
    precondition(after == jpg)
}

// Uprights fan out towards the floor in a low-angle shot. A common lean
// instead represents picture rotation. Neither supplies camera height.
func checkCameraGeometry() throws {
    func scene(_ spread: Double, lean: Double = 0) throws -> CameraGeometry {
        let ctx = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 2560,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        ctx.setStrokeColor(gray: 0, alpha: 1)
        ctx.setLineWidth(10)
        for x in [-200.0, -60, 60, 200] {
            let dx = spread * x + lean
            ctx.move(to: CGPoint(x: 320 + x - dx, y: 440))
            ctx.addLine(to: CGPoint(x: 320 + x + dx, y: 40))
        }
        ctx.strokePath()
        return try CameraGeometry.analyze(ctx.makeImage()!)
    }
    let up = try scene(0.18), level = try scene(0, lean: 35), down = try scene(-0.18)
    precondition(up.pitch == .up && abs(up.rollDegrees!) < 1)
    precondition(level.pitch == .level && abs(level.rollDegrees! + 10) < 1)
    precondition(down.pitch == .down && abs(down.rollDegrees!) < 1)
    precondition(up.heightMeters == nil && down.distanceMeters == nil)
}

func checkLightAndColor() throws {
    let ctx = CGContext(data: nil, width: 300, height: 300, bitsPerComponent: 8, bytesPerRow: 1200,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(red: 1, green: 0.7, blue: 0.1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 150, width: 300, height: 150))
    ctx.setFillColor(gray: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 150))
    let sample = try Photometry.analyze(ctx.makeImage()!)
    precondition(sample.camera.pitch == nil && sample.camera.rollDegrees == nil)
    precondition(sample.lightBias == "上方较亮" && sample.color == "偏暖")
    precondition((0.3...0.4).contains(sample.contrast))
    let outside = sample.background(excluding: [CGRect(x: 0, y: 0, width: 1, height: 0.5)])
    precondition(outside != nil && outside!.mean < 0.01 && outside!.negativeSpace >= 0.4)
    precondition(sample.background(excluding: [CGRect(x: 0, y: 0, width: 1, height: 1)]) == nil)
}

// Exercise the inspector with a verified frame, without requesting a new analysis.
func checkPhotographyLayers(_ db: Ratings, shot: Shot, preview: PhotographyPreview) throws {
    try db.index([shot], receipts: [:])
    let browser = Browser(db)
    browser.library = [shot]
    browser.recount()
    browser.rebuild()
    browser.infoOpen = true
    let manual: CameraGeometry.Pitch = preview.frame.photometry?.camera.pitch == .up ? .down : .up
    try browser.editScene(.pitch(manual), on: shot)
    let inspection = try PhotographyInspection(browser: browser, shot: shot)
    browser.inspection = inspection
    try inspection.show(preview, in: browser)
    let details = inspection.study!.details
    precondition(details.contains { $0.contains("竖边") && $0.contains("低可信") })
    precondition(details.contains { $0.contains("相机俯仰估计") && !$0.contains(manual.rawValue) })
    precondition(details.contains { $0.contains("画面倾斜") })
    precondition(details.contains { $0.contains("高度与距离未知") })
    precondition(inspection.preview?.layers.isEmpty == true)
    precondition(inspection.layerSummary == nil)
    inspection.toggle(.thirds, in: browser)
    precondition(inspection.layerSummary?.contains("三分线") == true && inspection.layerSummary?.contains("金线") == false)
    inspection.toggle(.directions, in: browser)
    precondition(inspection.layerSummary?.contains("候选竖边") == true)
    inspection.toggle(.regions, in: browser)
    precondition(inspection.layerSummary?.contains("人工框") == true)
    precondition(inspection.preview?.layers == Set(PhotographyPreview.Layer.allCases))
    inspection.toggle(.regions, in: browser)
    precondition(inspection.preview?.layers == [.thirds, .directions])
    browser.localAIExcluded = [shot.folder]
    inspection.toggle(.directions, in: browser)
    precondition(browser.inspection == nil && SceneMarks(db, on: shot).pitch == manual)
    browser.localAIExcluded = []
    browser.inspection = try PhotographyInspection(browser: browser, shot: shot)
    try browser.inspection?.show(preview, in: browser)
    precondition(browser.inspection?.preview?.layers.isEmpty == true)
    browser.inspection?.toggle(.thirds, in: browser)
    browser.library = []
    browser.rebuild()
    guard browser.inspection == nil else { throw fault("筛选移出照片后应立即关闭图层") }
    browser.library = [shot]
    browser.rebuild()
    browser.inspection = try PhotographyInspection(browser: browser, shot: shot)
    browser.toggleInfo()
    precondition(browser.inspection == nil)
}

func checkPhotography(_ base: URL, jpg: Data) throws {
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let file = base.appendingPathComponent("study.jpg")
    try jpg.write(to: file)
    let shot = assemble([["", "study.jpg"]], root: base.path)[0].identified(nil)
    let annotation = db.annotationFrame(shot)!
    let person = try db.savePerson(Occurrence(frame: annotation, box: [0.1,0.05,0.4,0.95], role: .primary), on: shot)
    let index = try SemanticIndex(directory: base)
    let access = AnalysisAccess(folders: [])
    let full = PoseDetection(joints: [
        "nose": PosePoint(x: 0.25, y: 0.13, confidence: 0.9),
        "leftShoulder": PosePoint(x: 0.35, y: 0.25, confidence: 0.9),
        "rightShoulder": PosePoint(x: 0.15, y: 0.25, confidence: 0.95),
        "rightHip": PosePoint(x: 0.2, y: 0.54, confidence: 0.9),
        "leftAnkle": PosePoint(x: 0.3, y: 0.9, confidence: 0.94)
    ])
    try index.analyzePoses(shot, access: access, photography: true, detect: { _ in [full] }, authorized: { true })
    let preview = try index.photographyPreview(on: shot, access: access) { true }
    precondition(preview.frame.source == shot.frameVersion && preview.image.width == 200)
    precondition(preview.layers.isEmpty, "摄影图层不能自动开启")
    try checkPhotographyLayers(db, shot: shot, preview: preview)
    let denied = AnalysisAccess(folders: [base.path])
    precondition((try? index.photographyPreview(on: shot, access: denied) { true }) == nil)
    precondition((try? index.photographyPreview(on: shot, access: access) { false }) == nil)
    let reopened = try Ratings(db.url)
    let study = try reopened.photography(on: shot, access: access)!
    precondition(study.subjects.first?.id == person.id && study.subjects.first?.framing == .full)
    precondition(study.subjects.first?.position == "左侧" && study.subjects.first?.viewpoint == "人物前方")
    precondition(study.visual.width == 200 && study.visual.height == 100)
    let unchanged = try Data(contentsOf: file)
    precondition(unchanged == jpg)

    var occluded = full
    occluded.joints["leftAnkle"] = PosePoint(x: 0.3, y: 0.9, confidence: 0.4)
    try index.analyzePoses(shot, access: access, detect: { _ in [occluded] }, authorized: { true })
    let afterPose = try db.photography(on: shot, access: access)
    precondition(afterPose?.visual == study.visual, "重测姿势后保留同画面的摄影分析")
    precondition(afterPose?.subjects.first?.framing == nil, "内框遮挡不能认作裁切半身")
    let excluded = AnalysisAccess(folders: [base.path])
    let hidden = try db.photography(on: shot, access: excluded)
    precondition(hidden == nil)
    let lifecycle = AnalysisLifecycle(directory: base)
    try lifecycle.reconcile([shot], access: excluded)
    let removed = try db.photography(on: shot, access: access)
    precondition(removed == nil)
    do {
        try index.analyzePoses(shot, access: access, photography: true, detect: { _ in
            try lifecycle.clear()
            return [full]
        }, authorized: { true })
        preconditionFailure("主动清除不能复活摄影结果")
    } catch {}
    try index.analyzePoses(shot, access: access, photography: true, detect: { _ in [full] }, authorized: { true })
    try (jpg + Data([1])).write(to: file)
    let stale = try db.photography(on: shot, access: access)
    precondition(stale == nil)
}

// Same person at a lower crop. A cut at the hips differs from an occlusion
// inside the frame. The filter must also respect a missing head.
func checkCroppedSubjects() {
    let pose = PoseDetection(joints: [
        "nose": PosePoint(x: 0.74, y: 0.09, confidence: 0.98),
        "leftShoulder": PosePoint(x: 0.59, y: 0.5, confidence: 0.93),
        "rightHip": PosePoint(x: 0.88, y: 0.94, confidence: 0.92)
    ])
    func study(_ body: PoseDetection) -> PhotographicStudy.Subject {
        .init(SubjectPose(id: UUID(), box: [0.5,0,0.99,1], visual: nil, model: nil,
                          estimate: body, manualTags: nil, solo: true))
    }
    let half = study(pose)
    precondition(half.framing == .half && half.position == "右侧")
    precondition(Set(half.edges) == ["上","右","下"] && half.viewpoint == nil)
    var close = pose
    close.joints.removeValue(forKey: "rightHip")
    precondition(study(close).framing == .close)
    close.joints.removeValue(forKey: "nose")
    precondition(study(close).framing == nil)
}
