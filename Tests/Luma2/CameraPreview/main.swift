import AppKit

#if !LUMA_TESTING
#error("Use the test script to build with isolated preferences and credentials")
#endif

let env = ProcessInfo.processInfo.environment
guard let path = env["CFFIXED_USER_HOME"], env["HOME"] == path, path.hasPrefix("/private/tmp/"),
      env["TMPDIR"]?.hasPrefix("/private/tmp/") == true,
      [support, cacheBase, defaultTarget].allSatisfy({ url in
          url.path.hasPrefix(path + "/") || url.path.hasPrefix(String(path.dropFirst(8)) + "/")
      })
else { exit(2) }
NSApplication.shared.setActivationPolicy(.prohibited)

func expect(_ result: Bool, _ message: String) {
    guard result else { print("FAIL · " + message); exit(1) }
}

func waitFor(_ seconds: Double = 2, _ ready: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !ready() {
        if Date() >= deadline { return false }
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    }
    return true
}

func jpeg(_ width: Int, _ height: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    for y in 0..<height {
        memset(bitmap.bitmapData!.advanced(by: y * bitmap.bytesPerRow), Int32((y * 31) % 256), bitmap.bytesPerRow)
    }
    return bitmap.representation(using: .jpeg, properties: [:])!
}

let primary = jpeg(3000, 2000)
let thumbnail = jpeg(1616, 1080)

// Two JPEGs with a real CIPA MP Index IFD, not a scan for an accidental
// JPEG marker. The primary has EXIF rotation, the thumbnail has none.
func cameraPhoto(_ preview: Data = thumbnail, type: Int = 0x010002, orientation: UInt8 = 6,
                 littleEndian: Bool = false, padding: Int = 0) -> Data {
    func word(_ value: Int) -> [UInt8] { [UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)] }
    func number(_ value: Int) -> [UInt8] {
        let bytes = word(value >> 16) + word(value)
        return littleEndian ? Array(bytes.reversed()) : bytes
    }
    let exif: [UInt8] = [0xff, 0xe1, 0, 34, 69, 120, 105, 102, 0, 0,
        77, 77, 0, 42, 0, 0, 0, 8, 0, 1, 1, 18, 0, 3, 0, 0, 0, 1, 0, orientation, 0, 0, 0, 0, 0, 0]
    var header: [UInt8] = [0xff, 0xd8] + exif
    if littleEndian {
        // Position APP2 after two unrelated metadata blocks.
        for bytes in [50000, 52674] {
            header += [0xff, 0xed] + word(bytes - 2) + Array(repeating: 0, count: bytes - 4)
        }
    }
    let base = header.count + 8
    let size = primary.count - 2 + base + 82
    header += [0xff, 0xe2, 0, 88, 77, 80, 70, 0]
    if littleEndian {
        header += [73, 73, 42, 0, 8, 0, 0, 0, 3, 0]
        header += [0, 0xb0, 7, 0, 4, 0, 0, 0, 48, 49, 48, 48]
        header += [1, 0xb0, 4, 0, 1, 0, 0, 0, 2, 0, 0, 0]
        header += [2, 0xb0, 7, 0, 32, 0, 0, 0, 50, 0, 0, 0, 0, 0, 0, 0]
        header += number(0xa0030000) + number(size) + number(0) + number(2)
    } else {
        header += [77, 77, 0, 42, 0, 0, 0, 8, 0, 3]
        header += [0xb0, 0, 0, 7, 0, 0, 0, 4, 48, 49, 48, 48]
        header += [0xb0, 1, 0, 4, 0, 0, 0, 1, 0, 0, 0, 2]
        header += [0xb0, 2, 0, 7, 0, 0, 0, 32, 0, 0, 0, 50, 0, 0, 0, 0]
        header += number(0x20030000) + number(size) + number(0) + number(0)
    }
    header += number(type) + number(preview.count) + number(size + padding - base) + number(0)
    return Data(header) + primary.dropFirst(2) + Data(count: padding) + preview
}

let folder = dir(env["TMPDIR"]!).appendingPathComponent("相机", isDirectory: true)
try fm.createDirectory(at: folder, withIntermediateDirectories: true)
let jpg = folder.appendingPathComponent("A.JPG")
try cameraPhoto().write(to: jpg)
try Data("RAW".utf8).write(to: folder.appendingPathComponent("A.ARW"))
let photo = try SourceFolder(root: folder.path, relative: "", flag: StopFlag()).photos[0]
let pipe = Pipeline()
pipe.source = folder.path
var stages = [NSSize]()
pipe.changed = {
    if let shown = pipe.get(photo, .view) ?? pipe.get(photo, .tile) { stages.append(shown.size) }
}
pipe.update([photo], 0, 1, [], false, false)
let deadline = Date().addingTimeInterval(3)
while pipe.get(photo, .view) == nil && Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(stages.first == NSSize(width: 1080, height: 1616), "先显示按主图方向旋转的相机大缩略图")
expect(stages.last?.height == 2560, "再换入正常清晰度的预览")
print("PASS · 配对相机 JPG 先显示大缩略图，再显示 2560 预览")
let rail = pipe.get(photo, .tile)
expect(rail?.size == NSSize(width: 253, height: 380) && !pipe.hasCameraFrame(photo),
       "高清预览完成时胶片带已有同方向的小图，重绘不用再缩放 2560 大图")
