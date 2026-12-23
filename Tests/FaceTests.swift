import Foundation
import CoreGraphics
import ImageIO
import SQLite3

func checkFaceRuntime(runtime: URL, resources: URL) throws {
    let context = CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8,
        bytesPerRow: 2048, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let encoder = FaceEncoder(runtime: runtime, resources: resources)
    let detections = try encoder.detect(context.makeImage()!)
    precondition(detections.isEmpty, "空白画面无需复核人脸")
    let art = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8,
        bytesPerRow: 1024, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    art.translateBy(x: 0, y: 256)
    art.scaleBy(x: 1, y: -1)
    art.setFillColor(gray: 1, alpha: 1)
    art.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
    func oval(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ rgb: Int) {
        art.setFillColor(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                         blue: Double(rgb & 255) / 255, alpha: 1)
        art.fillEllipse(in: CGRect(x: x - w, y: y - h, width: w * 2, height: h * 2))
    }
    func curve(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ rgb: Int) {
        art.setStrokeColor(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                           blue: Double(rgb & 255) / 255, alpha: 1)
        art.setLineWidth(4)
        art.move(to: CGPoint(x: x - w, y: y))
        art.addQuadCurve(to: CGPoint(x: x + w, y: y), control: CGPoint(x: x, y: y + 2 * h))
        art.strokePath()
    }
    oval(128, 128, 73, 96, 0xe0c6aa)
    for x in [96.0, 160.0] {
        curve(x, 93, 20, -8, 0x43362f)
        oval(x, 111, 16, 8, 0xf5f5f5)
        oval(x, 111, 8, 8, 0x434431)
        oval(x, 111, 5, 5, 0x141414)
        oval(x-2, 109, 2, 2, 0xffffff)
    }
    curve(128, 171, 27, 10, 0x924854)
    curve(128, 144, 12, 6, 0x9e8263)
    let actual = try encoder.detect(art.makeImage()!)
    precondition(actual.count == 1 && actual[0].eyes.count == 2)
    precondition(actual[0].eyes.allSatisfy { abs($0[1] - 0.43) < 0.12 })
}

private func face(_ x: Double, axis: Int = 0) -> FaceDetection {
    var vector = [Float](repeating: 0, count: 512)
    vector[axis] = 1
    return FaceDetection(box: [x,0.1,x+0.2,0.4], eyes: [[x+0.06,0.2],[x+0.14,0.2]],
                         confidence: 0.98, vector: vector)
}

