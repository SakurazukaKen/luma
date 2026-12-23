import Foundation
import ImageIO

func checkComparison(_ base: URL) throws {
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    let ctx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 800,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let image = ctx.makeImage()!
    var shots = [Shot]()
    for i in 0...101 {
        let name = "\(i).jpg"
        let url = base.appendingPathComponent(name)
        let output = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        let seconds = i < 100 ? i / 10 : 30 + (i - 100) * 10
        CGImageDestinationAddImage(output, image, [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "A"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifFocalLength: 85,
                kCGImagePropertyExifDateTimeOriginal: String(format: "2025:01:01 12:00:%02d", seconds)]
        ] as CFDictionary)
        precondition(CGImageDestinationFinalize(output))
        try (Data(contentsOf: url) + Data([UInt8(i)])).write(to: url)
        shots.append(assemble([["",name]], root: base.path)[0].identified(nil))
    }
    try db.index(shots, receipts: [:])
    try db.apply(db.change(shots[1], to: 2))
    try db.apply(db.change(shots[55], to: 5))
    try db.apply(db.change(shots[100], to: 3))
    let scope = PreferenceScope(photos: shots + [shots[55]], db: db)
    let burst = try scope.report(threshold: 4, unit: .burst)
    precondition(burst.summary.total == 3 && burst.summary.rated == 2 && burst.summary.high == 1)
    let row = burst.groups[0]
    precondition(row.representative == 55 && row.highIndices == [55] && row.indices.count == 102)
    print("PASS · long burst contributes one best score and retains the full drilldown")

    for i in [1, 55, 100, 101] {
        let person = Occurrence(frame: db.annotationFrame(shots[i])!, box: [0.1,0.08,0.4,0.95], role: .primary,
                                session: i < 100 ? "晨光" : i == 100 ? "夕阳" : "夜景")
        _ = try db.savePerson(person, on: shots[i])
    }
    let sessions = try PreferenceScope(photos: shots, db: db).report(threshold: 4, unit: .session)
    precondition(sessions.effectiveSessions == 2 && sessions.summary.total == 4)
    precondition(sessions.groups.count == 3 && sessions.omitted == 98)
    let morning = sessions.groups.first { $0.key.title == "晨光" }!
    precondition(morning.counts.histogram == [0, 1, 0, 0, 1] && morning.counts.rate.value == 0.5)
    precondition(morning.counts.warning != nil && morning.representative == 55)
    let night = sessions.groups.first { $0.key.title == "夜景" }!
    precondition(night.counts.rate.value == nil && night.counts.coverage.value == 0)
    print("PASS · confirmed sessions retain ordinal distributions and distinguish unrated sessions")

    let model = try db.saveProfile(ModelProfile(cn: "青"))
    try db.cosLibrary.add(CosEntry(id: "rain", type: .character, name: "雨"))
    let index = try SemanticIndex(directory: base)
    let access = AnalysisAccess(folders: [])
    for i in [1, 55, 100] {
        let shot = shots[i]
        let edit = try db.people(on: shot)[0]
        var person = edit.person!
        person.model = model.id.uuidString
        person.cos = CosSelection(character: "rain")
        _ = try db.savePerson(person, on: shot, replacing: edit)
        if i == 1 {
            let second = try db.savePerson(Occurrence(frame: person.frame, box: [0.6,0.1,0.9,0.97], role: .secondary),
                                           on: shot)
            try db.confirmPoseTags(["坐姿"], for: second, on: shot)
        }
        let body = PoseDetection(joints: [
            "leftShoulder": PosePoint(x: 0.33, y: 0.3, confidence: 0.96),
            "rightShoulder": PosePoint(x: 0.17, y: 0.3, confidence: 0.93),
            "leftWrist": PosePoint(x: 0.35, y: 0.15, confidence: i == 100 ? 0.4 : 0.94),
            "leftHip": PosePoint(x: 0.30, y: 0.5, confidence: 0.9),
            "leftAnkle": PosePoint(x: 0.30, y: 0.9, confidence: 0.89)
        ])
        try index.analyzePoses(shot, access: access, photography: true, detect: { _ in [body] }, authorized: { true })
    }
    let library = PreferenceScope(photos: shots, db: db, access: access)
    let poses = try library.report(threshold: 4, by: .pose)
    precondition(poses.summary.total == 1 && poses.groups.first?.key.title == "举左手")
    precondition(poses.groups[0].indices == [55], "合照和低可信动作不能作为个人动作评分")
    var filters: [PreferenceKey] = [.focal(85), .year("2025"), poses.groups[0].key]
    for (axis, title) in [(PreferenceAxis.model,"青"),(.character,"雨"),(.composition,"左侧"),(.light,"明暗方向不明显")] {
        let result = try library.report(threshold: 4, by: axis, filters: filters)
        precondition(result.summary.total == 1 && result.groups.first?.key.title == title)
        filters.append(result.groups[0].key)
    }
    let pitch = try library.report(threshold: 4, by: .angle, filters: filters)
    precondition(pitch.summary.total == 0, "无可靠机位时不能假定平拍")
    try db.mark(shots[55], "tag:机位：仰拍", true)
    let confirmed = try library.report(threshold: 4, by: .angle, filters: filters)
    precondition(confirmed.groups.first?.key.title == "仰拍")
    let hidden = PreferenceScope(photos: shots, db: db, access: AnalysisAccess(folders: [base.path]))
    let excluded = try hidden.report(threshold: 4, by: .pose)
    precondition(excluded.summary.total == 0)
    print("PASS · combined facets accept only confirmed, authorized, single-subject evidence for poses")
    let selection = try library.mannequin(on: shots[55])
    let message = try selection.comparison.message(in: db, on: shots[55], selected: selection.edit.id)
    precondition(message.count == 1 && message.joints["leftWrist"]?.visibility == "visible")
    precondition((try? hidden.mannequin(on: shots[55])) == nil)
    try AnalysisLifecycle(directory: base).clear()
    precondition((try? library.mannequin(on: shots[55])) == nil)
    let cleared = try library.report(threshold: 4, by: .pose)
    precondition(cleared.summary.total == 0)
    print("PASS · representative mannequin is revalidated after exclusion and clearing")
}
