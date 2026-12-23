import AppKit
import SQLite3

if CommandLine.arguments.dropFirst().first == "--semantic-worker" { SemanticService.runWorker() }
let base = dir(CommandLine.arguments[1])
if CommandLine.arguments.count == 3, CommandLine.arguments[2] == "--semantic-profiles" {
    do { try checkSemanticRank(base) }
    catch { print(error.localizedDescription); exit(1) }
    exit(0)
}
if CommandLine.arguments.count == 5, CommandLine.arguments[2] == "--semantic-gemma560" {
    do { try checkOfflineGemma560(base, runtime: dir(CommandLine.arguments[3]), resources: dir(CommandLine.arguments[4])) }
    catch { print(error.localizedDescription); exit(1) }
    exit(0)
}
if CommandLine.arguments.count == 6, CommandLine.arguments[2] == "--semantic-large16" {
    try checkOfflineLarge16(base, runtime: dir(CommandLine.arguments[3]), resources: dir(CommandLine.arguments[4]),
                           upgrade: dir(CommandLine.arguments[5]))
    exit(0)
}
if CommandLine.arguments.count == 6, CommandLine.arguments[2] == "--semantic-models" {
    try checkModelVersions(base, runtime: dir(CommandLine.arguments[3]), resources: dir(CommandLine.arguments[4]), upgrade: dir(CommandLine.arguments[5]))
    exit(0)
}
if CommandLine.arguments.count == 5, CommandLine.arguments[2] == "--semantic" {
    try checkSemantic(base, runtime: dir(CommandLine.arguments[3]), resources: dir(CommandLine.arguments[4]))
    exit(0)
}
if CommandLine.arguments.count == 5, CommandLine.arguments[2] == "--faces" {
    try checkFaceRuntime(runtime: dir(CommandLine.arguments[3]), resources: dir(CommandLine.arguments[4]))
    exit(0)
}
let root = base.appendingPathComponent("fixture")
if CommandLine.arguments.contains("--offline") {
    _ = NSApplication.shared
    let pipeline = Pipeline()
    let photo = assemble([["250412-13", "Test.JPG"]], root: root.path)
    precondition(!fm.fileExists(atPath: root.path))
    pipeline.update(photo, 0, 1, [], false, false, info: true)
    waitFor { pipeline.photoInfo?[.captured] == "2025:04:13 00:05:06" }
    exit(0)
}
try checkLegacyBackup(base)
try checkFirstConnectionBackup(base)
try checkLegacyScan(base)
let day = root.appendingPathComponent("260101")
try fm.createDirectory(at: day, withIntermediateDirectories: true)
let _ = NSApplication.shared
let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
let jpg = bitmap.representation(using: .jpeg, properties: [:])!
try checkLocalLifecycle(base.appendingPathComponent("lifecycle"), jpg: jpg)
try checkSearch(base.appendingPathComponent("search"), image: bitmap.cgImage!)
try checkSharedSearch(base.appendingPathComponent("sharedSearch"))
try checkSemanticRank(base.appendingPathComponent("semanticRank"))
try checkPreferences(base.appendingPathComponent("preferences"), image: bitmap.cgImage!)
try checkComparison(base.appendingPathComponent("comparison"))
try checkPhotoIdentity(base.appendingPathComponent("identity"), jpg: jpg)
try checkPeople(base.appendingPathComponent("people"), jpg: jpg)
try checkPoseSearch(base.appendingPathComponent("poseSearch"), jpg: jpg)
try checkSubjectColors(base.appendingPathComponent("colors"), jpg: jpg)
try checkColorSearch(base.appendingPathComponent("colorSearch"))
try checkFaces(base.appendingPathComponent("faces"), jpg: jpg)
try checkSessions(base.appendingPathComponent("sessions"))
try checkSceneMarks(base.appendingPathComponent("scene"), jpg: jpg)
checkPoseMatching()
try checkCameraGeometry()
checkCroppedSubjects()
try checkLightAndColor()
try checkPhotography(base.appendingPathComponent("photography"), jpg: jpg)
try checkPhotographySearch(base.appendingPathComponent("photographySearch"), jpg: jpg)
try checkPoseVision()
try checkSubjectPoses(base.appendingPathComponent("subjectPoses"), jpg: jpg)
try checkCorrections(base.appendingPathComponent("corrections"), jpg: jpg)
try checkOfflineRatings(base.appendingPathComponent("offlineRatings"), jpg: jpg)
try checkCatalogReview(base.appendingPathComponent("catalog"), jpg: jpg)
try checkCos(base, jpg)
try checkAnalysis(base.appendingPathComponent("analysis"), image: bitmap.cgImage!)
for n in ["A.ARW", "a.JPG", "A.acr"] { try jpg.write(to: day.appendingPathComponent(n)) }
try (jpg + Data([1])).write(to: day.appendingPathComponent("B.JPG"))
try (jpg + Data([2])).write(to: day.appendingPathComponent("C.JPG"))
let xml =
    "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"\(rdfNS)\"><rdf:Description xmlns:xmp=\"\(xmpNS)\" xmp:Rating=\"1\" xmp:Label=\"Red\"/></rdf:RDF></x:xmpmeta>"
