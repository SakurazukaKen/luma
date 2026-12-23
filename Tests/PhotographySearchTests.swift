import Foundation
import ImageIO

func checkPhotographySearch(_ base: URL, jpg: Data) throws {
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let index = try SemanticIndex(directory: base)
    let access = AnalysisAccess(folders: [])
    // 200 × 100, 48 pixels/metre. A fixed torso, arms up or down.
    var sequence = UInt8(0)
    func photo(_ name: String, x: Double, raised: Bool, yaw: Double = 0, hidden: Bool = false,
               image: Data? = nil, noHead: Bool = false, bent: Bool = false) throws -> Shot {
        sequence += 1
        let file = base.appendingPathComponent(name + ".jpg")
        try ((image ?? jpg) + Data([sequence])).write(to: file)
        let shot = assemble([["", file.lastPathComponent]], root: base.path)[0].identified(nil)
        let box = [x-0.10,0.01,x+0.10,0.99]
        _ = try db.savePerson(Occurrence(frame: db.annotationFrame(shot)!, box: box, role: .primary), on: shot)
        var pose = PoseDetection(joints: [:], aspect: 2)
        func joint(_ key: String, _ dx: Double, _ y: Double) {
            pose.joints[key] = PosePoint(x: x + dx * cos(yaw) * 0.24, y: 0.54 - y * 0.48, confidence: 1)
        }
        joint("nose", 0, 0.715)
        for (side, sign) in [("left",1.0),("right",-1.0)] {
            joint(side+"Shoulder", sign*0.18, 0.52)
            joint(side+"Elbow", sign*0.18, raised ? 0.82 : 0.22)
            joint(side+"Wrist", sign*0.18, bent ? 0.92 : raised ? 1.08 : -0.04)
            joint(side+"Hip", sign*0.105, 0)
            joint(side+"Knee", sign*0.105, -0.425)
            joint(side+"Ankle", sign*0.105, -0.845)
        }
        if noHead { pose.joints["nose"] = nil }
        if hidden { pose.joints["leftWrist"] = nil }
        try index.analyzePoses(shot, access: access, photography: true, detect: { _ in [pose] }, authorized: { true })
        return shot
    }
    let reference = try photo("reference", x: 0.25, raised: true)
    let sameFrame = try photo("down", x: 0.25, raised: false)
    let shifted = try photo("shifted", x: 0.75, raised: true)
    let model = URL(fileURLWithPath: "deploy/web/pose-model.js")
    var search = PhotographySearch(mode: .composition)
    let results = try search.rank(.photo(reference), in: [shifted,sameFrame,reference], db: db, access: access, model: model)
    precondition(results.hits.map { $0.shot.stem } == ["down","shifted"])
    let turned = try photo("turned", x: 0.75, raised: true, yaw: 1.1)
    let hidden = try photo("hidden", x: 0.25, raised: true, hidden: true)
    let candidates = [sameFrame,hidden,turned]
    search.mode = .motion
    let actions = try search.rank(.photo(reference), in: candidates, db: db, access: access, model: model)
    precondition(actions.hits.map { $0.shot.stem } == ["turned","hidden","down"])
    precondition(actions.hits[1].basis.contains("7/8"))
    search.motionDegrees = 10
    let exact = try search.rank(.photo(reference), in: candidates, db: db, access: access, model: model)
    precondition(exact.hits.map { $0.shot.stem } == ["turned"])
    search = PhotographySearch(mode: .camera)
    let unknown = try photo("unknown", x: 0.25, raised: true, noHead: true)
    let views = try search.rank(.photo(reference), in: [turned,shifted,unknown], db: db, access: access, model: model)
    precondition(views.hits.last?.shot.stem == "turned")
    precondition(views.hits[0].details.contains("俯仰未知"))
    search.framingSteps = 0
    let framed = try search.rank(.photo(reference), in: [shifted,unknown], db: db, access: access, model: model)
    precondition(framed.hits.map { $0.shot.stem } == ["shifted"])
    search.cameraSteps = 1
    let strict = try search.rank(.photo(reference), in: [shifted], db: db, access: access, model: model)
    precondition(strict.hits.isEmpty, "严格机位不能放过未知俯仰")
    func backdrop(_ spread: Double) -> Data {
        let ctx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 800,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        ctx.setStrokeColor(gray: 0, alpha: 1)
        ctx.setLineWidth(4)
        for x in [-65.0,-25,25,65] {
            ctx.move(to: CGPoint(x: 100 + x*(1-spread), y: 95))
            ctx.addLine(to: CGPoint(x: 100 + x*(1+spread), y: 5))
        }
        ctx.strokePath()
        let data = NSMutableData()
        let output = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(output, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(output))
        return data as Data
    }
    let level = try photo("level", x: 0.25, raised: false, image: backdrop(0))
    let low = try photo("low", x: 0.25, raised: false, image: backdrop(0.10))
    let lowSide = try photo("side", x: 0.25, raised: true, yaw: 1.1, image: backdrop(0.10))
    let adjusted = try search.rank(.photo(low), in: [level,lowSide,unknown], db: db, access: access, model: model)
    precondition(Set(adjusted.hits.map { $0.shot.stem }) == ["level","side"])
    search.cameraSteps = 0
    let tight = try search.rank(.photo(low), in: [level,lowSide,unknown], db: db, access: access, model: model)
    precondition(tight.hits.isEmpty)
    let temporary = base.appendingPathComponent("reference-only.jpg")
    let image = backdrop(0)
    try image.write(to: temporary)
    search = PhotographySearch(mode: .light)
    let light = try search.rank(.temporary(temporary), in: [shifted,level], db: db, access: access, model: model)
    precondition(light.hits.map { $0.shot.stem } == ["level","shifted"])
    let temp = assemble([["",temporary.lastPathComponent]], root: base.path)[0].identified(nil)
    let saved = try index.poseFrame(on: temp, access: access)
    precondition(saved == nil && (try? Data(contentsOf: temporary)) == image)
    for denied in [AnalysisAccess(folders: [base.path]), AnalysisAccess(folders: [], deleted: [temp.id: [:]])] {
        let rejected = try? search.rank(.temporary(temporary), in: [], db: db, access: denied, model: model)
        precondition(rejected == nil, "临时参考不绕过删除和排除")
    }
    // Two edits with identical XY projection but opposite depth.
    func edit(_ z: Double) -> CustomPose {
        var points: [String: [Double]] = ["root":[0,0,0], "centerShoulder":[0,0.52,0], "centerHead":[0,0.715,0]]
        for (side, sign) in [("left",1.0),("right",-1.0)] {
            points[side+"Shoulder"] = [sign*0.18,0.52,0]
            points[side+"Elbow"] = [sign*0.18,0.82,0]
            points[side+"Wrist"] = [sign*0.18,0.92,z]
            points[side+"Hip"] = [sign*0.105,0,0]
            points[side+"Knee"] = [sign*0.105,-0.425,0]
            points[side+"Ankle"] = [sign*0.105,-0.845,0]
        }
        return CustomPose(name: "手腕", snapshot: .init(initial: points, body: points,
            sources: points.mapValues { _ in "demo" }, evidence: [:], manual: ["leftWrist","rightWrist"], mirrored: false))
    }
    let bent = try photo("bent", x: 0.25, raised: true, bent: true)
    search = PhotographySearch(mode: .motion, motionDegrees: 10)
    let toward = try search.rank(.custom(edit(0.24)), in: [bent], db: db, access: access, model: model)
    let away = try search.rank(.custom(edit(-0.24)), in: [bent], db: db, access: access, model: model)
    precondition(toward.hits.count == 1 && away.hits.isEmpty)
    let filtered = try search.rank(.custom(edit(0.24)), in: [bent], db: db, access: access, model: model,
                                   include: { _, subject in subject != toward.hits.first?.subject?.id })
    let savedPoses = try db.customPoses()
    precondition(filtered.hits.isEmpty && savedPoses.isEmpty)
    let missing = assemble([[""] + (1...1500).map { "pending-\($0).jpg" }], root: base.path)
    let revoked = AnalysisAccess(folders: [], deleted: [shifted.id: [shifted.frameVersion!: 1]])
    let sparse = try search.rank(.custom(edit(0.24)), in: missing + [shifted, bent], db: db, access: revoked, model: model)
    precondition(sparse.eligible == 1501 && sparse.analyzed == 1 && sparse.hits.map { $0.shot.stem } == ["bent"])
    // The costume and pose must belong to the same person, even in a group shot.
    try db.cosLibrary.importJSON(Data("""
    [{"type":"角色","id":"blue","name":"蓝","aliases":["天空"]},
     {"type":"角色","id":"red","name":"红"},
     {"type":"服装","id":"winter","name":"冬装","links":["blue"],"style":"私设"}]
    """.utf8))
    let library = [bent, shifted, sameFrame, level]
    try db.index(library, receipts: [:])
    for shot in library {
        try db.set(shot, shot.id == shifted.id ? 3 : 4)
        if shot.id != level.id { try db.mark(shot, "tag:道具：剑", true) }
        let subject = try db.people(on: shot)[0]
        var person = subject.person!
        person.cos = CosSelection(character: "blue", costume: "winter")
        _ = try db.savePerson(person, on: shot, replacing: subject)
    }
    let second = try db.savePerson(Occurrence(frame: db.annotationFrame(sameFrame)!, box: [0.5,0,1,1],
                                             role: .secondary, cos: CosSelection(character: "red")), on: sameFrame)
    try db.confirmPoseTags(["举左手"], for: second, on: sameFrame)
    var filter = PoseReferenceLibrary(character: "天空", costume: "冬装", prop: "剑", tag: "举左手")
    let references = try filter.search(in: library, db: db, access: access, model: model)
    let ordinaryExcluded = try filter.search(in: library, db: db, access: access, model: model, excluded: [base.path])
    precondition(ordinaryExcluded.isEmpty)
    precondition(references.map { $0.shot.stem } == ["bent"])
    filter.tag = ""
    let standing = try filter.search(in: library, db: db, access: access, model: model)
    precondition(Set(standing.map { $0.shot.stem }) == ["bent","down"])
    filter.character = "红"
    let crossed = try filter.search(in: library, db: db, access: access, model: model)
    precondition(crossed.isEmpty)

    let query = PoseReferenceLibrary(character: "蓝", costume: "冬装", prop: "剑", tag: "扶帽")
    let decision = try db.confirmPoseTags(["坐姿", "扶帽"], for: references[0].edit, on: bent, sharing: true)
    let manual = try query.search(in: library, db: Ratings(db.url), access: access, model: model)
    precondition(manual.map(\.edit) == [decision] && manual[0].manual && manual[0].tags == ["坐姿", "扶帽"])

    // An edited target orders real photographs without changing the recorded measurements.
    let original = try db.subjectPoses(on: bent, access: access)[0]
    let modified = edit(0.24)
    try db.savePose(modified)
    filter.character = "蓝"
    filter.target = try db.customPoses()[0]
    filter.motionDegrees = 10
    let matches = try filter.search(in: library, db: Ratings(db.url), access: access, model: model)
    precondition(matches.map { $0.shot.stem } == ["bent"])
    precondition(matches[0].details.contains("左侧") && matches[0].details.contains("人物前方"))
    let unchanged = try db.subjectPoses(on: bent, access: access)[0]
    precondition(unchanged.estimate == original.estimate && unchanged.preferenceTags == original.preferenceTags)
    precondition(db.knownStars(bent) == 4)
    filter.target = edit(-0.24)
    let reversed = try filter.search(in: library, db: db, access: access, model: model)
    precondition(reversed.isEmpty)

    // The demo payload contains only the normalized mannequin and its provenance.
    let demo = try matches[0].demonstration(db: db, access: access, model: model)
    let snapshot = demo.snapshot
    // The viewer can ship the mesh separately or prepend it to the script.
    // Both forms must fit the same normalized pose without rendering it.
    let mesh = model.deletingLastPathComponent().appendingPathComponent("pose-female.js")
    let bundled = base.appendingPathComponent("pose-model.js")
    try (Data(contentsOf: mesh) + Data([10]) + Data(contentsOf: model)).write(to: bundled)
    let embedded = try matches[0].demonstration(db: db, access: access, model: bundled)
    precondition(embedded.snapshot == snapshot)
    precondition(snapshot.initial == snapshot.body && snapshot.manual.isEmpty && !snapshot.mirrored)
    precondition(snapshot.sources["leftWrist"] == "original" && snapshot.body["leftWrist"]![1] > 0.9)
    let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as! [String: Any]
    precondition(Set(payload.keys) == ["body","initial","sources","evidence","manual","mirrored"])
    filter.target = modified
    for denied in [AnalysisAccess(folders: [base.path]),
                   AnalysisAccess(folders: [], deleted: [bent.id: [bent.frameVersion!: 1]])] {
        let blocked = try? matches[0].demonstration(db: db, access: denied, model: model)
        let list = try filter.search(in: [bent], db: db, access: denied, model: model)
        precondition(blocked == nil && list.isEmpty)
    }

    let stale = try? search.rank(.photo(reference), in: [shifted], db: db, access: access, model: model,
                                 include: { _,_ in try AnalysisLifecycle(directory: base).clear(); return true })
    let cleared = try? matches[0].demonstration(db: db, access: access, model: model)
    precondition(cleared == nil)
    precondition(stale == nil, "检索途中主动清除不能重新发布旧命中")
    let retained = try Ratings(db.url).subjectPoses(on: bent, access: access)
    precondition(retained.first?.manualTags == ["坐姿", "扶帽"] && retained.first?.estimate == nil)
}
