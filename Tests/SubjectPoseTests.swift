import Foundation
import CoreGraphics

private func detected(_ x: Double, _ wristY: Double) -> PoseDetection {
    PoseDetection(joints: [
        "leftShoulder": PosePoint(x: x + 0.08, y: 0.3, confidence: 0.96),
        "rightShoulder": PosePoint(x: x - 0.08, y: 0.3, confidence: 0.93),
        "leftWrist": PosePoint(x: x + 0.1, y: wristY, confidence: 0.94),
        "leftHip": PosePoint(x: x + 0.05, y: 0.5, confidence: 0.9),
        "leftKnee": PosePoint(x: x + 0.06, y: 0.7, confidence: 0.93),
        "leftAnkle": PosePoint(x: x + 0.05, y: 0.9, confidence: 0.89)
    ])
}

func checkPoseMatching() {
    let a = detected(0.25, 0.15), b = detected(0.75, 0.6)
    let left = [0.1, 0.08, 0.4, 0.95], right = [0.6, 0.1, 0.9, 0.97]
    precondition(Set(a.tags) == ["举左手", "站姿"])
    precondition(a.facing == "近正面")
    var occluded = a
    occluded.joints["leftKnee"] = nil
    occluded.joints["leftWrist"] = PosePoint(x: 0.35, y: 0.15, confidence: 0.4)
    let output = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(occluded)) as! [String: Any]
    let joints = output["joints"] as! [String: [String: Any]]
    precondition(joints["leftWrist"]?["visibility"] as? String == "unknown")
    precondition(joints["leftKnee"] == nil)
    precondition(occluded.tags == ["举左手"] && occluded.preferenceTags.isEmpty)
    precondition(occluded.joints["leftWrist"]?.visibility == "unknown")
    precondition(a.joints["leftWrist"]?.visibility == "visible")
    for order in [[a,b], [b,a]] {
        let pair = PoseDetection.matched(order, to: [left,right], width: 1800, height: 1200)
        precondition(pair == [a,b])
        let ambiguous = PoseDetection.matched(order, to: [left,left,right], width: 1800, height: 1200)
        precondition(ambiguous == [nil,nil,b], "拒绝将同一检测认给两个人")
    }
}


func checkPoseVision() throws {
    let context = CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8,
        bytesPerRow: 2048, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let blank = try PoseDetection.analyze(context.makeImage()!)
    precondition(blank.isEmpty)
    let eye = CGRect(x: 0, y: 0, width: 30, height: 10)
    let mouth = CGRect(x: 30, y: 60, width: 40, height: 16)
    let face = PoseFace(confidence: 0.98, yaw: 0, pitch: 0, roll: 0,
        eyes: [(eye, 8), (eye, 9)], lips: mouth)
    precondition(face.gaze == "偏画面左" && face.actions == ["张口"])
    let cropped = PoseFace(confidence: 0.93, yaw: nil, pitch: nil, roll: nil,
        eyes: [(eye,nil)], lips: nil)
    precondition(cropped.gaze == nil && cropped.actions.isEmpty && cropped.yaw == nil)
}