print("PASS · 同次解码同时提供高清预览和竖向胶片带小图")

let pairFolder = dir(env["TMPDIR"]!).appendingPathComponent("连续选片", isDirectory: true)
try fm.createDirectory(at: pairFolder, withIntermediateDirectories: true)
for name in ["A", "B", "C", "D", "E", "F", "G", "H", "I"] {
    try cameraPhoto().write(to: pairFolder.appendingPathComponent(name + ".JPG"))
    try Data("RAW".utf8).write(to: pairFolder.appendingPathComponent(name + ".ARW"))
}
let pair = try SourceFolder(root: pairFolder.path, relative: "", flag: StopFlag()).photos
// A quick reversal before the full JPEG is ready should be a memory hit.
let reverse = Pipeline()
reverse.preload = 0
var reversedBeforeHD = false
reverse.changed = {
    guard !reversedBeforeHD, reverse.hasCameraFrame(pair[0]) else { return }
    reversedBeforeHD = true
    reverse.update(pair, 1, 1, [], false, false)
    reverse.update(pair, 0, -1, [], false, false)
    expect(reverse.get(pair[0], .tile)?.size.height == 1616 && reverse.get(pair[0], .view) == nil,
           "翻回刚看过的照片时立即复用相机帧，不把它当作高清")
    reverse.reset("")
}
reverse.update(pair, 0, 1, [], false, false)
let reverseDeadline = Date().addingTimeInterval(2)
while !reversedBeforeHD && Date() < reverseDeadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(reversedBeforeHD && reverse.get(pair[0], .tile) == nil, "重置后清除可复用的相机帧")
print("PASS · 预读关闭时仍可即时回看，重置后释放相机帧")

// Hold only the current original open. The next photo must still finish
// its full preview while the current camera frame remains on screen.
let opening = DispatchSemaphore(value: 0)
let release = DispatchSemaphore(value: 0)
let parallel = Pipeline { url in
    if url.lastPathComponent == "A.JPG" {
        opening.signal()
        _ = release.wait(timeout: .now() + 5)
    }
    return CGImageSourceCreateWithURL(url as CFURL, nil)
}
parallel.source = pairFolder.path
parallel.reset(pairFolder.path)
parallel.preload = 1
parallel.update(pair, 0, 1, [], false, false)
let parallelDeadline = Date().addingTimeInterval(2)
while parallel.get(pair[1], .view) == nil && Date() < parallelDeadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
let readingOriginal = opening.wait(timeout: .now()) == .success
var warmedBehindCurrent = false
parallel.warm([pair[4]], StopFlag()) { _, errors in warmedBehindCurrent = errors == 0 }
expect(!waitFor(0.3, { warmedBehindCurrent }), "整日缓存不得抢在当前高清图仍在读取时处理其他原片")
release.signal()
expect(readingOriginal && parallel.hasCameraFrame(pair[0]) && parallel.get(pair[1], .view)?.size.height == 2560,
       "当前大图读取慢时，下一张的高清预览也能提前备好")
expect(parallel.thumbnail(pair[0])?.size.height == 380, "相机帧可用后胶片带立即使用小图")
expect(waitFor { warmedBehindCurrent }, "当前预览完成后整日缓存应继续")
print("PASS · 邻图高清无需排在当前原片之后，胶片带使用 380 小图，整日缓存让位")

// In a scrolled grid the selection may be far outside the viewport.
// Hold every primary JPEG open, including those backing the visible tiles.
let gridBlock = DispatchSemaphore(value: 0)
let gridPipe = Pipeline { url in
    _ = gridBlock.wait(timeout: .now() + 4)
    return CGImageSourceCreateWithURL(url as CFURL, nil)
}
gridPipe.source = pairFolder.path
gridPipe.reset(pairFolder.path)
let viewport = [4, 5, 6, 7]
var visibleAtRefresh: Int?
gridPipe.afterInitialPreview(StopFlag()) {
    visibleAtRefresh = viewport.filter { gridPipe.thumbnail(pair[$0]) != nil }.count
}
gridPipe.update(pair, 0, 1, [], false, true)
var unconfirmed = pair
unconfirmed[7].unidentified = true
gridPipe.update(unconfirmed, 0, 1, viewport, false, true)
expect(waitFor { gridPipe.thumbnail(pair[4]) != nil }, "显示已确认的可见缩图")
gridPipe.update(unconfirmed, 0, 1, viewport, false, true, tiles: [7: pair[7]])
let gridDeadline = Date().addingTimeInterval(1)
while viewport.contains(where: { gridPipe.get(pair[$0], .tile) == nil }) && Date() < gridDeadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
for _ in pair { gridBlock.signal() }
expect(viewport.allSatisfy { gridPipe.get(pair[$0], .tile)?.size.height == 380 } &&
       gridPipe.get(pair[0], .tile) == nil, "网格直接从可见照片的相机帧生成缩图，无需等屏幕外焦点或大图读取")
expect(visibleAtRefresh == 4, "首次空窗口与未确认位置不得提前触发整目录刷新")
print("PASS · 网格优先生成可见缩图，不等焦点高清，随后才刷新目录")