try Data(xml.utf8).write(to: day.appendingPathComponent("A.xmp"))
let shots = assemble(try scan(root.path, progress: { _ in }, cancelled: { false }), root: root.path).map {
    var shot = $0.identified(nil)
    shot.evidence?.capture = Capture(day: "2026-01-01")
    return shot
}
precondition(shots.count == 3 && shots[0].paired && shots[0].files.count == 4)
let batch = try prepareDestination(base.appendingPathComponent("mac"), root: root.path)
for shot in shots { try transfer(shot, 5, root: root.path, destination: batch) }
let result = try String(contentsOf: batch.appendingPathComponent("2026/2026-01-01/A.xmp"), encoding: .utf8)
precondition(result.contains("Rating=\"5\"") && result.contains("Red"))
let original = try String(contentsOf: day.appendingPathComponent("A.xmp"), encoding: .utf8)
precondition(original == xml)
let copied = try Data(contentsOf: batch.appendingPathComponent("2026/2026-01-01/A.ARW"))
precondition(copied == jpg)
let store = TestPreferences()
var config = LibrarySettings(store)
config.exclusions = [day.path]
precondition(config.source.isEmpty && config.folders.isEmpty && config.share == nil)
precondition(defaultTarget == home.appendingPathComponent("ImportPhotos", isDirectory: true))
for invalid in ["https://example.invalid/share", "smb://user:password@example.invalid/share", "smb://example.invalid"] {
    config.address = invalid
    precondition(config.share == nil)
}
config.address = "smb://example.invalid/share"
config.source = root.path
config.destination = batch.path
config.folders = [day.path, root.path]
config.name = "Test"
config.save(store)
let saved = LibrarySettings(store)
precondition(saved.exclusions == [day.path])
precondition(saved.share != nil && saved.source == root.path && saved.destination == batch.path)
precondition(saved.folders == config.folders && saved.name == config.name)
store.set("keep", forKey: "epoch")
LibrarySettings.reset(store)
precondition(LibrarySettings(store).source.isEmpty && LibrarySettings(store).destination == defaultTarget.path)
precondition(store.string(forKey: "epoch") == "keep" && LibrarySettings(store).share == nil)
precondition(importRoot(batch.path).path == batch.path)
precondition(canonicalDate("260913") == "2026-09-13")
precondition(canonicalDate("2026-02-29") == nil)
precondition(canonicalDate("250412-13") == nil)
try transfer(shots[0], 5, root: root.path, destination: batch)
do {
    try transfer(shots[0], 2, root: root.path, destination: batch)
    fatalError("existing XMP overwritten")
} catch is ImportConflict {}
let retained = try String(contentsOf: batch.appendingPathComponent("2026/2026-01-01/A.xmp"), encoding: .utf8)
precondition(retained == result)
let conflictURL = batch.appendingPathComponent("2026/2026-01-01/B.JPG")
try Data("original".utf8).write(to: conflictURL)
do {
    try transfer(shots[1], 5, root: root.path, destination: batch)
    fatalError("existing image overwritten")
} catch is ImportConflict {}
let protected = try Data(contentsOf: conflictURL)
precondition(protected == Data("original".utf8))
let timeDir = root.appendingPathComponent("250412-13")
try fm.createDirectory(at: timeDir, withIntermediateDirectories: true)
let timed = timeDir.appendingPathComponent("Test.JPG")
let dest = CGImageDestinationCreateWithURL(timed as CFURL, "public.jpeg" as CFString, 1, nil)!
let tags = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2025:04:13 00:05:06"]]
CGImageDestinationAddImage(dest, bitmap.cgImage!, tags as CFDictionary)
precondition(CGImageDestinationFinalize(dest))
let dated = assemble([["250412-13", "Test.JPG"]], root: root.path)[0]
let exported = try transfer(dated, 4, root: root.path, destination: batch)
precondition(exported.path == batch.path + "/2025/2025-04-13")
let names = try fm.contentsOfDirectory(atPath: batch.path)
precondition(Set(names) == Set(["2025", "2026"]))
let mockCatalog = base.appendingPathComponent("mock.lrcat")
var fixtureDB: OpaquePointer?
precondition(sqlite3_open(mockCatalog.path, &fixtureDB) == SQLITE_OK)
let sql = """
    CREATE TABLE AgLibraryRootFolder(id_local,absolutePath);
    CREATE TABLE AgLibraryFolder(id_local,rootFolder,pathFromRoot);
    CREATE TABLE AgLibraryFile(id_local,folder,idx_filename);
    CREATE TABLE Adobe_images(rootFile,captureTime,rating,id_local,masterImage);
    INSERT INTO AgLibraryRootFolder VALUES (1,'\(root.path)/');
    INSERT INTO AgLibraryFolder VALUES(1,1,'260101/');
    INSERT INTO AgLibraryFile VALUES(1,1,'A.ARW'),(2,1,'a.JPG'),(3,1,'B.JPG');
    INSERT INTO Adobe_images VALUES(1,'2025-12-31T16:03:00',2,11,NULL),
        (1,'2025-12-31T16:03:00',5,12,11),(2,'2025-12-31T16:03:00',4,13,NULL),
        (3,'2026-01-01T00:00:00',NULL,14,NULL),(3,'2026-01-01T00:00:00',3,15,14);
    """
