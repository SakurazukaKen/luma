import AppKit
import ImageIO

func checkPreferences(_ base: URL, image: CGImage) throws {
    let folder = base.appendingPathComponent("260101")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    func write(_ name: String, _ camera: String, _ year: Int, _ focal: Double) {
        let url = folder.appendingPathComponent(name)
        let output = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(output, image, [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: camera],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifFocalLength: focal,
                kCGImagePropertyExifDateTimeOriginal: "\(year):01:02 12:00:00",
            ],
        ] as CFDictionary)
        precondition(CGImageDestinationFinalize(output))
    }
    write("Burst00.JPG", "A", 2025, 85)
    let first = folder.appendingPathComponent("Burst00.JPG")
    let jpg = try Data(contentsOf: first)
    for number in 1..<100 {
        try (jpg + Data([UInt8(number)])).write(to: folder.appendingPathComponent("Burst\(number).JPG"))
    }
    try fm.copyItem(at: first, to: folder.appendingPathComponent("BurstCopy.JPG"))
    write("Portrait1.JPG", "A", 2024, 50.5)
    write("Portrait2.JPG", "A II", 2024, 50.5)
    write("Portrait3.JPG", "A", 2025, 50.5)
    let browser = try Browser(Ratings(base.appendingPathComponent("ratings.sqlite")))
    browser.root = folder.path
    browser.auto = false
    browser.load()
    waitFor { browser.scanning == nil }
    browser.applySearch(PhotoSearch(include: [.filename("Burst")]))
    precondition(browser.list.count == 101)
    browser.rate(5)
    let summary = try browser.preferenceScope().report(threshold: 5).summary
    precondition(summary.coverage.value == 0.01 && summary.rate.value == 1)
    precondition(summary.total == 100 && summary.rated == 1 && summary.high == 1)

    browser.applySearch(PhotoSearch(include: [.filename("Portrait")]))
    for stars in [2, 4, 3] { browser.rate(stars, advance: true) }
    browser.applySearch(PhotoSearch(include: [.filename("Portrait"), .filename("Burst")], any: true))
    let scope = browser.preferenceScope()
    let report = try scope.report(threshold: 3, by: .focal)
    let portrait = report.groups.first { $0.key == .focal(50.5) }!
    precondition(portrait.counts.total == 3 && portrait.counts.rated == 3)
    precondition(portrait.share.numerator == 2 && portrait.share.denominator == 3)
    precondition(portrait.counts.rate.numerator == 2 && portrait.counts.rate.denominator == 3)
    let burst = report.groups.first { $0.key == .focal(85) }!
    precondition(burst.share.denominator == 3 && burst.counts.rate.denominator == 1)
    precondition(burst.highIndices.map { scope.photos[$0].main } == ["Burst00.JPG"])
    let four = try scope.report(threshold: 4, by: .camera, filters: [.focal(50.5)])
    let alpha = four.groups.first { $0.key == .camera("A") }!
    precondition(four.summary.total == 3 && four.summary.high == 1)
    precondition(alpha.counts.total == 2 && alpha.share.value == 0 && alpha.counts.rate.value == 0)
    let two = try scope.report(threshold: 2, by: .year, filters: [.focal(50.5), .camera("A")])
    precondition(two.summary.high == 2 && two.groups.map(\.key) == [.year("2025"), .year("2024")])

    let original = try scope.report(threshold: 2, by: .equivalent,
                                    filters: [.camera("A"), .year("2024"), .focal(50.5)])
    let unknown = original.groups.first!
    precondition(unknown.key == .equivalent(nil) && unknown.indices.count == 1)
    browser.switchMode(true)
    browser.openPreferencePhoto(scope.photos[unknown.indices[0]])
    precondition(!browser.grid && browser.current?.main == "Portrait1.JPG" && browser.photoSearch.any)
    precondition(browser.list.count == 104)
    let conflicting = try browser.db.change(browser.current!, to: 5, source: "Web")
    browser.rate(1)
    try browser.db.apply(conflicting)
    browser.applySearch(PhotoSearch(include: [.filename("Portrait1")]))
    let conflict = try browser.preferenceScope().report(threshold: 1)
    precondition(conflict.summary.total == 1 && conflict.summary.conflicts == 1)
    precondition(conflict.summary.rate.label == "暂无样本" && conflict.groups[0].share.label == "暂无样本")
    browser.rate(0)
    let cleared = try browser.preferenceScope().report(threshold: 1)
    precondition(cleared.summary.rated == 0 && cleared.summary.conflicts == 0)
    browser.applySearch(PhotoSearch(include: [.filename("missing")]))
    let empty = try browser.preferenceScope().report(threshold: 5)
    precondition(empty.summary.coverage.label == "暂无样本" && empty.groups.isEmpty)
    print("PASS · preference coverage by identity, EXIF drilldown, thresholds, rating conflicts and empty samples")
}