// A grid tile only needs the checked JPEG. The selected view still
// requires both group members and cannot rely on that display shortcut.
let loneJPG = pairFolder.appendingPathComponent("visible.JPG")
let companion = pairFolder.appendingPathComponent("visible.ARW")
try cameraPhoto().write(to: loneJPG)
try Data("pair".utf8).write(to: companion)
let checked = assemble([["", "visible.ARW", "visible.JPG"]], root: pairFolder.path)[0].browsed(nil)
try fm.moveItem(at: companion, to: pairFolder.appendingPathComponent("away.ARW"))
let jpegGrid = Pipeline()
jpegGrid.source = pairFolder.path
jpegGrid.update([checked], 0, 1, [0], false, true)
expect(waitFor { jpegGrid.thumbnail(checked) != nil || jpegGrid.failed(checked, .tile) } &&
       jpegGrid.thumbnail(checked)?.size.height == 380 && render(Request(shot: checked, quality: .view)) == nil,
       "已核对的网格 JPEG 可以独立提供缩图，选中原片仍须核对整组")
try cameraPhoto().write(to: loneJPG, options: .atomic)
jpegGrid.reset(pairFolder.path)
jpegGrid.update([checked], 0, 1, [0], false, true)
expect(waitFor { jpegGrid.failed(checked, .tile) } && jpegGrid.thumbnail(checked) == nil,
       "同名 JPEG 被替换后旧版本不得读取新缩图")
print("PASS · 已核对的可见缩图只取 JPEG，并验证其文件身份")

// Simulate four blocked grid reads plus one blocked single-photo read.
// A photo cached on the Mac must stay available while those reads are stuck.
let png = NSBitmapImageRep(data: thumbnail)!.representation(using: .png, properties: [:])!
let plain = try (0..<4).map { index -> Shot in
    let name = "plain-\(index).png"
    try png.write(to: pairFolder.appendingPathComponent(name))
    return assemble([["", name]], root: pairFolder.path)[0].browsed(nil)
}
let blockedSource = DispatchSemaphore(value: 0)
let unblock = DispatchSemaphore(value: 0)
let priority = Pipeline { url in
    blockedSource.signal()
    _ = unblock.wait(timeout: .now() + 8)
    return CGImageSourceCreateWithURL(url as CFURL, nil)
}
priority.source = pairFolder.path
priority.reset(pairFolder.path)
priority.preload = 0
var warmed = false
priority.warm([pair[1]], StopFlag()) { _, errors in warmed = errors == 0 }
expect(waitFor { warmed }, "准备隔离本地高清缓存")
priority.update(plain, 0, 1, Array(plain.indices), false, true)
for _ in plain {
    expect(waitFor { blockedSource.wait(timeout: .now()) == .success }, "四个慢速网格读取已启动")
}
priority.update(pair, 0, 1, [], false, false)
expect(waitFor { blockedSource.wait(timeout: .now()) == .success }, "切回单张后已开始读当前原图")
priority.update(pair, 1, 1, [], false, false)
let localHit = waitFor(1) { priority.get(pair[1], .view)?.size.height == 2560 }
for _ in 0...plain.count { unblock.signal() }
expect(localHit, "已离屏的原图和网格读取不能阻塞新选中照片的本地高清缓存")
print("PASS · 先前五个原片读取未返回时，当前高清仍能从本机显示")

// An uncached PNG has no embedded first frame. It needs access to an
// original even with the previous selection and both neighbors still open.
let oldReads = DispatchSemaphore(value: 0)
let finishOld = DispatchSemaphore(value: 0)
let jump = Pipeline { url in
    if url.pathExtension == "JPG" {
        oldReads.signal()
        _ = finishOld.wait(timeout: .now() + 6)
    }
    return CGImageSourceCreateWithURL(url as CFURL, nil)
}
jump.source = "jump"
jump.reset("jump")
jump.preload = 2
jump.update(pair, 0, 1, [], false, false)
for _ in 0..<3 { expect(waitFor { oldReads.wait(timeout: .now()) == .success }, "正在读当前和两张邻图的高清") }
jump.update([plain[0]], 0, 1, [], false, false)
let jumped = waitFor(1) { jump.get(plain[0], .view) != nil }
for _ in 0..<3 { finishOld.signal() }
expect(jumped, "跳转到无内嵌图且尚未缓存的照片不等旧的三张高清")
print("PASS · 无相机预览的新选中照片也有独立读取机会")

// The directory can return only names first. A local hit is display
// data only: no source open, metadata, zoom, shared or failed result.
var nameOnly = pair[1]
nameOnly.unidentified = true
nameOnly.browseVersion = nil
let localNames = Pipeline { _ in expect(false, "名称占位图不得访问原片"); return nil }
localNames.source = pairFolder.path
localNames.update([nameOnly], 0, 1, [0], false, true)
expect(waitFor { localNames.thumbnail(nameOnly)?.size.height == 360 }, "仅有文件名时可直接显示本机已缓存的网格缩图")
localNames.update([nameOnly], 0, 1, [], true, false, info: true)
expect(waitFor { localNames.get(nameOnly, .view)?.size.height == 2560 } &&
       localNames.photoInfo == nil && localNames.get(nameOnly, .detail) == nil && !localNames.failed(nameOnly, .view),
       "名称占位图只能显示已有预览，不能读照片信息、原大或标记失败")