func checkPhotoPose(_ base: URL, jpg: Data) throws {
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let url = base.appendingPathComponent("pair.jpg")
    try jpg.write(to: url)
    let shot = assemble([["", url.lastPathComponent]], root: base.path)[0].identified(nil)
    let access = AnalysisAccess(folders: [])
    func person(_ x: Double, _ wrist: Double) -> PoseDetection {
        var result = detected(x, wrist)
        result.joints["root"] = PosePoint(x: x, y: 0.5, confidence: 0.96)
        return result
    }
    let photo = try SemanticIndex.temporaryPoseComparison(on: shot, in: base, access: access,
        detect: { _ in [person(0.75, 0.6), person(0.25, 0.15)] }, authorized: { true })
    let choices = try photo.choices(in: db, on: shot)
    precondition(choices.count == 2 && choices.allSatisfy { $0.subject == nil && $0.message.count == 2 })
    precondition(choices[0].message.index == 0 && choices[0].message.joints["leftWrist"]?.y == 0.15)
    precondition(choices[1].message.index == 1 && choices[1].message.joints["leftWrist"]?.y == 0.6)
    let people = try db.people(on: shot)
    let bytes = try Data(contentsOf: url)
    precondition(people.isEmpty && db.value(shot) == 0 && bytes == jpg && !SemanticIndex.exists(in: base))

    let browser = Browser(db)
    browser.list = [shot]
    func open(_ comparison: PoseComparison) throws -> PosePhotoBridge {
        try PosePhotoBridge(browser: browser, shot: shot, access: access, generation: browser.analysisGeneration,
                            content: .comparison(comparison))
    }
    let bridge = try open(photo)
    precondition(bridge.handlerName == "posePhoto")
    var low = person(0.25, 0.15)
    low.joints["nose"] = PosePoint(x: 0.25, y: 0.18, confidence: 0.45)
    low.joints["leftElbow"] = PosePoint(x: 0.31, y: 0.20, confidence: 0.32)
    low.joints = low.joints.mapValues { PosePoint(x: $0.x, y: $0.y, confidence: 0.34) }
    var unreliable = low
    unreliable.joints["root"] = PosePoint(x: 0.9, y: 0.05, confidence: 0.05)
    let inferred = try SemanticIndex.temporaryPoseComparison(on: shot, in: base, access: access,
        detect: { _ in [unreliable, low] }, authorized: { true })
    let estimated = try inferred.choices(in: db, on: shot)
    precondition(estimated.count == 1 && estimated[0].message.joints["root"]?.confidence == 0.34)
    _ = try open(inferred)
    let cropped = try SemanticIndex.temporaryPoseComparison(on: shot, in: base, access: access,
        detect: { _ in [detected(0.25, 0.15)] }, authorized: { true })
    precondition((try? open(cropped)) == nil, "肩髋信息不足不能用演示动作代替")
    let bust = PoseDetection(joints: [
        "leftShoulder": PosePoint(x: 0.68, y: 0.6, confidence: 0.83),
        "rightShoulder": PosePoint(x: 0.32, y: 0.6, confidence: 0.81),
        "leftElbow": PosePoint(x: 0.76, y: 0.92, confidence: 0.67),
        "nose": PosePoint(x: 0.52, y: 0.3, confidence: 0.86)
    ])
    let closeUp = try SemanticIndex.temporaryPoseComparison(on: shot, in: base, access: access,
        detect: { _ in [bust] }, authorized: { true })
    let partial = try closeUp.choices(in: db, on: shot)
    precondition(partial.count == 1 && !partial[0].hasTorso && partial[0].message.joints == bust.joints)
    _ = try open(closeUp)
    let profile = PoseDetection(joints: [
        "leftShoulder": PosePoint(x: 0.59, y: 0.45, confidence: 0.44),
        "rightShoulder": PosePoint(x: 0.56, y: 0.51, confidence: 0.72),
        "rightElbow": PosePoint(x: 0.59, y: 0.94, confidence: 0.59),
        "nose": PosePoint(x: 0.61, y: 0.23, confidence: 0.9)
    ])
    let sideView = try SemanticIndex.temporaryPoseComparison(on: shot, in: base, access: access,
        detect: { _ in [profile] }, authorized: { true })
    let side = try sideView.choices(in: db, on: shot)
    precondition(side.count == 1 && side[0].message.joints == profile.joints)
    browser.list = []
    precondition((try? open(photo)) == nil, "离开当前照片后不能打开旧结果")
    browser.list = [shot]
    browser.localAIExcluded = [shot.folder]
    browser.showPhotoPose()
    precondition(!browser.convertingPose && browser.notice.contains("排除"))

    let frame = db.annotationFrame(shot)!
    let left = Occurrence(frame: frame, box: [0.1,0.08,0.4,0.95], role: .primary)
    let subject = try db.savePerson(left, on: shot)
    let paired = try photo.choices(in: db, on: shot)
    precondition(paired[0].message.subjectBox == left.box && paired[1].message.subjectBox == nil)
    precondition(paired.map(\.subject) == [subject.id, nil], "只把唯一匹配的角色交给白模")
    _ = try db.savePerson(left, on: shot)
    _ = try db.savePerson(Occurrence(frame: frame, box: [0.6,0.1,0.9,0.97], role: .ignored), on: shot)
    let ambiguous = try photo.choices(in: db, on: shot)
    precondition(ambiguous.map(\.subject) == [nil], "重叠框不能猜身份，已忽略的人不能重新出现")

    func compare(_ policy: AnalysisAccess, duringDetection action: @escaping () throws -> Void = {}) throws -> PoseComparison {
        try SemanticIndex.temporaryPoseComparison(on: shot, in: base, access: policy, detect: { _ in
            try action()
            return [person(0.25, 0.15)]
        }, authorized: { true })
    }
    precondition((try? compare(AnalysisAccess(folders: [base.path]))) == nil)
    precondition((try? compare(AnalysisAccess(folders: [], token: "expired"))) == nil)
    let index = try SemanticIndex(directory: base)
    precondition((try? compare(access) { try index.clear() }) == nil, "清除时正在识别的画面也要失效")
    precondition((try? compare(access) { try (jpg + Data([1])).write(to: url) }) == nil)
}