precondition(sqlite3_exec(fixtureDB, sql, nil, nil, nil) == SQLITE_OK)
sqlite3_close(fixtureDB)
let localDB = try Ratings(base.appendingPathComponent("local.sqlite"))
let localBrowser = Browser(localDB)
localBrowser.onMac = true
localBrowser.loadMac(catalog: mockCatalog, roots: [root, root, day])
waitFor { !localBrowser.macLoading }
let macIndex = localBrowser.mac
precondition(macIndex.warnings.isEmpty && macIndex.catalogRows == 3 && macIndex.photos.count == 4)
precondition(macIndex.ratings[shots[0].id] == 2 && macIndex.ratings[shots[1].id] == 0)
precondition(localBrowser.list.count == 4)
localBrowser.setFilter(.lrZero)
precondition(localBrowser.list.count == 1 && localBrowser.current?.stem == "B")
localBrowser.setFilter(.catalogued)
precondition(localBrowser.list.count == 2)
localBrowser.setFilter(.unmanaged)
precondition(localBrowser.list.count == 2)
localBrowser.setDay("251231")
precondition(localBrowser.list.count == 1 && localBrowser.current?.paired == true)
let fakeShare = base.appendingPathComponent("network-test", isDirectory: true)
try fm.createDirectory(at: fakeShare, withIntermediateDirectories: true)
do {
    _ = try requireNAS(fakeShare.path)
    fatalError("local folder wrongly treated as mounted share")
} catch {}
let item = BackupItem(photo: shots[0], value: 5, catalogDate: "251231", bytes: 0)
let receipt = try backupGroup(item, base: fakeShare)
precondition(receipt.relativeFolder == "2025/2025-12-31" && !receipt.existing)
let files = try fm.contentsOfDirectory(atPath: fakeShare.path + "/2025/2025-12-31")
precondition(Set(files.filter { !$0.hasPrefix(".luma-transfer-") }) == Set(shots[0].files))
precondition(files.count == shots[0].files.count + 1)
let again = try backupGroup(item, base: fakeShare)
precondition(again.existing)
try Data("do not replace".utf8).write(to: fakeShare.appendingPathComponent("2025/2025-12-31/a.JPG"))
do {
    _ = try backupGroup(item, base: fakeShare)
    fatalError("overwrote conflict")
} catch is ImportConflict {}
let kept = try Data(contentsOf: fakeShare.appendingPathComponent("2025/2025-12-31/a.JPG"))
precondition(kept == Data("do not replace".utf8))
let unscored = BackupItem(photo: shots[1], value: 0, catalogDate: "260101", bytes: 0)
let b0 = try backupGroup(unscored, base: fakeShare)
let remoteShot = assemble([b0.row], root: fakeShare.path)[0]
try localDB.link(remoteShot.id, shots[1].id)
precondition(localDB.onDisk(remoteShot))
localDB.present.remove(shots[1].id)
precondition(!localDB.onDisk(remoteShot))
precondition(fm.fileExists(atPath: shots[1].path(shots[1].main)))
print(
    "PASS · local catalog, grouping, rating protection, source filters, date, no-overwrite, 0-star sync and repeat sync"
)

