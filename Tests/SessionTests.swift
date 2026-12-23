import Foundation
import ImageIO

func checkSessions(_ base: URL) throws {
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let access = AnalysisAccess(folders: [])
    let model = try db.saveProfile(ModelProfile(cn: "青"))
    let other = try db.saveProfile(ModelProfile(cn: "赤"))
    let white = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 800,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    white.setFillColor(gray: 0, alpha: 1)
    white.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
    let image = white.makeImage()!
    white.setFillColor(gray: 1, alpha: 1)
    white.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
    let times = ["12:00", "12:01", "12:40", "12:41", "12:42", "12:43", "12:44"]
    var shots = [Shot]()
    var edits = [PeopleEdit]()
    for (i, time) in times.enumerated() {
        let name = "\(i).jpg"
        let output = CGImageDestinationCreateWithURL(base.appendingPathComponent(name) as CFURL,
                                                     "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(output, i == 1 ? white.makeImage()! : image, [kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: "2025:10:06 \(time):00"
        ]] as CFDictionary)
        precondition(CGImageDestinationFinalize(output))
        let shot = assemble([["", name]], root: base.path)[0].identified(nil)
        try db.index([shot], receipts: [:])
        let person = Occurrence(frame: db.annotationFrame(shot)!, box: [0,0,0.4,1], role: .primary,
                                model: (i < 6 ? model : other).id.uuidString, look: i < 5 ? "红" : "白")
        edits.append(try db.savePerson(person, on: shot))
        try db.mark(shot, "tag:道具：" + (i < 3 ? "弓" : "剑"), true)
        try db.mark(shot, "tag:背景：" + (i < 4 ? "竹林" : "雪山"), true)
        shots.append(shot)
    }
    var sessions = try db.shootingSessions(shots.reversed() + [shots[0]], access: access)
    precondition(sessions.map { $0.frames.map { $0.shot.stem } } == [["0","1"],["2"],["3"],["4"],["5"],["6"]])
    let second = sessions[0].split(before: 1)!
    precondition(sessions[0].frames.count == 1 && second.frames.first?.shot.stem == "1")
    sessions[0].merge(second)
    sessions[0].merge(sessions[1])
    precondition(sessions[0].frames.map { $0.shot.stem } == ["0","1","2"])

    // Same outfit, no known model. The second subject is not a selection.
    let pair = shots[1]
    var unknown = edits[1].person!
    unknown.model = ""
    edits[1] = try db.savePerson(unknown, on: pair, replacing: edits[1])
    let partner = try db.savePerson(Occurrence(frame: unknown.frame, box: [0.55,0,1,1], role: .secondary,
                                              model: other.id.uuidString, look: unknown.look), on: pair)
    let index = try SemanticIndex(directory: base)
    var vector = [Float](repeating: 0, count: 512)
    vector[0] = 1
    let face = FaceDetection(box: [0.05,0.1,0.32,0.42], eyes: [[0.15,0.2],[0.24,0.2]],
                             confidence: 0.98, vector: vector)
    try index.analyzeFaces(shots[0], access: access, detect: { _ in [face] }, authorized: { true })
    try index.analyzeFaces(pair, access: access, detect: { _ in [] }, authorized: { true })
    let review = try db.shootingSessions(shots, access: access)[0]
    let plan = SessionConfirmation(name: "竹林", model: model.id.uuidString)
    let rows = review.representatives(for: plan)
    precondition(rows.map(\.kind) == [.clear, .assisted, .conflict])
    precondition(rows.map(\.id) == [edits[0].id, edits[1].id, partner.id])
    let excluded = try db.shootingSessions(shots, access: AnalysisAccess(folders: [base.path]))
    precondition(excluded.isEmpty)
    let before = try db.people(on: pair)
    precondition(before.contains(edits[1]) && before.contains(partner))

    try db.cosLibrary.add(CosEntry(id: "h", type: .character, name: "红"))
    let choice = SessionConfirmation(name: plan.name, model: plan.model, cos: .init(character: "h"))
    let selected: Set<UUID> = [edits[0].id, edits[1].id]
    try db.confirmSession(review, choice, selected: selected, access: access)
    let saved = try Ratings(db.url)
    let after = try saved.people(on: pair)
    let confirmed = after.first { $0.id == edits[1].id }!.person!
    precondition(after.contains(partner) && confirmed.cos == choice.cos && confirmed.model == plan.model)
    let names = try shots.prefix(3).map { try saved.confirmedSession(on: $0) }
    precondition(names == ["竹林","竹林",nil])
    let samples = try saved.faceReview(shots, access: access).samples
    precondition(samples.isEmpty)
    try saved.undoSession()
    let undone = try db.people(on: pair)
    let first = try db.people(on: shots[0])
    precondition(undone.contains(partner) && undone.contains { $0.person == unknown && $0.version != edits[1].version })
    precondition(first.first?.person == edits[0].person)

    let restored = try db.shootingSessions(shots, access: access)[0]
    let target = undone.first { $0.id == edits[1].id }!
    try db.rejectCos("h", for: target, on: pair)
    let rejected = try db.shootingSessions(shots, access: access)[0].representatives(for: choice)
    precondition(rejected.first { $0.id == target.id }?.kind == .conflict)
    do {
        try db.confirmSession(restored, choice, selected: selected, access: access)
        preconditionFailure("刚被否决的候选不能随场次写入")
    } catch {}
    let afterFailure = try db.people(on: shots[0])
    precondition(afterFailure == first, "前面的修改也应回滚")
    try db.rejectCos("h", for: target, on: pair, rejected: false)
    try db.confirmSession(restored, choice, selected: selected, access: access)
    let latest = try db.people(on: pair).first { $0.id == target.id }!
    var corrected = latest.person!
    corrected.look = "调整"
    _ = try db.savePerson(corrected, on: pair, replacing: latest)
    do {
        try db.undoSession()
        preconditionFailure("新的人工纠正不能被撤销覆盖")
    } catch {}
    let protected = try db.confirmedSession(on: shots[0])
    precondition(protected == "竹林")
    for shot in shots.prefix(2) {
        try db.mark(shot, "tag:背景：竹林", false)
        try index.analyzePoses(shot, access: access, photography: true, detect: { _ in [] }, authorized: { true })
    }
    let kept = try db.shootingSessions(Array(shots.prefix(2)), access: access)
    precondition(kept.count == 1, "人工确认场次优先")
    for shot in shots.prefix(2) {
        for edit in try db.people(on: shot) where edit.id != partner.id {
            var person = edit.person!
            person.session = ""
            _ = try db.savePerson(person, on: shot, replacing: edit)
        }
    }
    let contrast = try db.shootingSessions(Array(shots.prefix(2)), access: access)
    precondition(contrast.count == 2, "显著不同的框外背景应分开建议")

    let solo = shots[2]
    var masked = edits[2].person!
    masked.model = ""
    let person = try db.savePerson(masked, on: solo, replacing: edits[2])
    try index.analyzeFaces(solo, access: access, detect: { _ in [face] }, authorized: { true })
    let member = try db.faceReview([solo], access: access).groups.first!.anchor
    let prior = try db.shootingSessions([solo], access: access)[0]
    try db.correctFaces([member], action: .reject(model.id), access: access)
    let denied = try db.shootingSessions([solo], access: access)[0]
    precondition(denied.representatives(for: plan).first?.kind == .conflict)
    do {
        try db.confirmSession(prior, plan, selected: [person.id], access: access)
        preconditionFailure("不能用旧场次覆盖人脸否决")
    } catch {}
    try db.confirmSession(denied, .init(name: "未知"), selected: [person.id], access: access)
    let unchanged = try db.people(on: solo)
    precondition(unchanged.first?.person?.model == "")

    let crossed = shots[3]
    var hidden = edits[3].person!
    hidden.model = ""
    let one = try db.savePerson(hidden, on: crossed, replacing: edits[3])
    let two = try db.savePerson(Occurrence(frame: hidden.frame, box: [0.02,0.08,0.48,0.9], role: .secondary),
                                on: crossed)
    try index.analyzeFaces(crossed, access: access, detect: { _ in [face] }, authorized: { true })
    let ambiguous = try db.shootingSessions([crossed], access: access)[0]
    precondition(ambiguous.representatives(for: plan).allSatisfy { $0.kind == .assisted })
    let excludedAccess = AnalysisAccess(folders: [base.path])
    do {
        try db.confirmSession(ambiguous, plan, selected: [one.id], access: excludedAccess)
        preconditionFailure("批处理应重新核对排除范围")
    } catch {}
    do {
        try db.confirmSession(ambiguous, plan, selected: [one.id,two.id], access: access)
        preconditionFailure("同一模特不能批量绑定到合照两位人物")
    } catch {}
    let preserved = try db.people(on: crossed)
    precondition(preserved.contains(one) && preserved.contains(two))

    let again = try db.shootingSessions([solo], access: access)[0]
    let noChange = again.representatives(for: SessionConfirmation(name: "未知"))
    precondition(noChange.first?.changes == false, "已确认的相同内容不能重复计算修改范围")
}