var remoteName = nameOnly
remoteName.sharedRevision = 10
remoteName.sharedDigests = ["B.JPG": "unverified"]
expect(localNames.get(remoteName, .view) == nil && localNames.thumbnail(remoteName) == nil,
       "共享照片不能命中同名的本机显示缓存")
localNames.update([pair[1]], 0, 1, [], false, false)
expect(localNames.get(pair[1], .view)?.size.height == 2560, "核对完成后保持画面连续显示")
localNames.reset(pairFolder.path)
expect(localNames.get(nameOnly, .view) == nil, "主动刷新时丢弃按文件名显示的缓存")
print("PASS · 名称占位图仅可读本机缓存，核对时画面连续，刷新后失效")

// A grid-only visit has not produced a full preview. The camera JPEG
// read for its tile should still be available after reopening the folder.
let quickVisit = Pipeline()
quickVisit.source = pairFolder.path
quickVisit.update(pair, 0, 1, [1], false, true)
expect(waitFor { quickVisit.thumbnail(pair[1])?.size.height == 380 }, "网格已从相机大缩图解码")
let reopenedFrame = Pipeline { _ in expect(false, "重开名称时不得读取原片"); return nil }
reopenedFrame.source = pairFolder.path
// The write is deliberately asynchronous. Allow it to finish between visits.
for _ in 0..<4 {
    reopenedFrame.update([nameOnly], 0, 1, [], false, false)
    if waitFor(0.5, { reopenedFrame.hasCameraFrame(nameOnly) }) { break }
    reopenedFrame.update([], 0, 1, [], false, false)
}
expect(reopenedFrame.hasCameraFrame(nameOnly), "快速略过的照片可在仅有文件名时复用已落盘的相机帧")
expect(reopenedFrame.get(nameOnly, .tile)?.size == NSSize(width: 1080, height: 1616) &&
       reopenedFrame.thumbnail(nameOnly)?.size.height == 380 && reopenedFrame.get(nameOnly, .view) == nil &&
       !reopenedFrame.hasCameraFrame(remoteName), "持久相机帧保留主图方向和独立小图，不冒充高清或共享画面")
expect(reopenedFrame.thumbnail(pair[1])?.size.height == 380, "名称切换到已核对版本时仍以小图绘制胶片带")
let cleared = Pipeline()
cleared.source = pairFolder.path
cleared.update([nameOnly], 0, 1, [], false, false)
// Let the disk lookup finish before its main-thread delivery.
Thread.sleep(forTimeInterval: 0.1)
cleared.reset(pairFolder.path)
RunLoop.main.run(until: Date().addingTimeInterval(0.03))
expect(!cleared.hasCameraFrame(nameOnly), "重置时已完成但尚未交付的相机帧不会重新出现")
print("PASS · 下次打开可直接复用相机 JPEG，仍区分缩图与高清")

let sequence = Pipeline()
var beforeFirstNeighborHD: Int?
sequence.changed = {
    if beforeFirstNeighborHD == nil && pair.dropFirst().contains(where: { sequence.get($0, .view) != nil }) {
        beforeFirstNeighborHD = pair.dropFirst().filter { shot in
            let frame = sequence.get(shot, .view) ?? sequence.get(shot, .tile)
            return (frame?.size.height ?? 0) >= 1616
        }.count
    }
}
var protectedAtRefresh = false
sequence.afterInitialPreview(StopFlag()) {
    protectedAtRefresh = sequence.get(pair[0], .view)?.size.height == 2560 &&
        pair.dropFirst().allSatisfy { sequence.get($0, .tile)?.size.height == 1616 || sequence.get($0, .view) != nil }
}
sequence.update(pair, 0, 1, Array(pair.indices), false, false, info: true)
let nextDeadline = Date().addingTimeInterval(3)
while beforeFirstNeighborHD == nil && Date() < nextDeadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(protectedAtRefresh && beforeFirstNeighborHD == 8,
       "目录刷新前当前图已高清且默认预读八张均可选片，邻图开始完成高清时已有 \(beforeFirstNeighborHD ?? 0) 张")
print("PASS · 当前高清与八张相机内嵌画面先于目录刷新，邻图随后升级高清")

let readyDeadline = Date().addingTimeInterval(3)
while pair.contains(where: { sequence.get($0, .view) == nil }) && Date() < readyDeadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(pair.allSatisfy { sequence.get($0, .view) != nil && !sequence.hasCameraFrame($0) },
       "停留后所有预读图都升级高清，并释放内嵌画面")
print("PASS · 停留后预读图全部升级到高清并释放内嵌画面")

var pending = pair[0]
pending.unidentified = true
pending.browseVersion = nil
let resolving = Pipeline()
resolving.source = pairFolder.path
resolving.reset(pairFolder.path)
resolving.update([pending, pair[1]], 0, 1, [0, 1], true, false, info: true)
let resolveDeadline = Date().addingTimeInterval(3)
while resolving.get(pair[1], .view) == nil && Date() < resolveDeadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(resolving.get(pair[1], .view) != nil && resolving.photoInfo == nil &&
       [Quality.detail, .view, .tile].allSatisfy { !resolving.failed(pending, $0) && resolving.get(pending, $0) == nil },
       "列表中的待确认文件名不显示照片信息、不记作预览失败，已确认的下一张仍能预读")
