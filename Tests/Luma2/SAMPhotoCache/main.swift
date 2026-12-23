import Foundation

let directory = fm.temporaryDirectory.appendingPathComponent("test-library")
try fm.createDirectory(at: directory, withIntermediateDirectories: false)
let allowed = AnalysisAccess(folders: [])
var photo = assemble([["", "test.jpg"]], root: directory.path)[0]
photo.evidence = PhotoEvidence(digest: "source-version-A", stamp: nil, changeSeconds: 0, changeNanos: 0)
let pixels = VisualVersion(source: .jpeg, preprocessing: "sRGB-2560-v1", digest: "upright",
                           orientation: 1, width: 512, height: 512)

func cache(_ shot: Shot = photo, library: URL = directory, visual: VisualVersion = pixels, lens: Double? = 85,
           policy: AnalysisAccess = allowed, epoch: Int64 = 0) -> SAMPhotoCache {
    SAMPhotoCache(directory: library, shot: shot, visual: visual, focal35: lens, epoch: epoch, access: policy)
}

func person(_ x: Double) -> PoseDetection {
    var rays = ["nose": [x, 0.15, 1.0]]
    for side in ["left", "right"] {
        for (i, part) in ["Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"].enumerated() {
            rays[side + part] = [x + (side == "left" ? 0.07 : -0.07), 0.2 + Double(i) * 0.12, 1]
        }
    }
    return PoseDetection(joints: rays.mapValues { PosePoint(x: $0[0], y: $0[1], confidence: 0.9) }, guide: rays)
}

func mesh(_ x: Float) -> [String: Any] {
    let xyz: [Float] = Array(repeating: [x, 0, 1], count: 18439).flatMap { $0 }
    let faces = (0..<(36874 * 3)).map { UInt16($0 % 18439) }
    return ["format": "mhr-lod1-v1", "width": 512, "height": 512,
            "vertices": xyz.withUnsafeBytes { Data($0).base64EncodedString() },
            "faces": faces.withUnsafeBytes { Data($0).base64EncodedString() }]
}

let left = person(0.25), right = person(0.75)
let detections = [right, left], selected = left.guide!, original = mesh(0.25)
precondition(cache().detections() == nil && cache().surface(guide: selected) == nil)
let empty = try fm.contentsOfDirectory(atPath: directory.path)
precondition(empty.isEmpty)
cache().store(detections: detections, guide: selected, surface: original) { true }
precondition(cache().detections() == detections)
precondition((original as NSDictionary).isEqual(to: cache().surface(guide: selected) ?? [:]))
precondition(cache().surface(guide: right.guide!) == nil)
precondition(!SemanticIndex.exists(in: directory))
print("PASS · 仅在选人并生成成功后保存本机结果，重开可复用，未建语义索引")

let other = mesh(0.75)
cache().store(detections: [left, right], guide: right.guide!, surface: other) { true }
precondition((original as NSDictionary).isEqual(to: cache().surface(guide: selected) ?? [:]))
precondition((other as NSDictionary).isEqual(to: cache().surface(guide: right.guide!) ?? [:]))
var almost = left
almost.guide?["leftWrist"]?[2] += 0.000001
precondition(cache().surface(guide: almost.guide!) == nil)
for ambiguous in [[left, almost], [left, left], [right]] {
    cache().store(detections: ambiguous, guide: selected, surface: other) { true }
    precondition(cache().detections() == [left, right])
    precondition((original as NSDictionary).isEqual(to: cache().surface(guide: selected) ?? [:]))
}
print("PASS · 逐人保留，顺序无关，拒绝引导缺失、错位、重叠或近似匹配")

let usage = try SAMPhotoCache.usage(in: directory)
precondition(usage.people == 2 && (663780..<855000).contains(usage.bytes), "两人只存一份三角面")
let late = cache()
try SAMPhotoCache.clear(in: directory)
late.store(detections: detections, guide: selected, surface: original) { true }
let afterClear = try SAMPhotoCache.usage(in: directory)
precondition(afterClear == (0, 0) && cache().detections() == nil)
precondition(!SemanticIndex.exists(in: directory))
let current = cache()
current.store(detections: detections, guide: selected, surface: original) {
    try! SAMPhotoCache.clear(in: directory)
    return true
}
precondition(cache().surface(guide: selected) == nil, "清理期间迟到的有效请求不得复活")
cache().store(detections: detections, guide: selected, surface: original) { false }
precondition(cache().detections() == nil)
cache().store(detections: detections, guide: selected, surface: original) { true }
precondition(cache().detections() == detections && late.detections() == nil)
print("PASS · 本机用量及单独清除，授权回调可清除，迟到请求不能复活")