func checkSubjectPoses(_ base: URL, jpg: Data) throws {
    try checkPhotoPose(base.appendingPathComponent("one-shot"), jpg: jpg)
    let file = base.appendingPathComponent("ratings.sqlite")
    let db = try Ratings(file)
    let url = base.appendingPathComponent("group.jpg")
    try jpg.write(to: url)
    let photo = assemble([["", "group.jpg"]], root: base.path)[0].identified(nil)
    let frame = db.annotationFrame(photo)!
    let a = try db.savePerson(Occurrence(frame: frame, box: [0.1,0.08,0.4,0.95], role: .primary), on: photo)
    let b = try db.savePerson(Occurrence(frame: frame, box: [0.6,0.1,0.9,0.97], role: .secondary), on: photo)
    let index = try SemanticIndex(directory: base)
    let access = AnalysisAccess(folders: [])
    try index.analyzePoses(photo, access: access, detect: { _ in
        [detected(0.75, 0.6), detected(0.25, 0.15)]
    }, authorized: { true })
    let pair = try Ratings(file).subjectPoses(on: photo, access: access)
    precondition(pair.first { $0.id == a.id }?.estimate?.tags.contains("举左手") == true)
    precondition(pair.first { $0.id == b.id }?.estimate?.tags == ["站姿"])
    try db.confirmPoseTags(["坐姿", "扶帽"], for: a, on: photo)
    try db.confirmPoseTags([], for: b, on: photo)
    let confirmed = try Ratings(file).subjectPoses(on: photo, access: access)
    precondition(confirmed.first { $0.id == a.id }?.tags == ["坐姿", "扶帽"])
    precondition(confirmed.first { $0.id == b.id }?.tags == [])
    precondition(confirmed.allSatisfy { $0.preferenceTags.isEmpty }, "合照星级不能分给个人")
    let excluded = AnalysisAccess(folders: [base.path])
    let comparison = try index.poseComparison(on: photo, access: access)
    let selected = try comparison.message(in: db, on: photo, selected: a.id)
    precondition(selected.width == 200 && selected.height == 100 && selected.count == 2)
    precondition(selected.joints["leftWrist"]?.y == 0.15)
    let encoded = String(decoding: try JSONEncoder().encode(selected), as: UTF8.self)
    for secret in ["group.jpg", a.id.uuidString, "扶帽", "face", "digest"] {
        precondition(!encoded.contains(secret))
    }
    precondition((try? index.poseComparison(on: photo, access: excluded)) == nil)
    var revoked = access
    revoked.deleted[photo.id] = [photo.frameVersion!: 1]
    precondition((try? index.poseComparison(on: photo, access: revoked)) == nil)
    let approved = try index.allowsPoseOutput(on: photo, access: access, visual: comparison.frame.visual)
    precondition(approved)
    let lifecycle = AnalysisLifecycle(directory: base)
    try lifecycle.reconcile([photo], access: excluded)
    let staleOutput = try index.allowsPoseOutput(on: photo, access: access, visual: comparison.frame.visual)
    precondition(!staleOutput, "已打开的对照也不能继续另存或导出")
    let cleared = try db.subjectPoses(on: photo, access: access)
    precondition(cleared.allSatisfy { $0.estimate == nil })
    precondition(cleared.first { $0.id == a.id }?.manualTags == ["坐姿", "扶帽"])
    var moved = a.person!
    moved.box = [0,0,0.6,1]
    _ = try db.savePerson(moved, on: photo, replacing: a)
    let edited = try db.subjectPoses(on: photo, access: access)
    precondition(edited.first { $0.id == a.id }?.manualTags == nil)
    do {
        try db.confirmPoseTags(["站姿"], for: a, on: photo)
        preconditionFailure("过期的框不能覆盖新的人物")
    } catch {}
    do {
        try index.analyzePoses(photo, access: access, detect: { _ in
            try lifecycle.clear()
            return [detected(0.75, 0.6)]
        }, authorized: { true })
        preconditionFailure("清除期间完成的旧任务不能复活")
    } catch {}
    try index.analyzePoses(photo, access: access, detect: { _ in [detected(0.75, 0.6)] },
                           authorized: { true })
    let hidden = try db.subjectPoses(on: photo, access: excluded)
    precondition(hidden.allSatisfy { $0.estimate == nil })
    let changed = AnalysisAccess(folders: [], token: "new")
    let old = try db.subjectPoses(on: photo, access: changed)
    precondition(old.allSatisfy { $0.estimate == nil })
    var shared = photo
    shared.sharedDigests = ["group.jpg": photo.evidence!.digest]
    shared.evidence = PhotoEvidence(digest: photo.evidence!.digest, stamp: nil, changeSeconds: 0, changeNanos: 0)
    let mounted = try db.subjectPoses(on: shared, access: access)
    precondition(mounted.contains { $0.estimate != nil })
    // Scope controls do not erase adjacent modules or manual work.
    try index.analyzeFaces(photo, access: access, detect: { _ in [] }, authorized: { true })
    let modules = LocalAnalysis(db: db, access: access, authorized: { true })
    let before = try modules.run(.pose, .status, on: [photo, photo])
    precondition(before.covered == 1 && before.total == 1)
    let reset = try modules.run(.pose, .clear, on: [photo])
    let faces = try modules.run(.face, .status, on: [photo])
    let retained = try db.subjectPoses(on: photo, access: access)
    precondition(reset.covered == 0 && faces.covered == 1 && retained.contains { $0.manualTags == [] })
    let retry = try modules.run(.pose, .retry, on: [photo])
    precondition(retry.covered == 1 && retry.failed.isEmpty)
    let blocked = try LocalAnalysis(db: db, access: excluded, authorized: { true }).run(.pose, .clear, on: [photo])
    precondition(blocked.total == 0)
    try checkSharedPoseDecisions(db, on: photo, subject: b, excluded: excluded)
    try (jpg + Data([1])).write(to: url)
    let staleRetry = try modules.run(.pose, .retry, on: [photo])
    precondition(staleRetry.covered == 0 && staleRetry.failed.count == 1)
    let rebound = try db.subjectPoses(on: shared, access: access)
    precondition(rebound.allSatisfy { $0.estimate == nil }, "共享挂载换图后仅有旧摘要不足以绑定")

    precondition((try? index.poseComparison(on: shared, access: access)) == nil)
    let stale = try db.subjectPoses(on: photo, access: access)
    precondition(stale.allSatisfy { $0.estimate == nil }, "已换图，不能复用之前的坐标")
    let replaced = try db.subjectPoses(on: photo.identified(nil), access: access)
    precondition(replaced.isEmpty)
}