let db = base.appendingPathComponent("db")
do {
    let initial = try Ratings(db)
    try initial.index(shots, receipts: [:])
    try initial.set(shots[0], 4)
}
let r = try Ratings(db)
precondition(r.value(shots[0]) == 4)
let b = Browser(r)
b.library = shots
b.byDate = ["260101": shots]
b.dates = ["260101"]
b.auto = false
b.recount()
b.rebuild()
func key(_ k: UInt16, _ shift: Bool = false, _ chars: String = "") {
    let e = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [], timestamp: 0, windowNumber: 0,
        context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: k)!
    b.keyDown(with: e)
}
key(50)
precondition(r.value(shots[0]) == 0)
b.undo()
key(42, false, "·")
precondition(r.value(shots[0]) == 0)
b.undo()
key(29)
precondition(r.value(shots[0]) == 0)
b.undo()
key(50, true)
precondition(b.index == 1 && r.value(shots[0]) == 0)
b.undo()
key(125)
precondition(b.index == 1)
key(126)
key(21, true)
precondition(b.index == 1)
b.setFilter(.unrated)
key(23, true)
precondition(b.index == 0 && b.current?.id == shots[2].id)
b.undo()
precondition(b.current?.id == shots[1].id && r.value(shots[1]) == 0)
b.setFilter(.four)
precondition(b.list.count == 1)
b.setFilter(.all)
var warmed = false
b.pipe.update(shots, 0, 1, [], false, false, info: true)
b.pipe.warm(shots + [dated], StopFlag(), info: true) { done, errors in
    precondition(errors == 0)
    warmed = done == shots.count + 1
}
func waitFor(_ check: () -> Bool) {
    let start = Date()
    while !check() && -start.timeIntervalSinceNow < 5 {
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    precondition(check())
}
waitFor { warmed }
b.pipe.update(shots, 0, 1, [], false, false, info: true)
precondition(b.pipe.photoInfo?[.captured] == nil)
try fm.moveItem(at: root, to: base.appendingPathComponent("offline"))
let restarted = Process()
restarted.executableURL = file(CommandLine.arguments[0])
restarted.arguments = [base.path, "--offline"]
try restarted.run()
restarted.waitUntilExit()
precondition(restarted.terminationStatus == 0)
let offlinePipe = Pipeline()
offlinePipe.source = b.pipe.source
offlinePipe.update([dated], 0, 1, [], false, false, info: true)
waitFor { offlinePipe.photoInfo?[.captured] == "2025:04:13 00:05:06" }
b.pipe.preload = 8
b.pipe.update(shots, 0, 1, [0, 1, 2], false, false)
waitFor { shots.allSatisfy { b.pipe.get($0, .view) != nil } }
let window = NSWindow(contentRect: b.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
window.contentView = b
b.media = R(x: 214, y: 58, width: 1100, height: 540)
b.select(0, reset: true)
func swipe(_ x: CGFloat, _ y: CGFloat, _ phase: NSEvent.Phase, _ t: TimeInterval, momentum: NSEvent.Phase = []) {
    b.swipeDelta(x, y, phase: phase, momentum: momentum, time: t)
}
swipe(-2, 0, .began, 0)
swipe(-70, 1, .changed, 0.1)
precondition(b.index == 0)
if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
    precondition(b.slide != nil)
    precondition(b.slide!.track.affineTransform().tx < 0)
}
swipe(0, 0, .ended, 0.2)
precondition(b.index == 1)
if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
    precondition(b.slide?.track.animation(forKey: "slide") != nil)
    precondition(b.slide?.outgoing.opacity == 0 && b.slide?.incoming.opacity == 1)
    precondition(b.slide?.outgoing.animation(forKey: "blend") != nil)
    let end = b.slide!.incoming.frame.offsetBy(dx: b.slide!.track.affineTransform().tx, dy: 0)
    let area = R(origin: .zero, size: b.media.size).insetBy(dx: 14, dy: 12)
    precondition(end == pictureFrame(b.pipe.get(shots[1], .view)!, area))
}
swipe(-100, 0, [], 0.25, momentum: .changed)
precondition(b.index == 1)
waitFor { b.slide == nil }
swipe(-7, 1, .began, 1)
swipe(0, 0, .ended, 1.1)
precondition(b.index == 1)
swipe(8, -94, .began, 2)
swipe(0, 0, .ended, 2.1)
precondition(b.index == 2)
swipe(-96, 1, .began, 3)
swipe(0, 0, .ended, 3.1)
precondition(b.index == 2)
swipe(100, 1, .began, 4)
swipe(0, 0, .cancelled, 4.1)
precondition(b.index == 2)
swipe(72, 1, .began, 5)
swipe(0, 0, .ended, 5.1)
precondition(b.index == 1)
b.toggleZoom()
swipe(-90, 1, .began, 6)
swipe(0, 0, .ended, 6.1)
precondition(b.index == 1 && b.slide == nil)
b.switchMode(true)
swipe(-90, 1, .began, 7)
swipe(0, 0, .ended, 7.1)
precondition(b.index == 1)
b.switchMode(false)
b.lastSwitch = 0
key(125)
if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { precondition(b.slide != nil) }
key(126)
precondition(b.index == 1 && b.slide == nil)
let fakeCatalog = base.appendingPathComponent("Test.lrcat")
try Data().write(to: fakeCatalog)
let local = batch.appendingPathComponent("2026/2026-01-01")
let paired = ImportItem(shot: shots[0], folder: local, rating: 5)
let lone = ImportItem(shot: shots[1], folder: local, rating: 2)
precondition(paired.path.hasSuffix("A.ARW") && paired.pair.hasSuffix("a.JPG") && lone.pair.isEmpty)
let job = try Lightroom.enqueue([paired, lone], catalog: fakeCatalog, in: base.appendingPathComponent("delivery"))
let content = try String(contentsOf: job, encoding: .utf8)
precondition(content == "\(fakeCatalog.path)\n5\t\(paired.path)\t\(paired.pair)\n2\t\(lone.path)\t\n")
precondition(Lightroom.report(job, expected: 2) == nil)
try Data("OK\tphoto1\nOK\tphoto2\n".utf8).write(to: job.appendingPathExtension("result"))
precondition(Lightroom.report(job, expected: 2)?.contains("2 组") == true)
print(
    "PASS · LrC queue, ratings, animation handoff, photo dates, direct imports, file conflicts, XMP, pairing, dot and zero, undo, auto advance, two-axis gestures, cancellation, inertia, transitions, repeat keys, offline previews"
)