let cancelled = StopFlag()
cache().store(detections: detections, guide: selected, surface: other, stop: cancelled) {
    cancelled.stop()
    return true
}
let forged = Data(repeating: 0, count: 221244).base64EncodedString()
var invalid = other
invalid["faces"] = forged
cache().store(detections: detections, guide: selected, surface: invalid) { true }
precondition((original as NSDictionary).isEqual(to: cache().surface(guide: selected) ?? [:]))
print("PASS · 已取消的或伪造固定三角面的结果不能覆盖已存网格")

var changed = photo
changed.evidence = PhotoEvidence(digest: "new source", stamp: nil, changeSeconds: 0, changeNanos: 0)
var removed = allowed
removed.deleted[photo.id] = [photo.frameVersion!: 1]
var shared = photo
shared.sharedDigests = ["test.jpg": photo.frameVersion!]
let rotated = VisualVersion(source: .jpeg, preprocessing: pixels.preprocessing, digest: pixels.digest,
                            orientation: 6, width: 512, height: 512)
let recolored = VisualVersion(source: .jpeg, preprocessing: pixels.preprocessing, digest: "new upright",
                              orientation: 1, width: 512, height: 512)
for miss in [cache(changed), cache(visual: rotated), cache(visual: recolored), cache(lens: nil),
             cache(lens: 35), cache(policy: AnalysisAccess(folders: [directory.path])), cache(policy: removed),
             cache(shared), cache(epoch: 1)] {
    precondition(miss.detections() == nil && miss.surface(guide: selected) == nil)
}
cache(changed).store(detections: detections, guide: selected, surface: other) { true }
precondition(cache().detections() == nil && cache(changed).detections() == detections)
let replaced = try SAMPhotoCache.usage(in: directory)
precondition(replaced.people == 1, "同路径变更后不保留旧版")
print("PASS · 仅匹配本机原片、当前画面与等效焦距，替换后不保留旧结果")

let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
precondition(files.count == 1)
let sqlite = files[0]
func damage(_ bytes: Data, with replacement: Data) throws {
    var data = try Data(contentsOf: sqlite)
    guard let range = data.range(of: bytes), bytes.count == replacement.count else { preconditionFailure() }
    data.replaceSubrange(range, with: replacement)
    try data.write(to: sqlite)
}
let from: [Float] = [0.75, 0, 1, 0.75, 0, 1], to: [Float] = [0.5, 0, 1, 0.75, 0, 1]
try damage(from.withUnsafeBytes { Data($0) }, with: to.withUnsafeBytes { Data($0) })
precondition(cache(changed).surface(guide: selected) == nil, "有效浮点数范围内的损坏也不能返回")
cache(changed).store(detections: detections, guide: selected, surface: other) { true }
precondition((other as NSDictionary).isEqual(to: cache(changed).surface(guide: selected) ?? [:]))
try damage(Data("0.25".utf8), with: Data("0.26".utf8))
precondition(cache(changed).detections() == nil && cache(changed).surface(guide: selected) == nil)
print("PASS · 磁盘损坏即使仍是合法坐标也不复用，重新生成可以修复")

let day = directory.appendingPathComponent("Album/Day")
var neighbor = assemble([["", "test.jpg"]], root: day.path)[0]
neighbor.evidence = photo.evidence
let second = fm.temporaryDirectory.appendingPathComponent("other-library")
try fm.createDirectory(at: second, withIntermediateDirectories: false)
let elsewhere = cache(neighbor, library: second)
for record in [cache(), cache(neighbor), elsewhere] {
    record.store(detections: detections, guide: selected, surface: original) { true }
    precondition(record.detections() == detections)
}
let revoked = cache(neighbor)
try SAMPhotoCache.remove(in: directory, folders: [directory.path + "/aLbuM"])
revoked.store(detections: detections, guide: selected, surface: original) { true }
precondition(cache(neighbor).detections() == nil && cache().detections() == detections)
precondition(elsewhere.detections() == detections && !SemanticIndex.exists(in: directory))
print("PASS · 旧只读副本未建立索引时也按 AI 排除清理，保留允许副本及另一图库")