func checkFaces(_ base: URL, jpg: Data) throws {
    try checkFaceUpgrade(base.appendingPathComponent("upgrade"), jpg: jpg)
    for action in [LocalAnalysis.Action.retry, .rebuild] {
        precondition(action.prompt(for: .face) == .faceEnvironment, "人脸分析只需可用的本机环境")
        precondition(action.prompt(for: .semantic) == .confirm && action.prompt(for: .pose) == .confirm)
    }
    precondition(LocalAnalysis.Action.status.prompt(for: .face) == .none)
    precondition(LocalAnalysis.Action.clear.prompt(for: .face) == .confirm, "人脸清理仍须确认")
    let runtime = base.appendingPathComponent("runtime")
    let python = runtime.appendingPathComponent(".venv/bin/python")
    let models = runtime.appendingPathComponent("model")
    try fm.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: models, withIntermediateDirectories: true)
    try Data().write(to: python)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
    let allowed = AnalysisAccess(folders: [])
    let prior = runtime.appendingPathComponent("models")
    try fm.createDirectory(at: prior, withIntermediateDirectories: true)
    for file in ["face_detection_yunet_2023mar.onnx", "face_recognition_sface_2021dec.onnx",
                 "face_detection_yunet.LICENSE", "face_recognition_sface.LICENSE"] {
        try Data([1]).write(to: prior.appendingPathComponent(file))
    }
    guard FaceEncoder.discover(runtime, access: allowed) == nil else { throw fault("旧版环境不可继续使用") }
    for file in ["det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md", "LVFace-README.md"] {
        guard FaceEncoder.discover(runtime, access: allowed) == nil else { throw fault("人脸依赖不完整不可启用") }
        try Data([1]).write(to: models.appendingPathComponent(file))
    }
    guard FaceEncoder.discover(runtime, access: allowed) == runtime else { throw fault("新版环境应能直接进入启动校验") }
    precondition(FaceEncoder.discover(runtime, access: AnalysisAccess(folders: [models.path])) == nil,
                 "新排除的模型路径不能继续使用")
    try checkFaceRelocations(base.appendingPathComponent("relocation"), jpg: jpg)
    let file = base.appendingPathComponent("ratings.sqlite")
    let db = try Ratings(file)
    let photos = try ["group.jpg", "look.jpg"].enumerated().map { i, name in
        try (jpg + Data([UInt8(i)])).write(to: base.appendingPathComponent(name))
        return assemble([["", name]], root: base.path)[0].identified(nil)
    }
    let index = try SemanticIndex(directory: base)
    let access = AnalysisAccess(folders: [])
    let left = face(0.1), right = face(0.65, axis: 1)
    // Confirmed sample suggestions retain their original, stricter thresholds.
    for (score, second, accepted): (Float, Float, Bool) in [
        (0.55, 0.47, true), (0.549, 0.45, false), (0.55, 0.471, false)
    ] {
        precondition(FaceDetection.accepts(score, runnerUp: second) == accepted)
    }
    try index.analyzeFaces(photos[0], access: access, detect: { _ in [left,right] }, authorized: { true })
    try index.analyzeFaces(photos[1], access: access, detect: { _ in [face(0.3)] }, authorized: { true })
    let group = try DetailPhoto.open(photos[0], directory: base, access: access)
    precondition(group.image.width == 200 && group.image.height == 100)
    precondition(group.people.count == 2)
    precondition(group.people[0].face == CGPoint(x: 0.2, y: 0.25))
    precondition(group.people[1].eyes == CGPoint(x: 0.75, y: 0.2))
    let look = try DetailPhoto.open(photos[1], directory: base, access: access)
    var pairView = DetailComparison()
    pairView.reference.select(group.people[0])
    pairView.candidate.select(look.people[0])
    pairView.focus(.face)
    precondition(pairView.reference.center == CGPoint(x: 0.2, y: 0.25))
    precondition(pairView.candidate.center == CGPoint(x: 0.4, y: 0.25))
    pairView.reference.select(group.people[1])
    pairView.focus(.eyes)
    precondition(pairView.reference.center == CGPoint(x: 0.75, y: 0.2))
    precondition(pairView.candidate.center == CGPoint(x: 0.4, y: 0.2))
    pairView.pan(CGSize(width: 40, height: 10), in: CGSize(width: 400, height: 200), locked: true)
    precondition(pairView.reference.center.x == 0.65 && abs(pairView.candidate.center.x - 0.3) < 0.001)
    pairView.changeCandidate()
    precondition(pairView.reference.center.x == 0.65 && pairView.candidate.person == nil)
    precondition(pairView.candidate.center == CGPoint(x: 0.5, y: 0.5))
    pairView.candidate.select(group.people[0])
    precondition(pairView.candidate.center == CGPoint(x: 0.2, y: 0.2), "换候选后重新选人应仍定位到眼部")
    let review = try Ratings(file).faceReview(photos, access: access)
    precondition(review.guidance.contains("无可比样本"))
    precondition(FaceReview().guidance.contains("待检测"))
    let matches = review.search("look")
    precondition(matches.count == 1 && matches[0].members.count == 2)
    precondition(review.search("未命名").count == 2)
    let people = try db.people(on: photos[0])
    precondition(people.isEmpty, "高相似度只能生成未命名组")

    let pair = matches[0].members
    try db.correctFaces([pair[0]], action: .split, access: access)
    let separated = try Ratings(file).faceReview(photos, access: access)
    precondition(separated.groups.count == 3 && separated.groups.allSatisfy { $0.members.count == 1 })
    try db.correctFaces(pair, action: .merge, access: access)
    let merged = try Ratings(file).faceReview(photos, access: access)
    precondition(merged.groups.count == 2 && merged.search("look").first?.members.count == 2)
    try db.correctFaces(pair, action: .rename("春日"), access: access)
    let renamed = try Ratings(file).faceReview(photos, access: access)
    precondition(renamed.search("春日").first?.members.count == 2 && renamed.confirmed.isEmpty)
    try db.correctFaces([pair[1]], action: .ignore, access: access)
    let ignored = try Ratings(file).faceReview(photos, access: access)
    precondition(ignored.search("春日").first?.members.count == 1 && ignored.groups.count == 2)
    try Ratings(file).undoFaceCorrection()
    let visible = try Ratings(file).faceReview(photos, access: access)
    precondition(visible.search("春日").first?.members.count == 2)
    for _ in 0..<3 { try Ratings(file).undoFaceCorrection() }
    let restored = try Ratings(file).faceReview(photos, access: access)
    precondition(restored.search("look").first?.members.count == 2)

    try index.analyzeFaces(photos[1], access: access, detect: { _ in [face(0.1),face(0.6)] }, authorized: { true })
    let collision = try db.faceReview(photos, access: access)
    precondition(collision.groups.count == 4, "合照中的两个检测同时匹配同一代表图时都应拒答")
    try index.analyzeFaces(photos[1], access: access, detect: { _ in [face(0.3)] }, authorized: { true })

    let profile = try db.saveProfile(ModelProfile(cn: "青"))
    let member = matches[0].members.first { $0.shot.id == photos[0].id }!
    let confirmed = try db.confirmFace(member, model: profile.id, access: access)
    precondition(confirmed.person?.box == left.box && confirmed.person?.model == profile.id.uuidString)
    let other = try db.people(on: photos[1])
    precondition(other.isEmpty, "只确认选中的一张脸")
    try index.analyzeFaces(photos[0], access: access, detect: { _ in [right,left] }, authorized: { true })
    let reordered = try Ratings(file).faceReview(photos, access: access)
    precondition(reordered.pending.isEmpty && reordered.confirmed.count == 1)
    precondition(reordered.confirmed.first?.detection.box == left.box)
    precondition(reordered.samples.isEmpty && reordered.candidates.isEmpty, "确认模特不会自动采样")
    do {
        try db.setFaceSample(reordered.groups.first!.anchor, enabled: true, access: access)
        preconditionFailure("未确认人物不能成为样本")
    } catch {}
    try db.setFaceSample(reordered.confirmed[0], enabled: true, access: access)
    let history = try Ratings(file).faceReview(photos, access: access)
    let page = try db.faceReview([photos[1]], access: access, gallery: [photos[1]])
    precondition(page.guidance.contains("载入") && page.candidates.isEmpty)
    let focus = try db.faceReview([history.candidates[0].member.shot], access: access, gallery: photos)
    precondition(focus.guidance.contains("匹配候选"))
    precondition(focus.coverage == 1 && focus.confirmed.isEmpty && focus.candidates.first?.model == profile.id)
    precondition(history.samples.count == 1 && history.candidates.count == 1)
    precondition(history.candidates[0].member.shot.main == "look.jpg" && history.candidates[0].model == profile.id)
    let queue = try db.reviewQueue(photos + photos, access: access)
    let suspect = queue.items(.similar)
    precondition(queue.items(.unnamed).count == 2 && suspect.count == 1)
    precondition(suspect.first?.shot.main == "look.jpg" && suspect.first?.candidate?.sample.edit == confirmed)
    let hiddenQueue = try db.reviewQueue(photos, access: AnalysisAccess(folders: [base.path]))
    precondition(hiddenQueue.items(.all).isEmpty)
    func candidates() throws -> SearchScope.Results {
        let search = PhotoSearch(include: [.model("青")], candidates: true)
        let found = try db.candidateIndex(photos, search: search, access: access, encoder: nil)
        let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: true,
                                connected: true, filter: .all, search: search, people: found)
        return scope.run(photos, keep: nil, flag: StopFlag(), access: access)!
    }
    let both = try candidates()
    precondition(both.photos.count == 2 && both.evidence[photos[1].id]?.first?.contains("AI 人脸候选") == true)
    let unconfirmed = try db.people(on: photos[1])
    precondition(unconfirmed.isEmpty, "回查只生成待核候选")
    try db.setFaceSample(reordered.confirmed[0], enabled: false, access: access)
    do {
        try db.confirmCandidate(history.candidates[0], access: access)
        preconditionFailure("样本撤回后，旧候选不能继续确认")
    } catch {}
    try db.setFaceSample(reordered.confirmed[0], enabled: true, access: access)
    try db.correctFaces([history.candidates[0].member], action: .reject(profile.id), access: access)
    try index.analyzeFaces(photos[1], access: access, detect: { _ in [face(0.31)] }, authorized: { true })
    let afterVeto = try Ratings(file).reviewQueue(photos, access: access)
    precondition(afterVeto.items(.similar).isEmpty && afterVeto.items(.unnamed).count == 2)
    let confirmedOnly = try candidates()
    precondition(confirmedOnly.photos.count == 1 && confirmedOnly.evidence.isEmpty)
    let denied = try Ratings(file).faceReview(photos, access: access)
    let moved = denied.groups.flatMap(\.members).first { $0.shot.id == photos[1].id }!
    precondition(denied.matchNotes[moved.id] == "已否决")
    precondition(denied.candidates.isEmpty && denied.samples.count == 1 && denied.confirmed.count == 1)
    try db.undoFaceCorrection()
    let proposed = try Ratings(file).faceReview(photos, access: access)
    precondition(proposed.candidates.count == 1)
    // Replay adversarial detector output, including a perfect false similarity.
    var difficult = [Shot]()
    for (i, name) in ["同装不同人", "遮脸", "背身", "海报", "路人", "交叉遮挡"].enumerated() {
        let filename = name + ".jpg"
        try (jpg + Data([UInt8(i + 10)])).write(to: base.appendingPathComponent(filename))
        let shot = assemble([["", filename]], root: base.path)[0].identified(nil)
        difficult.append(shot)
        var detections = [face(0.1)]
        if name == "遮脸" {
            detections = [FaceDetection(box: left.box, eyes: [], confidence: 0.55, vector: left.vector)]
        }
        if name == "背身" { detections = [] }
        if name == "交叉遮挡" { detections.append(face(0.24)) }
        if name == "路人" || name == "海报" {
            _ = try db.savePerson(Occurrence(frame: db.annotationFrame(shot)!, box: left.box,
                role: name == "路人" ? .background : .ignored), on: shot)
        }
        try index.analyzeFaces(shot, access: access, detect: { _ in detections }, authorized: { true })
    }
    let obscured = try db.faceReview([difficult[1]], access: access)
    precondition(obscured.guidance.contains("双眼"))
    let empty = try db.faceReview([difficult[2]], access: access)
    precondition(empty.guidance.contains("未检出"))
    let hiddenEyes = try DetailPhoto.open(difficult[1], directory: base, access: access)
    let back = try DetailPhoto.open(difficult[2], directory: base, access: access)
    precondition(hiddenEyes.people.count == 1 && hiddenEyes.people[0].eyes == nil && back.people.isEmpty)
    pairView.candidate.select(hiddenEyes.people[0])
    pairView.focus(.eyes)
    pairView.linked = false
    pairView.pan(CGSize(width: 20, height: 0), in: CGSize(width: 400, height: 200), locked: false)
    precondition(pairView.reference.center == CGPoint(x: 0.75, y: 0.2))
    precondition(abs(pairView.candidate.center.x - 0.15) < 0.001)
    let restricted = AnalysisAccess(folders: [base.path])
    let manual = try DetailPhoto.open(photos[0], directory: base, access: restricted)
    precondition(manual.people.isEmpty && manual.image.width == 200)
    precondition(!group.current(photos[0], directory: base, access: restricted))
    let hard = try Ratings(file).faceReview(difficult + [photos[0]], access: access)
    precondition(hard.samples.count == 1 && hard.confirmed.count == 1 && hard.confirmed[0].edit == confirmed)
    precondition(hard.candidates.map { $0.member.shot.stem } == ["同装不同人"], "同一画面竞争、遮挡和背景应拒答")
    let unbound = proposed.groups.flatMap(\.members)
    try db.correctFaces(unbound, action: .merge, access: access)
    let combined = try Ratings(file).faceReview(photos, access: access)
    precondition(combined.confirmed.first?.edit == confirmed && combined.groups.count == 1)
    try db.undoFaceCorrection()
    try db.correctFaces([proposed.candidates[0].member], action: .reject(profile.id), access: access)
    try index.analyzeFaces(photos[0], access: access, detect: { _ in [right] }, authorized: { true })
    precondition(!group.current(photos[0], directory: base, access: access), "人脸重算后不能沿用旧定位")
    let missed = try Ratings(file).faceReview(photos, access: access)
    precondition(missed.pending.map(\.edit) == [confirmed])
    let missingReview = try Ratings(file).reviewQueue(photos + photos, access: access).items(.low)
    precondition(missingReview.count == 1 && missingReview.first?.edit == confirmed &&
        missingReview.first?.evidence.contains("人物框内未定位到人脸 · 全图检测到 1 张脸") == true,
        "漏检应单列保存的人物，只说明检测证据")
    let after = try db.people(on: photos[0])
    precondition(after == [confirmed])
    do {
        _ = try db.confirmFace(member, model: profile.id, access: access)
        preconditionFailure("检测已失效，不能按顺序重绑")
    } catch {}

    let lifecycle = AnalysisLifecycle(directory: base)
    let excluded = AnalysisAccess(folders: [base.path])
    do {
        try index.analyzeFaces(photos[0], access: excluded, detect: { _ in
            preconditionFailure("排除路径不可调用模型")
        }, authorized: { true })
        preconditionFailure("不能分析已排除照片")
    } catch {}
    try lifecycle.reconcile(photos, access: excluded)
    let cleared = try db.faceReview(photos, access: access)
    precondition(cleared.coverage == 0)
    try index.analyzeFaces(photos[0], access: access, detect: { _ in [left, right] }, authorized: { true })
    let rebuilt = try db.faceReview(photos, access: access)
    precondition(rebuilt.samples.isEmpty && rebuilt.confirmed.count == 1, "清除后重算不可恢复样本")
    try db.setFaceSample(rebuilt.confirmed[0], enabled: true, access: access)
    try index.analyzeFaces(photos[1], access: access, detect: { _ in [face(0.3)] }, authorized: { true })
    let reviewed = try Ratings(file).faceReview(photos, access: access)
    precondition(reviewed.samples.count == 1 && reviewed.candidates.isEmpty, "人工否决跨清理保留")
    let preserved = try db.people(on: photos[0])
    precondition(preserved == [confirmed])
    do {
        try index.analyzeFaces(photos[0], access: access, detect: { _ in
            try lifecycle.clear()
            return [left]
        }, authorized: { true })
        preconditionFailure("清理前任务不可复活")
    } catch {}
    let noResurrection = try db.faceReview(photos, access: access)
    precondition(noResurrection.coverage == 0)

    let companion = base.appendingPathComponent("pair.jpg")
    try Data([1,2,3]).write(to: base.appendingPathComponent("pair.arw"))
    // The analysis rendition is capped at 2560. Comparison needs the
    // upright, full-size pixels of the same companion.
    let landscape = CGContext(data: nil, width: 3200, height: 1600, bitsPerComponent: 8,
        bytesPerRow: 12800, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let jpeg = CGImageDestinationCreateWithURL(companion as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(jpeg, landscape.makeImage()!, [kCGImagePropertyOrientation: 6] as CFDictionary)
    precondition(CGImageDestinationFinalize(jpeg))
    let paired = assemble([["", "pair.arw", "pair.jpg"]], root: base.path)[0].identified(nil)
    try index.analyzeFaces(paired, access: access, detect: { _ in [left] }, authorized: { true })
    let original = try DetailPhoto.open(paired, directory: base, access: access)
    precondition(original.image.width == 1600 && original.image.height == 3200)
    precondition(original.people.count == 1 && original.current(paired, directory: base, access: access))
    try (jpg + Data([99])).write(to: companion, options: .atomic)
    precondition(!original.current(paired, directory: base, access: access))
    let stale = try DetailPhoto.open(paired, directory: base, access: access)
    let refreshed = try DetailPhoto.open(paired.identified(nil), directory: base, access: access)
    precondition(stale.people.isEmpty && refreshed.people.isEmpty, "换配对 JPG 必须放弃旧定位")
}

private func checkFaceRelocations(_ base: URL, jpg: Data) throws {
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let index = try SemanticIndex(directory: base)
    let access = AnalysisAccess(folders: [])
    let file = base.appendingPathComponent("合照.jpg")
    try jpg.write(to: file)
    let shot = assemble([["", file.lastPathComponent]], root: base.path)[0].identified(nil)
    let frame = db.annotationFrame(shot)!
    let model = try db.saveProfile(ModelProfile(cn: "青雨"))
    let first = try db.savePerson(Occurrence(frame: frame, box: [0,0,0.55,1], role: .primary,
                                              model: model.id.uuidString), on: shot)
    var value = first.person!
    value.colors = ManualColors(subject: first.id, hair: ["银"], clothing: ["黑"], iris: ["蓝"])
    let colored = try db.savePerson(value, on: shot, replacing: first)
    let left = try db.confirmPoseTags(["举手"], for: colored, on: shot, sharing: true)
    let a = face(0.02), b = face(0.32), c = face(0.75)
    try index.analyzeFaces(shot, access: access, detect: { _ in [a, c] }, authorized: { true })
    let before = try db.faceReview([shot], access: access)
    precondition(before.confirmed.first?.edit == left && before.pending.isEmpty)
    try db.setFaceSample(before.confirmed[0], enabled: true, access: access)
    for detections in [[a, b, c], [c, b, a]] {
        try index.analyzeFaces(shot, access: access, detect: { _ in detections }, authorized: { true })
        let review = try Ratings(db.url).faceReview([shot, shot], access: access)
        precondition(review.pending.map(\.edit) == [left] && review.samples.isEmpty && review.confirmed.isEmpty)
        precondition(review.groups.flatMap(\.members).map(\.detection) == [c] && review.candidates.isEmpty)
        precondition(review.pending.first?.evidence == "框内多张脸 · 检测到 2 张可能匹配的人脸",
                     "只统计此人物框的匹配，保留其余人脸组")
    }

    let right = try db.savePerson(Occurrence(frame: frame, box: [0.28,0,0.6,1], role: .secondary), on: shot)
    _ = try db.savePerson(Occurrence(frame: frame, box: [0,0.7,0.2,1], role: .background), on: shot)
    _ = try db.savePerson(Occurrence(frame: frame, box: [0.8,0.7,1,1], role: .ignored), on: shot)
    try index.analyzeFaces(shot, access: access, detect: { _ in [c, b] }, authorized: { true })
    let overlap = try Ratings(db.url).reviewQueue([shot, shot], access: access)
    let rows = overlap.items(.low)
    precondition(Set(rows.compactMap { $0.edit?.version }) == [left.version, right.version] && rows.count == 2)
    precondition(Set(overlap.items(.relocation).compactMap { $0.relocation?.id }) == [left.id, right.id])
    precondition(rows.allSatisfy {
        $0.evidence.first == "人物框重叠 · 同一个人脸检测框匹配 2 个人物框" && $0.member == nil && $0.candidate == nil
    }, "同一张检测人脸匹配多框时，每位拍摄主体分别复核")
    precondition(overlap.items(.unnamed).compactMap { $0.member?.detection } == [c])

    try index.analyzeFaces(shot, access: access, detect: { _ in [b, a, c] }, authorized: { true })
    let mixed = try db.faceReview([shot], access: access)
    let evidence = mixed.pending.first { $0.id == left.id }!.evidence
    precondition(evidence.contains("框内多张脸") && evidence.contains("人物框重叠") && evidence.contains("其中 1"),
                 "同一人的两种歧义应同时可见")
    precondition(mixed.pending.first { $0.id == right.id }?.edit == right &&
                 mixed.groups.flatMap(\.members).map(\.detection) == [c] && mixed.samples.isEmpty)
    let names = [model.id.uuidString: "青雨"]
    func find(_ query: String) -> Set<UUID> {
        Set(mixed.searchPending(query, names: names).map(\.id))
    }
    precondition(find("  合照.JPG ") == [left.id, right.id] && find("青雨") == [left.id])
    precondition(find("框内多张脸") == [left.id] && find("人物框重叠") == [left.id, right.id])
    precondition(find("未命名") == [right.id] && find("无此人").isEmpty && find(" ").count == 2)
    precondition(mixed.search("合照").map(\.anchor.detection) == [c])

    let selected = mixed.searchPending("青雨", names: names)[0]
    let target = try db.reviewPerson(for: selected, access: access)
    precondition(target == left && target.person?.pose?.tags == ["举手"] &&
                 target.person?.colors?.hair == ["银"] && target.person?.model == model.id.uuidString)
    func cannotOpen(_ item: FaceRelocation, with policy: AnalysisAccess) {
        do {
            _ = try db.reviewPerson(for: item, access: policy)
            preconditionFailure("人物、画面、授权或定位结果已改变，不能按旧记录打开")
        } catch {}
    }
    let excluded = AnalysisAccess(folders: [base.path])
    let revoked = AnalysisAccess(folders: [], token: "obsolete")
    for policy in [excluded, revoked] {
        cannotOpen(selected, with: policy)
        let hidden = try db.faceReview([shot], access: policy)
        precondition(hidden.coverage == 0 && hidden.pending.isEmpty && hidden.groups.isEmpty)
    }
    try index.analyzeFaces(shot, access: access, detect: { _ in [c, a] }, authorized: { true })
    cannotOpen(selected, with: access)
    let resolved = try db.faceReview([shot], access: access)
    precondition(resolved.confirmed.first?.edit == left && resolved.pending.map(\.edit) == [right])
    let pending = resolved.pending[0]
    let other = try db.reviewPerson(for: pending, access: access)
    precondition(other == right && other.person?.model == "")
    var otherValue = right.person!
    otherValue.session = "晚场"
    _ = try db.savePerson(otherValue, on: shot, replacing: right)
    cannotOpen(pending, with: access)

    let latest = try db.faceReview([shot], access: access).pending[0]
    let copy = base.appendingPathComponent("另存.jpg")
    try jpg.write(to: copy)
    let duplicate = assemble([["", copy.lastPathComponent]], root: base.path)[0].identified(nil)
    let pixels = CGContext(data: nil, width: 80, height: 80, bitsPerComponent: 8, bytesPerRow: 320,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let dest = CGImageDestinationCreateWithURL(file as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, pixels.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(dest))
    cannotOpen(latest, with: access)
    let changed = shot.identified(nil)
    try index.analyzeFaces(changed, access: access, detect: { _ in [a] }, authorized: { true })
    let fresh = try db.faceReview([changed], access: access)
    precondition(fresh.pending.isEmpty && fresh.confirmed.isEmpty && fresh.groups.first?.anchor.edit == nil)
    let remaining = try db.reviewQueue([shot, duplicate], access: access).items(.low)
    precondition(remaining.count == 1 && remaining[0].edit == latest.edit &&
                 remaining[0].shot.id == duplicate.id, "复核必须打开仍可核验的副本")
    let existing = try db.reviewPerson(for: remaining[0].relocation!, access: access)
    precondition(existing == latest.edit)
    print("PASS · per-person face relocation, overlap evidence, review filters and verified original selection")
}

// Build the previous release's two-column BLOB table, including an interrupted
// mixed-version upgrade. The old caller reuses INSERT OR REPLACE on the same file.
private func checkFaceUpgrade(_ base: URL, jpg: Data) throws {
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let policy = AnalysisAccess(folders: [])
    let photos = try ["old.jpg", "current.jpg"].enumerated().map { n, filename in
        try (jpg + Data([UInt8(n)])).write(to: base.appendingPathComponent(filename))
        return assemble([["", filename]], root: base.path)[0].identified(nil)
    }
    let old = photos[0], current = photos[1]
    let source = old.frameVersion!, live = current.frameVersion!
    let version = "SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"
    let legacy = "YuNet-2023mar-SFace-2021dec-sRGB2560-960-v1"
    let path = base.appendingPathComponent(SemanticIndex.namespace + ".sqlite")
    var handle: OpaquePointer?
    guard sqlite3_open(path.path, &handle) == SQLITE_OK else { throw fault("测试索引创建失败") }
    defer { sqlite3_close(handle) }
    func install(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw fault("旧库测试夹具写入失败") }
    }
    try install("""
        CREATE TABLE face_sample(source TEXT NOT NULL, member TEXT PRIMARY KEY);
        CREATE INDEX sample_source ON face_sample(source);
        CREATE TABLE face_frame(source TEXT PRIMARY KEY, payload BLOB NOT NULL);
        CREATE TABLE pose_frame(source TEXT PRIMARY KEY, payload BLOB NOT NULL);
        INSERT INTO pose_frame VALUES ('other',X'00');
        """)
    func write(_ source: String, _ model: String, _ dimensions: Int) throws {
        var vector = [Float](repeating: 0, count: dimensions)
        vector[0] = 1
        let detection = FaceDetection(box: [0.1,0.1,0.3,0.4], eyes: [[0.16,0.2],[0.24,0.2]],
                                      confidence: 0.98, vector: vector)
        let visual = try policy.verifiedInput(source == live ? current : old).version
        let frame = FaceFrame(source: source, model: model, visual: visual, detections: [detection])
        let data = try JSONEncoder().encode(frame)
        let hex = data.map { String(format: "%02x", $0) }.joined()
        try install("INSERT OR REPLACE INTO face_frame VALUES ('\(source)',X'\(hex)')")
    }
    let model = try db.saveProfile(ModelProfile(cn: "旧样本"))
    let approved = Occurrence(frame: db.annotationFrame(old)!, box: [0.1,0.1,0.3,0.4], role: .primary,
                              model: model.id.uuidString, look: "已确认")
    let edit = try db.savePerson(approved, on: old)
    try db.set(old.id, 4)
    let originalKey = hashName(legacy + hashName(approved.frame + String(describing: approved.box)) + edit.version.uuidString)
    try install("INSERT INTO face_sample VALUES ('\(source)','\(originalKey)')")
    try write(source, legacy, 128)
    try write(live, version, 512)
    try install("INSERT INTO face_frame VALUES ('invalid',X'00')")
    // Aborting a delete must also roll back any migration marker or guard.
    try install("""
        CREATE TRIGGER test_interrupt BEFORE DELETE ON face_frame WHEN OLD.source='invalid'
        BEGIN SELECT RAISE(ABORT,'interrupt'); END;
        """)
    guard (try? SemanticIndex(directory: base)) == nil else { throw fault("中断升级不能启用索引") }
    try install("DROP TRIGGER test_interrupt")
    let index = try SemanticIndex(directory: base)
    guard try index.faceSources(flag: StopFlag()) == [live],
          try index.faceFrame(on: current, access: policy)?.detections.first?.vector.count == 512,
          try index.faceFrame(on: old, access: policy) == nil,
          try index.poseSources(flag: StopFlag()) == ["other"]
    else { throw fault("升级须仅清除旧人脸特征，保留新版和无关模块") }
    let reopened = try Ratings(db.url)
    guard (try? write(live, legacy, 128)) == nil,
          (try? install("UPDATE face_frame SET payload=X'00'")) == nil,
          try SemanticIndex(directory: base).faceSources(flag: StopFlag()) == [live],
          try index.faceSampleSources(flag: StopFlag()) == [source],
          try db.faceReview(photos, access: policy).samples.isEmpty,
          try reopened.people(on: old) == [edit], try reopened.profiles() == [model], reopened.stars[old.id] == 4
    else { throw fault("旧程序重写、重复打开或缺少新版特征均不可更改人工数据与新帧") }

    let moved = face(0.11)
    // Realistic wrong shapes, inconsistent cardinality and out-of-range
    // outputs must fail the complete frame, never partially update a hit.
    func malformed(_ vector: [Float]) -> FaceDetection {
        FaceDetection(box: moved.box, eyes: moved.eyes, confidence: moved.confidence, vector: vector)
    }
    for bad in [[malformed(Array(moved.vector.prefix(128)))],
                [malformed([1.0002] + Array(moved.vector.dropFirst()))],
                [malformed([.infinity] + Array(moved.vector.dropFirst()))],
                [malformed(Array(repeating: 0, count: 512))],
                Array(repeating: moved, count: 65)] {
        var review = FaceReview()
        review.add(bad, on: current, frame: live, people: [])
        guard review.groups.isEmpty else { throw fault("无效特征不可进入本机候选或参与聚类") }
        let attempt: Void? = try? index.analyzeFaces(current, access: policy, detect: { _ in bad }, authorized: { true })
        guard attempt == nil,
              try index.faceFrame(on: current, access: policy)?.detections.first?.box == approved.box
        else { throw fault("违规人脸帧不可覆盖 512 维新结果") }
    }
    try index.analyzeFaces(old, access: policy, detect: { _ in [moved] }, authorized: { true })
    let refreshed = try db.faceReview(photos, access: policy)
    guard refreshed.samples.map(\.detection) == [moved], refreshed.samples.first?.edit == edit,
          refreshed.candidates.map(\.model) == [model.id], try db.people(on: current).isEmpty
    else { throw fault("原样本在唯一重新定位后应仅用新特征提供建议") }

    let other = face(0.7, axis: 1)
    try index.analyzeFaces(old, access: policy, detect: { _ in [other] }, authorized: { true })
    let changed = try db.faceReview(photos, access: policy)
    guard changed.samples.isEmpty, changed.pending.map(\.edit) == [edit], try index.faceSampleSources(flag: StopFlag()) == [source]
    else { throw fault("重新取特征不能改用另一个人或删除旧标记") }
    try index.analyzeFaces(old, access: policy, detect: { _ in [other, moved] }, authorized: { true })
    let recovered = try db.faceReview(photos, access: policy)
    guard let sample = recovered.samples.first, sample.detection == moved else { throw fault("顺序不能影响样本") }
    try db.setFaceSample(sample, enabled: false, access: policy)
    guard try index.faceSampleSources(flag: StopFlag()).isEmpty, try db.faceReview(photos, access: policy).samples.isEmpty
    else { throw fault("移除原样本应永久撤回原来的授权标记") }
}