print("PASS · 待确认的照片不会抢读或进入失败缓存")

// A RAW-only neighbour has no paired camera frame. It still needs its
// first decode before the directory refresh can begin.
let rawName = "Raw.ARW"
try primary.write(to: pairFolder.appendingPathComponent(rawName))
let rawOnly = assemble([["", rawName]], root: pairFolder.path)[0].browsed(nil)
let mixed = Pipeline()
var mixedReady = false
mixed.afterInitialPreview(StopFlag()) { mixedReady = true }
mixed.update([pair[0], rawOnly], 0, 1, [0, 1], false, false)
let mixedDeadline = Date().addingTimeInterval(2)
while !mixedReady && Date() < mixedDeadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(mixedReady && mixed.get(rawOnly, .view)?.size.width == 2560, "没有配对 JPG 的邻图也能预读，目录刷新不挂起")
print("PASS · 混合 RAW 与配对照片时仍能连续选片")

let infoFolder = dir(env["TMPDIR"]!).appendingPathComponent("照片信息", isDirectory: true)
try fm.createDirectory(at: infoFolder, withIntermediateDirectories: true)
func tagged(_ name: String, _ exif: [CFString: Any]) {
    let file = infoFolder.appendingPathComponent(name)
    let out = CGImageDestinationCreateWithURL(file as CFURL, "public.jpeg" as CFString, 1, nil)!
    let image = NSBitmapImageRep(data: thumbnail)!.cgImage!
    CGImageDestinationAddImage(out, image, [kCGImagePropertyExifDictionary: exif] as CFDictionary)
    expect(CGImageDestinationFinalize(out), "生成照片信息样片")
}
tagged("A.ARW", [kCGImagePropertyExifFNumber: 2.8])
try cameraPhoto().write(to: infoFolder.appendingPathComponent("A.JPG"))
tagged("B.ARW", [kCGImagePropertyExifFNumber: 4.0])
tagged("B.JPG", [kCGImagePropertyExifFNumber: 8, kCGImagePropertyExifLensModel: "Kit Lens"])
let infoShots = try SourceFolder(root: infoFolder.path, relative: "", flag: StopFlag()).photos
let inspector = Pipeline()
inspector.source = infoFolder.path
let nextInfo = InfoRequest(shot: infoShots[1], stamp: "v1")
inspector.update(infoShots, 0, 1, [0, 1], false, false, info: true)
// Keep the first frame on the worker side of the handoff. Slow SMB reads
// can exceed the old EXIF timer by the same amount.
Thread.sleep(forTimeInterval: 0.45)
expect(nextInfo.cached() == nil, "首张还没显示时，不应抢读邻图的 RAW 与配对 JPG 来缓存照片信息")
let infoDeadline = Date().addingTimeInterval(3)
while (inspector.photoInfo == nil || nextInfo.cached() == nil) && Date() < infoDeadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(inspector.photoInfo?[.aperture] == "ƒ/2.8" && nextInfo.cached()?[.aperture] == "ƒ/4" &&
       nextInfo.cached()?[.lens] == "Kit Lens", "预览完成后继续按预读范围缓存照片信息，RAW 为准且 JPG 补缺")
print("PASS · 首图优先，保留预读范围内完整的配对照片信息")

let padded = cameraPhoto(type: 0x40010002, orientation: 1, littleEndian: true, padding: 3466)
var requests = [Range<Int>]()
let fast = CameraPreview.image(size: padded.count) { range in
    requests.append(range)
    return padded.subdata(in: range)
}
expect(fast?.width == 1616 && fast?.height == 1080, "小端 MPF 可跳过帧间填充，读取被标记的大缩略图")
expect(requests.count == 2 && requests[0].count <= 128 * 1024 &&
       requests.last == (padded.count - thumbnail.count)..<padded.count, "只读取有界主图头和副帧，不顺序扫描主图")
print("PASS · 读取小端 MPF 的对齐偏移，首屏无需读取完整主图")

func cameraImage(_ data: Data) -> CGImage? {
    CameraPreview.image(size: data.count) { data.subdata(in: $0) }
}
var badVersion = cameraPhoto()
badVersion[64] = 49
expect(cameraImage(badVersion) == nil, "不支持的 MPF 版本不能擅自按标准大缩略图解读")
var badOffset = cameraPhoto()
badOffset.replaceSubrange(120..<124, with: [0xff, 0xff, 0xff, 0xff])
let wide = cameraPhoto(jpeg(1600, 900))
let stereo = cameraPhoto(type: 0x020002)
var corrupted = cameraPhoto()
corrupted[corrupted.count - 1] = 0
for invalid in [primary, badOffset, wide, stereo, corrupted, cameraPhoto(jpeg(160, 120))] {
    expect(cameraImage(invalid) == nil, "普通图、损坏、异视角、比例不符或过小的副帧均不得抢先显示")
}
for (i, invalid) in [primary, wide, stereo, corrupted].enumerated() {
    let name = "fallback\(i).jpg"
    try invalid.write(to: folder.appendingPathComponent(name))
    let shot = assemble([["", name]], root: folder.path)[0].browsed(nil)
    let full = render(Request(shot: shot, quality: .view), preview: { _ in expect(false, "不应显示副帧") })
    expect(full.map { max($0.width, $0.height) } == 2560, "无法使用大缩略图时继续按原方式解码主图")
}
print("PASS · 普通 JPEG、损坏及非预览副帧正常回退")
let detail = render(Request(shot: photo, quality: .detail), preview: { _ in expect(false, "原大查看不得以大缩略图代替") })
expect(detail?.height == 3000, "原大查看保留主图分辨率与方向")
print("PASS · 放大查看保留原图尺寸和方向")
let interrupted = render(Request(shot: photo, quality: .view), preview: { _ in
    try! primary.write(to: jpg, options: .atomic)
})
expect(interrupted == nil, "大缩略图和主图之间发生同名替换，不得继续把新图写入旧版本")
let replacement = try SourceFolder(root: folder.path, relative: "", flag: StopFlag()).photos[0]
expect(photo.cacheID != replacement.cacheID && pipe.get(replacement, .tile) == nil && pipe.get(replacement, .view) == nil,
       "同名新版本不得命中前一张的临时预览或高清缓存")