localBrowser.setDay(nil)
localBrowser.setFilter(.lrZero)
localBrowser.setExcluded(day.path, true)
precondition(localBrowser.list.isEmpty)
localBrowser.setFilter(.all)
precondition(localBrowser.list.count == 4)
localBrowser.setExcluded(day.path, false)
localBrowser.setExcluded(root.path, true)
precondition(localBrowser.candidates(.all).photos.isEmpty)
precondition(localBrowser.candidates(.current).photos.count == 1)
localBrowser.setExcluded(root.path, false)
b.switchMode(false)
b.infoOpen = false
key(34, false, "i")
precondition(b.showInfo)
b.switchMode(true)
precondition(!b.showInfo)
b.switchMode(false)
precondition(b.showInfo)
key(34, false, "i")

b.setDay(nil)
b.setExcluded(day.path, true)
precondition(b.scopeRated == 0 && b.eligibleCount == 0)
b.select(0, reset: true)
b.rate(5)
precondition(b.scopeRated == 0 && b.candidates(.all).photos.isEmpty)
for f: Filter in [.unrated, .rated, .three, .five, .four] {
    b.setFilter(f)
    precondition(b.list.isEmpty)
}
b.undo()
precondition(b.current?.id == shots[0].id)
b.setExcluded(day.path, false)
precondition(b.scopeRated == 1 && b.eligibleCount == 3)