let copy = directory.appendingPathComponent("trash-source")
try fm.createDirectory(at: copy, withIntermediateDirectories: false)
let blob = copy.appendingPathComponent("item.jpg")
try Data("synthetic bytes".utf8).write(to: blob)
var recyclePhoto = assemble([["", "item.jpg"]], root: copy.path)[0]
recyclePhoto.evidence = try PhotoEvidence.read(blob, cached: nil)
let entry = try BinEntry.deletion([recyclePhoto], expected: [:])
let recycled = cache(recyclePhoto)
recycled.store(detections: detections, guide: selected, surface: original) { true }
precondition(cache(recyclePhoto).detections() == detections)
try SAMPhotoCache.remove(in: directory, recycled: [entry])
precondition(cache(recyclePhoto).detections() == nil && cache().detections() == detections)
var replacement = recyclePhoto
replacement.evidence = changed.evidence
cache(replacement).store(detections: detections, guide: selected, surface: other) { true }
try SAMPhotoCache.remove(in: directory, recycled: [entry])
precondition(cache(replacement).detections() == detections)
print("PASS · 软删除只移除该副本，旧回收记录不清理同路径新照片")

// The read-only copy has only ever been opened manually. A matching managed
// copy is the sole origin in the semantic index.
func checkCopyScope() throws {
    let library = fm.temporaryDirectory.appendingPathComponent("copies")
    try fm.createDirectory(at: library, withIntermediateDirectories: false)
    let lifecycle = AnalysisLifecycle(directory: library)
    let readonly = photo, managed = neighbor
    let excluded = AnalysisAccess(folders: [managed.folder])
    func current(_ shot: Shot) throws -> SAMPhotoCache {
        cache(shot, library: library, epoch: try SemanticIndex.temporaryPoseEpoch(on: shot, in: library, access: allowed))
    }
    precondition(readonly.frameVersion == managed.frameVersion && readonly.id != managed.id)
    try current(readonly).store(detections: detections, guide: selected, surface: original) { true }
    precondition(!SemanticIndex.exists(in: library))
    try lifecycle.reconcile([managed], access: allowed)
    for cause in ["排除", "缺失", "替换"] {
        try current(managed).store(detections: detections, guide: selected, surface: original) { true }
        let before = try SAMPhotoCache.usage(in: library)
        precondition(before.people == 2)
        switch cause {
        case "排除": try lifecycle.reconcile([managed], access: excluded)
        case "缺失": try lifecycle.reconcile([], access: allowed, scanned: [managed.folder])
        default: try lifecycle.reconcile([changedAtOtherPath()], access: allowed)
        }
        let kept = try current(readonly), gone = try current(managed)
        guard kept.surface(guide: selected) != nil, gone.detections() == nil else {
            throw fault("\(cause)受管副本时应保留同内容旧只读副本的网格，只清除受管副本")
        }
        try lifecycle.reconcile([managed], access: allowed)
    }
    print("PASS · 同内容的受管副本被排除、确认缺失或原位替换，不误清仅手动转换的只读副本")
}
try checkCopyScope()

let lifecycle = AnalysisLifecycle(directory: directory)
let service = SemanticService(directory: directory)
try service.pauseAndClear()
precondition(cache().surface(guide: selected) != nil && !SemanticIndex.exists(in: directory),
             "共享语义清理不能移除手动生成的本机网格或新建索引")

let index = try SemanticIndex(directory: directory)
func currentCache(_ shot: Shot) throws -> SAMPhotoCache {
    cache(shot, epoch: try SemanticIndex.temporaryPoseEpoch(on: shot, in: directory, access: allowed))
}
try service.pauseAndClear()
let localCopy = try currentCache(photo)
precondition(localCopy.surface(guide: selected) != nil, "已有索引时共享清理也必须保留本机网格")
print("PASS · 共享语义清理在有无语义索引时都保留本机白模缓存")
for shot in [photo, changedAtOtherPath()] {
    try currentCache(shot).store(detections: detections, guide: selected, surface: original) { true }
}
func changedAtOtherPath() -> Shot {
    var item = neighbor
    item.evidence = changed.evidence
    return item
}
let modules = try LocalAnalysis(db: Ratings(directory.appendingPathComponent("ratings.sqlite")),
                                access: allowed, authorized: { true })