expect(!pipe.hasCameraFrame(photo), "高清预览到来后释放临时大缩略图")
pipe.update([replacement], 0, 1, [], false, false)
expect(waitFor { pipe.get(replacement, .view) != nil } && pipe.get(replacement, .view)?.size.width == 2560,
       "同一窗口已发现原片替换时，路径相同也不能继续使用原来的竖图")
print("PASS · 两阶段绑定同一照片版本，已知替换后按新版本显示")

try padded.write(to: folder.appendingPathComponent("D.jpg"))
let extra = assemble([["", "D.jpg"]], root: folder.path)[0].browsed(nil)
var shared = extra
shared.sharedDigests = ["D.jpg": "invalid"]
expect(CameraPreview.image(for: shared) == nil, "共享照片不可从本机大缩略图入口绕开原有校验")
let resetPipe = Pipeline()
var sawCameraFrame = false
resetPipe.source = folder.path
resetPipe.changed = {
    if resetPipe.hasCameraFrame(extra) {
        sawCameraFrame = true
        resetPipe.reset(folder.path)
        resetPipe.update([replacement], 0, 1, [], false, false)
    }
}
resetPipe.update([extra], 0, 1, [], false, false)
let switched = Date().addingTimeInterval(3)
while resetPipe.get(replacement, .view) == nil && Date() < switched {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(sawCameraFrame && resetPipe.get(replacement, .view)?.size.width == 2560 &&
       resetPipe.get(extra, .tile) == nil && resetPipe.get(extra, .view) == nil, "取消旧预览后只显示新选中的照片")
print("PASS · 取消旧预览与共享验证隔离")

// A mount can report a different version between opening the first screen
// and returning the full listing. An offscreen window has no paint callback
// to restart demand on our behalf.
let libraryRoot = dir(env["TMPDIR"]!).appendingPathComponent("日期", isDirectory: true)
let date = libraryRoot.appendingPathComponent("261221", isDirectory: true)
try fm.createDirectory(at: date, withIntermediateDirectories: true)
let firstFile = date.appendingPathComponent("A.jpg")
try padded.write(to: firstFile)
let tiny = jpeg(16, 12)
for step in 1...11 { try tiny.write(to: date.appendingPathComponent("B\(step).jpg")) }
let db = try Ratings(support.appendingPathComponent("ratings.sqlite"))
let initial = try SourceFolder(root: libraryRoot.path, relative: "261221", flag: StopFlag())
initial.saveHint(directory: db.directory, requested: "261221")
var settings = LibrarySettings()
settings.source = libraryRoot.path
settings.save()
prefs.set(true, forKey: "checkedOriginalSource")
let browser = Browser(db)
browser.sharedDevice = { nil }
var initialKey: String?
browser.pipe.changed = {
    guard initialKey == nil, browser.currentSource?.firstScreen == true, browser.list.count == initial.photos.count,
          let first = browser.current, browser.pipe.hasCameraFrame(first) else { return }
    initialKey = first.cacheID
    try! primary.write(to: firstFile, options: .atomic)
}
browser.startLibrary()
let extended = Date().addingTimeInterval(3)
while (browser.scanning != nil || browser.current.flatMap { browser.pipe.get($0, .view) } == nil) && Date() < extended {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(initialKey != nil && browser.current?.id == initial.photos[0].id && browser.list.count == 12 &&
       browser.current?.cacheID != initialKey, "更新文件夹时保留同一位置，但切换到实际文件版本")
expect(browser.current.flatMap { browser.pipe.get($0, .view) }?.size.width == 2560,
       "首屏变更版本后应主动加载同一位置的新高清图，不能一直等待旧缓存键")
print("PASS · 首屏更新到整个目录时按新版本主动加载高清预览")

// A read-only SMB open may change only the reported JPEG ctime. chmod on
// this isolated fixture makes the same field change independently of mtime.
let mount = dir(env["TMPDIR"]!).appendingPathComponent("远端模型", isDirectory: true)
try fm.createDirectory(at: mount, withIntermediateDirectories: true)
let rawFile = mount.appendingPathComponent("Shot.ARW")
let cameraFile = mount.appendingPathComponent("Shot.JPG")
try Data("pair".utf8).write(to: rawFile)
// Two different real change times must remain distinguishable.
try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_500_000_000)], ofItemAtPath: rawFile.path)
try padded.write(to: cameraFile)
func currentPair() -> Shot {
    assemble([["", "Shot.ARW", "Shot.JPG"]], root: mount.path)[0].browsed(nil)
}
let fromDirectory = currentPair()
try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: cameraFile.path)
let readBack = currentPair()
expect(fromDirectory.browseVersion?.jpeg?.stamp == readBack.browseVersion?.jpeg?.stamp &&
       fromDirectory.browseVersion?.jpeg != readBack.browseVersion?.jpeg,
       "小图库仅变更 JPG 的 ctime")