let series = base.appendingPathComponent("series")
let shoot = series.appendingPathComponent("260101/sub")
try fm.createDirectory(at: shoot, withIntermediateDirectories: true)
func fixturePhoto(_ name: String, _ exif: [CFString: Any]) {
    let url = shoot.appendingPathComponent(name)
    let out = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(out, bitmap.cgImage!, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
    precondition(CGImageDestinationFinalize(out))
}
fixturePhoto("T.ARW", [kCGImagePropertyExifFNumber: 2.8, kCGImagePropertyExifExposureTime: 0.4])
fixturePhoto("T.JPG", [kCGImagePropertyExifFNumber: 8, kCGImagePropertyExifLensModel: "Test Lens",
                       kCGImagePropertyExifDateTimeOriginal: "2026:01:01 12:34:56"])
try Data(xml.utf8).write(to: shoot.appendingPathComponent("T.xmp"))
let pair = assemble([["260101/sub", "T.ARW", "T.JPG", "T.xmp"]], root: series.path)
let checkPipe = Pipeline()
checkPipe.source = series.path
checkPipe.preload = 0
checkPipe.update(pair, 0, 1, [], false, false, info: true)
waitFor { checkPipe.photoInfo != nil }
precondition(checkPipe.photoInfo?[.aperture] == "ƒ/2.8")
precondition(checkPipe.photoInfo?[.lens] == "Test Lens")
precondition(checkPipe.photoInfo?[.equivalent] == nil)
precondition(checkPipe.photoInfo?[.shutter] == "0.4 s")
let parent = series.appendingPathComponent("260101").path
b.setExcluded(parent, true)
let sibling = assemble([["260101-other", "Y.JPG"]], root: series.path)
b.library = pair + sibling
b.query = ""
b.filter = .all
b.rebuild()
precondition(b.candidates(.all).photos.map(\.stem) == ["Y"])
b.query = "260101/sub"
b.rebuild()
precondition(b.list.count == 1 && b.candidates(.all).photos.isEmpty)
let chosen = b.candidates(.current).photos[0]
let singleFolder = try transfer(chosen, 0, root: series.path, destination: batch)
let unchanged = try String(contentsOf: singleFolder.appendingPathComponent("T.xmp"), encoding: .utf8)
precondition(unchanged == xml && fm.fileExists(atPath: singleFolder.appendingPathComponent("T.JPG").path))
precondition(Browser(r).exclusion(shoot.path) == parent)
b.setExcluded(parent, false)
try fm.moveItem(at: series, to: base.appendingPathComponent("series-offline"))
checkPipe.reset(series.path)
precondition(checkPipe.photoInfo == nil)
checkPipe.update(pair, 0, 1, [], false, false, info: true)
waitFor { checkPipe.photoInfo?.isEmpty == true }
print("PASS · EXIF, offline metadata, inspector, exclusions, explicit single transfer")

// Remove the source after browsing to test what the user can still see offline.
let preloadRoot = base.appendingPathComponent("preload")
try fm.createDirectory(at: preloadRoot, withIntermediateDirectories: true)
let namesForPreload = (0..<10).map { "P\($0).JPG" }
for name in namesForPreload { try jpg.write(to: preloadRoot.appendingPathComponent(name)) }
let neighbors = assemble([[""] + namesForPreload], root: preloadRoot.path)
let preloader = Pipeline()
preloader.source = preloadRoot.path
preloader.preload = 4
preloader.update(neighbors, 5, -1, [], false, false, info: true)
waitFor { preloader.photoInfo?[.dimensions] != nil }
RunLoop.current.run(until: Date().addingTimeInterval(0.5))
preloader.update(neighbors, 5, -1, [], false, false, info: false)
try fm.moveItem(at: preloadRoot, to: base.appendingPathComponent("preload-offline"))
preloader.preload = 0
for i in [1, 7, 0, 8] {
    preloader.update(neighbors, i, 1, [], false, false, info: true)
    waitFor { preloader.photoInfo != nil }
    precondition((preloader.photoInfo?[.dimensions] != nil) == (i == 1 || i == 7))
}
print("PASS · reverse preload depth and offline boundaries")
b.library = pair + shots
b.query = ""
b.setExcluded(parent, true)
let fiveStar = b.candidates(.stars(5))
precondition(fiveStar.skipped == 0 && fiveStar.photos.isEmpty)
precondition(b.candidates(.all).skipped == 1)
precondition(b.candidates(.stars(4)).photos.map(\.stem) == ["A"])
b.setExcluded(parent, false)
try fm.moveItem(at: base.appendingPathComponent("series-offline"), to: series)
let rawFile = shoot.appendingPathComponent("T.ARW")
let movedRaw = series.appendingPathComponent("T.ARW")
try fm.moveItem(at: rawFile, to: movedRaw)
let incomplete = Pipeline()
incomplete.source = series.path
incomplete.update(pair, 0, 1, [], false, false, info: true)
waitFor { incomplete.photoInfo != nil }
try fm.moveItem(at: movedRaw, to: rawFile)
let restored = Pipeline()
restored.source = series.path
restored.update(pair, 0, 1, [], false, false, info: true)
waitFor { restored.photoInfo != nil }
precondition(restored.photoInfo?[.aperture] == "ƒ/2.8")

// Queue a cached completion, then change the selection before the main run loop delivers it.
let rapid = Pipeline()
var stale = false
rapid.changed = { [weak rapid] in if rapid?.photoInfo?[.captured] != nil { stale = true } }
rapid.preload = 0
rapid.update([dated], 0, 1, [], false, false, info: true)
Thread.sleep(forTimeInterval: 0.05)
rapid.update(shots, 0, 1, [], false, false, info: true)
RunLoop.current.run(until: Date().addingTimeInterval(0.3))
precondition(!stale && rapid.photoInfo?[.dimensions] != nil)
print("PASS · cold restart, transfer scopes, RAW recovery and rapid selection")
let unratedImport = ImportItem(shot: chosen, folder: singleFolder, rating: 0)
let unratedJob = try Lightroom.enqueue([unratedImport], catalog: fakeCatalog, in: base.appendingPathComponent("delivery"))
let unratedBody = try String(contentsOf: unratedJob, encoding: .utf8)
precondition(unratedBody == "\(fakeCatalog.path)\n0\t\(unratedImport.path)\t\(unratedImport.pair)\n")

let invalidCatalog = base.appendingPathComponent("invalid.lrcat")
try Data("invalid".utf8).write(to: invalidCatalog)
let unresolved = LocalIndex.read(catalog: invalidCatalog, roots: [series])
let unknownBrowser = Browser(try Ratings(base.appendingPathComponent("unknown.sqlite")))
unknownBrowser.onMac = true
unknownBrowser.mac = unresolved
unknownBrowser.rebuild()
precondition(unknownBrowser.list.count == 1)
unknownBrowser.setFilter(.unmanaged)
precondition(unknownBrowser.list.isEmpty)
unknownBrowser.setFilter(.all)
precondition(unknownBrowser.candidates(.unmanagedZero).photos.isEmpty)
precondition(unknownBrowser.candidates(.unrated).photos.isEmpty)
precondition(unknownBrowser.candidates(.current).photos.count == 1)
let closed = Lightroom.resolveCatalog(hint: mockCatalog.path + "\n", preferred: nil, running: false)
precondition(closed?.path == mockCatalog.path)
precondition(Lightroom.resolveCatalog(hint: nil, preferred: mockCatalog.path, running: false) == mockCatalog)
precondition(Lightroom.resolveCatalog(hint: mockCatalog.path, preferred: nil, running: true) == nil)
let closedRecords = try LocalIndex.catalogInfo(closed!)
precondition(closedRecords[shots[0].id]?.main(shots[0])?.rating == 2 && closedRecords[shots[1].id]?.main(shots[1])?.rating == 0)
print("PASS · closed Lightroom catalog and unavailable import status")

let titleWindow = NSWindow(contentRect: R(x: 50, y: 50, width: 800, height: 480),
    styleMask: [.titled, .fullSizeContentView, .resizable, .closable, .miniaturizable],
    backing: .buffered, defer: false)
let titleBrowser = Browser(r)
titleWindow.contentView = titleBrowser
titleWindow.titlebarAppearsTransparent = true
titleWindow.titleVisibility = .hidden
func doubleClickTitle(_ x: CGFloat) {
    let point = titleBrowser.convert(NSPoint(x: x, y: 37), to: nil)
    let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
        timestamp: 0, windowNumber: titleWindow.windowNumber, context: nil,
        eventNumber: 1, clickCount: 2, pressure: 1)!
    titleBrowser.mouseDown(with: event)
}
let originalFrame = titleWindow.frame
doubleClickTitle(400)
waitFor { titleWindow.frame.width > originalFrame.width }
doubleClickTitle(400)
waitFor { titleWindow.frame == originalFrame }
var clickedButton = false
titleBrowser.hit(R(x: 220, y: 13, width: 34, height: 32)) { clickedButton = true }
doubleClickTitle(230)
precondition(clickedButton && titleWindow.frame == originalFrame)
print("PASS · title bar zoom, restore and toolbar button priority")
try transferTests(base)
localBrowser.list = shots
localBrowser.excluded = [day.path]
precondition(localBrowser.candidates(.all, backup: true).photos.count == shots.count)
precondition(localBrowser.candidates(.all).photos.isEmpty)
let transferManager = localBrowser.transfers
transferManager.jobs = [TransferJob(route: .backup, source: day.path, destination: fakeShare.path,
    items: shots.map { BatchInput(photo: $0, rating: 0) })]
transferManager.selected = transferManager.jobs[0].id
transferManager.status = "第 1/3 批 · 回读校验    已写入或复用 450/950 张    已校验 251/950 张"
transferManager.details = "读取 153.3 MB/s    写入 0 MB/s    已写 31.8 GB    来源 71.3 GB\nDSC03325.ARW"
transferManager.fraction = 0.35
transferManager.active = transferManager.selected
transferManager.show()
let managerView = transferManager.window!.contentView!
managerView.layoutSubtreeIfNeeded()
precondition(managerView.bounds.width >= 700 && managerView.bounds.height >= 500)
transferManager.window?.close()
print("PASS · transfer manager layout and excluded-folder backup scope")
try transferMemoryTest(base)