for module in LocalModule.allCases {
    let pending = try currentCache(photo)
    let report = try modules.run(module, .clear, on: [photo])
    pending.store(detections: detections, guide: selected, surface: other) { true }
    let kept = try currentCache(photo)
    precondition(report.total == 1 && (original as NSDictionary).isEqual(to: kept.surface(guide: selected) ?? [:]),
                 "清理\(module.rawValue)不能删除或覆盖单图白模缓存")
}
print("PASS · 按模块清理不影响手动白模，旧请求不能覆盖已有网格")
try lifecycle.reconcile([changedAtOtherPath()], access: allowed)
try lifecycle.reconcile([], access: allowed, scanned: [neighbor.folder])
let missing = try currentCache(changedAtOtherPath())
precondition(missing.detections() == nil)
print("PASS · 确认缺失时清除该副本")

func checkStorage() throws {
    let cold = fm.temporaryDirectory.appendingPathComponent("private-test")
    let absent = try SAMPhotoCache.usage(in: cold)
    precondition(absent == (0, 0) && !fm.fileExists(atPath: cold.path))
    try fm.createDirectory(at: cold, withIntermediateDirectories: false)
    let local = cache(library: cold)
    var extra = right
    extra.face = PoseFace(confidence: 0, yaw: nil, pitch: nil, roll: nil, eyes: [], lips: nil)
    extra.face?.actions = ["private-local-note"]
    func write() { local.store(detections: [extra, left], guide: selected, surface: original) { true } }
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cold.path)
    write()
    precondition(local.detections() == nil)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cold.path)
    write()
    let files = try fm.contentsOfDirectory(at: cold, includingPropertiesForKeys: nil)
    precondition(files.count == 1)
    let url = files[0]
    let attrs = try fm.attributesOfItem(atPath: url.path)
    // macOS can report false for a file inside the already excluded /private/tmp.
    let marker = "com.apple.metadata:com_apple_backup_excludeItem"
    func excluded() throws -> Bool {
        let fresh = URL(fileURLWithPath: url.path)
        let metadata = try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey])
        return getxattr(url.path, marker, nil, 0, 0, XATTR_NOFOLLOW) > 0 || metadata.isExcludedFromBackup == true
    }
    guard try excluded(), attrs[.posixPermissions] as? Int == 0o600 else { throw fault("白模缓存未排除备份") }
    // Deny extended attributes on this temporary file only. SQLite itself
    // can still commit, so a mark-after-commit implementation loses the test.
    func denyMark(_ denied: Bool) throws {
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = (denied ? ["+a", "everyone deny writeextattr"] : ["-N"]) + [url.path]
        try chmod.run()
        chmod.waitUntilExit()
        precondition(chmod.terminationStatus == 0)
    }
    precondition(removexattr(url.path, marker, XATTR_NOFOLLOW) == 0)
    try denyMark(true)
    local.store(detections: detections, guide: right.guide!, surface: other) { true }
    try denyMark(false)
    let reopened = cache(library: cold)
    precondition(reopened.surface(guide: right.guide!) == nil && reopened.surface(guide: selected) != nil,
                 "无法设置备份排除时不能写入新网格，也不能清除已存网格")
    reopened.store(detections: detections, guide: right.guide!, surface: other) { true }
    guard try excluded(), cache(library: cold).surface(guide: right.guide!) != nil, try excluded() else {
        throw fault("恢复写权限后，提交及重开缓存时都应排除备份")
    }
    print("PASS · 无法设置备份排除时放弃新写入，保留有效旧网格，恢复后提交与重开仍排除备份")
    let data = try Data(contentsOf: url)
    for secret in [photo.id, photo.folder, photo.main, pixels.digest, photo.frameVersion!, "private-local-note"] {
        precondition(data.range(of: Data(secret.utf8)) == nil)
    }
    try Data("broken".utf8).write(to: url)
    precondition(local.detections() == nil && local.surface(guide: selected) == nil)
    write()
    precondition(local.detections() == detections)
    let expectedBytes = try Data(contentsOf: url)
    let moved = second.appendingPathComponent("preserve")
    try fm.moveItem(at: url, to: moved)
    try fm.createSymbolicLink(at: url, withDestinationURL: moved)
    precondition(local.detections() == nil)
    write()
    let preserved = try Data(contentsOf: moved)
    precondition(preserved == expectedBytes)
    print("PASS · 私有缓存不包含明文路径、原片版本与画面摘要，不可写或符号链接替换时安全放弃，坏库可重建")
}
try checkStorage()

try checkManagement()