expect(CameraPreview.currentAfterDecode(fromDirectory, onSMB: { _ in true }),
       "仅 SMB 预览读取后出现 JPG 的 ctime 漂移仍可显示高清画面")
expect(!CameraPreview.currentAfterDecode(fromDirectory) && !fromDirectory.browseVersion!.matches(fromDirectory) &&
       fromDirectory.browseID != readBack.browseID, "本机预览、评分键和原有版本检查均继续严格匹配 ctime")
try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: rawFile.path)
expect(!CameraPreview.currentAfterDecode(readBack, onSMB: { _ in true }), "配对主原片的 ctime 变化不能套用 JPG 例外")
let beforeReplace = currentPair()
try padded.write(to: cameraFile, options: .atomic)
expect(!CameraPreview.currentAfterDecode(beforeReplace, onSMB: { _ in true }), "原名原尺寸原内容的另一个文件也不可套用 SMB 例外")
print("PASS · 仅容许 SMB 浏览解码后同一 JPEG 的 ctime 漂移")

let viewer = Browser(try Ratings(support.appendingPathComponent("mark.sqlite")))
viewer.library = [beforeReplace, extra]
viewer.recount()
viewer.rebuild()
viewer.togglePeople()
let loading = viewer.inspectorView
let failed = Date().addingTimeInterval(3)
while !viewer.notice.contains("已变化或暂时不可读") && Date() < failed {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(viewer.notice.contains("已变化或暂时不可读") && viewer.peopleEditor == nil &&
       viewer.inspectorView != nil && viewer.inspectorView !== loading,
       "原片确实已替换时，标注栏退出读取状态，允许重试")
viewer.showPeople(beforeReplace)
viewer.select(1)
viewer.showPeople(extra)
let resumed = Date().addingTimeInterval(3)
while viewer.peopleEditor == nil && Date() < resumed {
    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
}
expect(viewer.peopleEditor?.shot.id == extra.id && viewer.peopleEditor?.active == true,
       "读取期间切换照片，旧结果不覆盖当前标注")
print("PASS · 原片替换后标注可重试，切片后只打开当前画面")

// smbfs reports mtime for ctime in a directory listing, then exposes the
// actual change time after the RAW and JPG have each been read.
for url in [rawFile, cameraFile] {
    try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: url.path)
}
func directoryMember(_ name: String) -> BrowseVersion.Member? {
    var info = stat()
    guard lstat(mount.appendingPathComponent(name).path, &info) == 0 else { return nil }
    info.st_ctimespec = info.st_mtimespec
    return BrowseVersion.Member(info)
}
let listed = currentPair().browsed(nil, member: directoryMember)
expect(CameraPreview.currentAfterDecode(listed, onSMB: { _ in true }),
       "SMB 目录给出的 RAW 和 JPG 变更时间都是修改时间，读取后仍可显示配对预览")
let expectedFrame = currentPair().identified(nil, checkGroup: true)
let fromSMB = try? listed.identifiedForAction(onSMB: { _ in true })
expect(fromSMB?.frameVersion == expectedFrame.frameVersion && fromSMB?.annotationVersion != nil &&
       fromSMB?.evidence == expectedFrame.evidence, "SMB 标注核验整组原片，读取时间差不影响真实画面")
let ratings = viewer.db
try ratings.index([listed], receipts: [:])
let edit = try ratings.set(listed, 4)
expect(edit.localOnly && ratings.identities.cached[listed.id] == nil, "选片打星仍只用目录版本")
try ratings.index([fromSMB!], receipts: [:])
let reopened = try Ratings(ratings.url)
expect(reopened.value(expectedFrame) == 4 && ratings.value(listed) == 4 &&
       reopened.identities.pendingLocal[edit.key] == nil, "读取标注后先前打的星接续到核验过的真实照片")
expect(CameraPreview.image(for: listed, onSMB: { _ in true })?.width == 1616 &&
       CameraPreview.image(for: listed) == nil, "相机大缩略图也可以使用 SMB 目录的临时时间，其他卷仍严格检查")
expect((try? listed.identifiedForAction()) == nil &&
       (try? beforeReplace.identifiedForAction(onSMB: { _ in true })) == nil,
       "本机时间不匹配或 SMB 文件已替换时不能标注")
var sharedListing = listed
sharedListing.sharedRevision = 7
sharedListing.sharedDigests = ["Shot.ARW": "invalid"]
expect((try? sharedListing.identifiedForAction(onSMB: { _ in true })) == nil &&
       !CameraPreview.currentAfterDecode(sharedListing, onSMB: { _ in true }),
       "共享照片不能走 SMB 本机选片的时间例外")