private func checkSharedPoseDecisions(_ db: Ratings, on shot: Shot, subject: PeopleEdit,
                                      excluded: AnalysisAccess) throws {
    let shared = try db.confirmPoseTags(["持剑", "坐姿"], for: subject, on: shot, sharing: true)
    let reopened = try Ratings(db.url)
    func tags() throws -> [String]? {
        try reopened.subjectPoses(on: shot, access: excluded).first { $0.id == subject.id }?.manualTags
    }
    precondition(try! tags() == ["持剑", "坐姿"], "显式共享取代本机否决，排除后仍可读取")
    precondition((try? db.confirmPoseTags([], for: subject, on: shot, sharing: true)) == nil)
    var editor = subject.person!  // an editor that only knows about roles and looks
    editor.role = .primary
    editor.look = "夏"
    let retained = try db.savePerson(editor, on: shot, replacing: shared)
    precondition(try! tags() == ["持剑", "坐姿"])
    editor.role = .ignored
    let hidden = try db.savePerson(editor, on: shot, replacing: retained)
    precondition((try? db.confirmPoseTags([], for: hidden, on: shot, sharing: true)) == nil)
    editor.role = .secondary
    let visible = try db.savePerson(editor, on: shot, replacing: hidden)
    precondition(try! tags() == ["持剑", "坐姿"])
    let rejected = try db.confirmPoseTags([], for: visible, on: shot, sharing: true)
    precondition(try! tags() == [])
    try db.confirmPoseTags(["仅本机"], for: rejected, on: shot)
    let withdrawn = try db.confirmPoseTags(nil, for: rejected, on: shot, sharing: true)
    precondition(try! tags() == ["仅本机"], "撤回共享决定不能清除仅在本机的标注")
    try db.confirmPoseTags(nil, for: withdrawn, on: shot)
    precondition(try! tags() == nil, "撤回不能复活先前仅本机的否决")
    let corrected = try db.confirmPoseTags(["站姿"], for: withdrawn, on: shot, sharing: true)
    var moved = corrected.person!
    moved.box = [0.5, 0, 1, 1]
    let shifted = try db.savePerson(moved, on: shot, replacing: corrected)
    precondition(try! tags() == nil, "新框不得带走旧框的姿势")
    precondition((try? db.confirmPoseTags([], for: corrected, on: shot, sharing: true)) == nil)
    _ = try db.savePerson(editor, on: shot, replacing: shifted)
    precondition(try! tags() == nil, "重新画回旧框也需要再次确认")
}
