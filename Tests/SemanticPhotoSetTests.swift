import Foundation
import ImageIO

func checkSemanticPhotoSets(_ base: URL) throws {
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let access = AnalysisAccess(folders: [])
    let person = try db.saveProfile(ModelProfile(cn: "拍摄对象甲"))
    let other = try db.saveProfile(ModelProfile(cn: "拍摄对象乙"))

    func subject(_ name: String, _ model: PeopleEdit, look: String = "造型一",
                 session: String = "场次甲") throws -> Shot {
        let proof = PhotoEvidence(digest: name, stamp: nil, changeSeconds: -1, changeNanos: -1,
                                  capture: Capture(captured: "2025:10:06 12:00:01"))
        let shot = Shot(folder: base.path, stem: name, files: [name+".jpg"], raw: nil, jpg: name+".jpg",
                        id: base.path+"/"+name, format: "JPG", date: "20251006", evidence: proof, sharedRevision: 1)
        try db.index([shot], receipts: [:])
        _ = try db.savePerson(.init(frame: db.annotationFrame(shot)!, box: [0,0,1,1], role: .primary,
                                    model: model.id.uuidString, look: look, session: session), on: shot)
        return shot
    }

    // The first cover keeps its original position. Expansion is the ordered subset of the ranked input.
    let a = try subject("a", person)
    let b = try subject("b", person)
    let c = try subject("c", other)
    let d = try subject("d", person, look: "造型二")
    let e = try subject("e", person, session: "场次乙")
    let ranked = [b, c, a, d, e]
    let sets = try db.semanticPhotoSets(ranked, access: access)
    guard sets.map({ $0.cover.stem }) == ["b","c","d","e"],
          sets.map({ $0.photos.map(\.stem) }) == [["b","a"],["c"],["d"],["e"]]
    else { throw fault("套图封面必须按首个命中排序，异人、异造型、异场次须分开") }

    let hidden = Shot(folder: base.path+"/private", stem: a.stem, files: a.files, raw: nil, jpg: a.jpg,
                  id: base.path+"/private/a", format: a.format, date: a.date,
                  evidence: a.evidence, sharedRevision: a.sharedRevision)
    var limited = AnalysisAccess(folders: [hidden.folder])
    limited.deleted = [c.id: [c.frameVersion!: 1]]
    let visible = try db.semanticPhotoSets([hidden, b, b, c, a], access: limited)
    guard visible.count == 1, visible[0].photos.map(\.id) == [b.id, a.id]
    else { throw fault("排除与已删除副本不得占封面或进入展开结果，重复路径只保留一次") }

    let stopped = StopFlag()
    stopped.stop()
    guard (try? db.semanticPhotoSets([], access: access, flag: stopped)) == nil,
          (try? db.semanticPhotoSets([b], access: AnalysisAccess(folders: [], token: "stale"))) == nil
    else { throw fault("取消或授权已变化时不得发布套图") }

    // No confirmed person. Compare cached clear faces against a fixed anchor in capture order.
    // a→b and b→c are similar but a→c is not. The middle photo must not bridge two people.
    let index = try SemanticIndex(directory: base)
    func cached(_ id: Int, _ direction: [Float]?, minute: Int = 0) throws -> Shot {
        let name = "frame-\(id).jpg"
        let bits = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
                             space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bits.setFillColor(gray: CGFloat(id) / 10, alpha: 1)
        bits.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let out = CGImageDestinationCreateWithURL(base.appendingPathComponent(name) as CFURL,
                                                  "public.jpeg" as CFString, 1, nil)!
        let stamp = String(format: "2025:10:06 15:%02d:%02d", minute, id)
        CGImageDestinationAddImage(out, bits.makeImage()!, [kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: stamp
        ]] as CFDictionary)
        precondition(CGImageDestinationFinalize(out))
        let shot = assemble([["", name]], root: base.path)[0].identified(nil)
        try db.index([shot], receipts: [:])
        if let direction {
            var vector = [Float](repeating: 0, count: 512)
            vector[0] = direction[0]; vector[1] = direction[1]
            let face = FaceDetection(box: [0.1,0.1,0.8,0.8], eyes: [[0.2,0.2],[0.6,0.2]],
                                     confidence: 0.98, vector: vector)
            try index.analyzeFaces(shot, access: access, detect: { _ in [face] }, authorized: { true })
        }
        return shot
    }
    let first = try cached(1,[1,0]), mid = try cached(2,[0.8,0.6]), last = try cached(3,[0,1])
    let missing = try cached(4,nil), later = try cached(5,[1,0],minute: 32)
    let tentative = try db.semanticPhotoSets([mid, last, missing, first, later], access: access)
    guard tentative.map({ $0.photos.map(\.id) }) == [[mid.id, first.id],[last.id],[missing.id],[later.id]]
    else { throw fault("同一时段相似正脸可以收拢，但不得由中间帧串联异人、跨时段或猜测缺失人脸") }

    func mark(_ photo: Shot, _ hair: String, _ clothing: [String]) throws {
        let edit = try db.people(on: photo).first!
        var p = edit.person!
        p.colors = ManualColors(subject: edit.id, hair: [hair], clothing: clothing, iris: [])
        _ = try db.savePerson(p, on: photo, replacing: edit)
    }
    let f = try subject("f", person), g = try subject("g", person)
    try mark(a, "银色", ["白","黑"])
    try mark(b, "银", ["黑","白色"])
    try mark(f, "红", ["白","黑"])
    try mark(g, "银", ["蓝"])
    let colored = try db.semanticPhotoSets([b, f, a, g], access: access)
    guard colored.map({ $0.photos.map(\.stem) }) == [["b","a"],["f"],["g"]]
    else { throw fault("同一场次仍须尊重发色和衣色差异，颜色顺序和颜色后缀不影响归组") }

    // Simulate a pending revision made for another service, awaiting review.
    let unowned = try db.people(on: a).first!
    try db.peopleSQL("UPDATE people_owner SET service=? WHERE version=?", ["foreign", unowned.version.uuidString])
    guard try db.peopleNeedsReview(unowned),
          try db.semanticPhotoSets([b,a], access: access).count == 2 else {
        throw fault("待核对人物记录不能作为同人证据")
    }

    let h = try subject("h", other)
    try db.mark(c, "tag:背景：棚拍", true)
    try db.mark(h, "tag:背景：湖畔", true)
    try db.mark(mid, "tag:背景：湖畔", true)
    let reopened = try Ratings(db.url)
    guard try reopened.semanticPhotoSets([c,h,mid,first], access: access).count == 4 else {
        throw fault("人工标注场景不同，不能只按同人同场次或相似人脸归组")
    }

    let copy = Shot(folder: base.path+"/copy", stem: missing.stem, files: missing.files,
                    raw: nil, jpg: missing.jpg, id: base.path+"/copy/"+missing.stem,
                    format: missing.format, date: missing.date, evidence: missing.evidence)
    guard try db.semanticPhotoSets([missing,copy], access: access).map({ $0.photos.map(\.id) }) ==
            [[missing.id,copy.id]] else { throw fault("同一画面的多份副本不应占用多个封面") }
    try db.identities.record(PhotoCorrection(date: Date(), copy: PhotoCopy(copy)!, action: .split("independent")))
    guard try db.semanticPhotoSets([missing,copy], access: access).count == 2
    else { throw fault("手动拆分的副本不能按相同摘要并回原套图") }

    guard tentative.map(\.isFaceSuggestion) == [true, false, false, false],
          !sets[0].isFaceSuggestion, sets[0].id == b.cacheID
    else { throw fault("用人脸推测的组须和人工标注区分，单张不能显示为推测套图") }

    var remote = try cached(6,[1,0])
    let old = remote.evidence!
    remote.evidence = PhotoEvidence(digest: old.digest, stamp: nil, changeSeconds: -1, changeNanos: -1,
                                    capture: old.capture)
    remote.sharedRevision = 1
    guard try db.semanticPhotoSets([first,remote], access: access).count == 2 else {
        throw fault("仅有清单摘要时不得因分组读取整张原图来核验人脸缓存")
    }

    let near = try cached(7,[1,0])
    let selected = try db.faceReview([near], access: access).groups[0].members
    try db.correctFaces(selected, action: .split, access: access)
    guard try db.semanticPhotoSets([near,first], access: access).count == 2
    else { throw fault("人工拆分后，不能再沿相似人脸将该照片并回") }
    let two = try subject("two", person)
    let single = try subject("single", person)
    _ = try db.savePerson(.init(frame: db.annotationFrame(two)!, box: [0,0,0.4,0.7], role: .secondary,
                               model: other.id.uuidString, look: "造型一", session: "场次甲"), on: two)
    guard try db.semanticPhotoSets([two,single], access: access).count == 2
    else { throw fault("多人照不能靠其中一个人物的标注与单人照合并") }
}