print("PASS · SMB 配对预览、标注与已打星级接续，保留真实文件摘要")

let rediscovered = currentPair().browsed(reopened.identities.cached[listed.id], onSMB: { _ in true },
                                        member: directoryMember)
let proposed = try reopened.change(rediscovered, to: 5)
expect(reopened.value(rediscovered) == 4 && rediscovered.needsIdentity && rediscovered.frameVersion == nil &&
       proposed.localOnly &&
       RatingSnapshot(reopened, includingPrevious: false).knownStars(rediscovered) == 0,
       "重开 SMB 文件夹可见上次核验的星级，写入、共享和 Lightroom 仍需本次核验")

// On the mounted share, opening each photo can expose a second real
// change time after the first full read, even with every FileStamp intact.
let firstRead = listed.identified(nil, checkGroup: true)
for url in [rawFile, cameraFile] {
    try fm.setAttributes([.posixPermissions: 0o440], ofItemAtPath: url.path)
}
let settled = currentPair()
expect(settled.browseVersion?.primary.stamp == firstRead.evidence?.stamp &&
       settled.browseVersion?.jpeg?.stamp == firstRead.evidence?.companions?["Shot.JPG"]?.stamp &&
       !settled.browseVersion!.primary.matches(firstRead.evidence!) &&
       !settled.browseVersion!.jpeg!.matches(firstRead.evidence!.companions!["Shot.JPG"]!),
       "模拟 SMB 上读取后 RAW 和 JPG 仅实际 ctime 再次变化")
let confirmed = listed.browseVersion?.verified(firstRead, onSMB: { _ in true })
expect(confirmed?.key == listed.browseID, "SMB 目录临时时间后出现两次实际时间，内容相同仍能打开标注并接续评分")
print("PASS · SMB 完整读回内容不变时可确认标注所需的版本")
var afterAnnotation = firstRead
afterAnnotation.browseVersion = confirmed
expect(confirmed?.matches(afterAnnotation, onSMB: { _ in true }) == true &&
       CameraPreview.currentAfterDecode(afterAnnotation, onSMB: { _ in true }) &&
       confirmed?.matches(afterAnnotation) == false && !CameraPreview.currentAfterDecode(afterAnnotation),
       "关闭标注后已核验的 SMB 画面仍能显示高清预览，本地检查不受影响")

// A reopened page can already have real change times on both members.
let ratedSnapshot = RatingSnapshot(reopened)
try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: cameraFile.path)
let verifiedAgain = try? settled.identifiedForAction(onSMB: { _ in true }, previous: ratedSnapshot)
expect(verifiedAgain?.frameVersion == expectedFrame.frameVersion &&
       (try? settled.identifiedForAction(onSMB: { _ in true })) == nil &&
       (try? settled.identifiedForAction(previous: ratedSnapshot))?.frameVersion == expectedFrame.frameVersion,
       "SMB 与本机仅属性变化时，完整读回匹配已有摘要才确认")
print("PASS · 重开有记录的 SMB 原片后重新核对完整画面")

// One changed byte in the padding is enough to invalidate the exact
// JPEG even though it renders the same and the RAW is still identical.
let priorJPEG = try FileStamp.read(cameraFile)
var changedJPEG = padded
changedJPEG[padded.count - thumbnail.count - 1] ^= 1
try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cameraFile.path)
try changedJPEG.write(to: cameraFile)
try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: cameraFile.path)
expect(try FileStamp.read(cameraFile) == priorJPEG &&
       listed.browseVersion?.verified(firstRead, onSMB: { _ in true }) == nil &&
       (try? settled.identifiedForAction(onSMB: { _ in true }, previous: ratedSnapshot)) == nil,
       "JPG 原地替换并恢复时间后，二次读回和旧画面核对都须拒绝")
try padded.write(to: cameraFile)
try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: cameraFile.path)
print("PASS · 配对 JPG 变更不能接续旧画面")

let local = currentPair()
let original = try FileStamp.read(rawFile)
try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rawFile.path)
try Data("swap".utf8).write(to: rawFile)
try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: rawFile.path)
let changed = local.browsed(expectedFrame.evidence)
expect(try FileStamp.read(rawFile) == original && local.browseID != changed.browseID &&
       changed.evidence == nil && reopened.value(changed) == 0 &&
       (try? local.identifiedForAction()) == nil && (try? local.identifiedForAction(onSMB: { _ in true })) == nil &&
       listed.browseVersion?.verified(firstRead, onSMB: { _ in true }) == nil &&
       (try? local.identifiedForAction(onSMB: { _ in true }, previous: ratedSnapshot)) == nil,
       "同大小原地换图并还原修改时间，两个真实 ctime 仍要严格区分")
print("PASS · 同大小恢复 mtime 的换图不继承评分、标注或整组证据")
expect((try? rediscovered.identifiedForAction(onSMB: { _ in true })) == nil,
       "即使目录只给出临时时间，原片内容改变时也不能使用先前的评分提示确认新图")
print("PASS · 重开 SMB 文件夹只显示历史评分，写入和共享仍需核验相同内容")
