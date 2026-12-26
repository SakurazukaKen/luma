import AppKit
import CoreImage
import ImageIO

enum Quality: Int { case tile, view, detail }
struct Request {
    let shot: Shot
    let quality: Quality
    var key: String {
        #if LUMA2
        if shot.unidentified == true { return pendingKey }
        #endif
        return String(quality.rawValue) + shot.cacheID
    }
    #if LUMA2
    var pendingKey: String { "name:" + diskKey }
    func cameraURL(_ stamp: String) -> URL {
        Request(shot: shot, quality: .view).cacheURL(stamp)
            .deletingPathExtension().appendingPathExtension("camera")
    }
    var diskKey: String { String(quality.rawValue) + shot.previewCacheID }
    #else
    var diskKey: String { key }
    #endif
    func cacheURL(_ stamp: String) -> URL {
        #if LUMA2
        if quality == .tile {
            if let frame = shot.frameVersion { return OfflineThumbnails.file(frame) }
            return cacheBase.appendingPathComponent(hashName(stamp + diskKey) + ".thumb", isDirectory: false)
        }
        #endif
        return cacheBase.appendingPathComponent(hashName(stamp + diskKey) + ".jpg", isDirectory: false)
    }
}
private let context = CIContext(options: [.cacheIntermediates: false])
private func image(_ data: Data, _ maxSide: Int, orientation: Int = 0) -> CGImage? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return decode(src, maxSide, orientation)
}
func decode(_ src: CGImageSource, _ maxSide: Int, _ orientation: Int = 0) -> CGImage? {
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxSide,
        kCGImageSourceCreateThumbnailWithTransform: orientation == 0, kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    if orientation > 1 && orientation <= 8 {
        #if LUMA2
        return CameraPreview.oriented(cg, orientation)
        #else
        let ci = CIImage(cgImage: cg).oriented(forExifOrientation: Int32(orientation))
        return context.createCGImage(ci, from: ci.extent)
        #endif
    }
    return cg
}
func compressPreview(_ cg: CGImage, _ quality: Double) -> Data? {
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    return CGImageDestinationFinalize(dest) ? out as Data : nil
}
private func embedded(_ path: String, small: Bool) -> CGImage? {
    guard let handle = try? FileHandle(forReadingFrom: file(path)) else { return nil }
    defer { try? handle.close() }
    return embeddedPreview(small: small) { try? handle.read(upToCount: $0) }?.image
}

// The analysis reader supplies bytes from its already authorized file handle.
func embeddedPreview(small: Bool, inspectFrame: (CGImageSource) -> Void = { _ in },
                     read: (Int) -> Data?) -> (image: CGImage, orientation: Int)? {
    guard var b = read(small ? 65536 : 524288), b.count > 128 else { return nil }
    func u16(_ pos: Int) -> Int { Int(b[pos]) | Int(b[pos + 1]) << 8 }
    func u32(_ pos: Int) -> Int { u16(pos) | u16(pos + 2) << 16 }
    func be32(_ pos: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(b[pos + $1]) } }
    var start = 0
    var size = 0
    var rot = 0
    var base = 0
    if small, let exif = b.range(of: Data([69, 120, 105, 102, 0, 0])), exif.upperBound + 8 < b.count,
        u32(exif.upperBound) == 0x002A_4949, u32(0) != 0x002A_4949
    {
        base = exif.upperBound
    }
    if u32(base) == 0x002A_4949 {
        var p = base + u32(base + 4)
        for i in 0...(small ? 1 : 0) {
            guard p > 0, p + 2 < b.count else { return nil }
            let end = p + 2 + u16(p) * 12
            guard end + 4 <= b.count else { return nil }
            start = 0
            size = 0
            for j in stride(from: p + 2, to: end, by: 12) {
                switch u16(j) {
                case 274: rot = u16(j + 8)
                case 513: start = base + u32(j + 8)
                case 514: size = u32(j + 8)
                default: break
                }
            }
            if i == 0 { p = base + u32(end) }
        }
    } else if b.starts(with: "FUJIFILM".utf8) {
        start = be32(84)
        size = be32(88)
        if small, start + 100 < b.count,
            let s = CGImageSourceCreateWithData(b.subdata(in: start..<b.count) as CFData, nil)
        {
            return CGImageSourceCreateThumbnailAtIndex(
                s, 0,
                [kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
                    as CFDictionary).map { ($0, 0) }
        }
    } else if small, b[0] == 255, b[1] == 216, let s = CGImageSourceCreateWithData(b as CFData, nil) {
        return CGImageSourceCreateThumbnailAtIndex(
            s, 0,
            [kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
                as CFDictionary).map { ($0, 0) }
    } else {
        return nil
    }
    guard start > 0, size > 100, start + size < 16 * 1024 * 1024 else { return nil }
    if b.count < start + size, let more = read(start + size - b.count) { b.append(more) }
    guard start + size <= b.count else { return nil }
    let bytes = b.subdata(in: start..<start + size)
    guard let src = CGImageSourceCreateWithData(bytes as CFData, nil),
          let cg = decode(src, small ? 300 : 2560, rot) else { return nil }
    inspectFrame(src)
    return (cg, rot == 0 ? exifOrientation(src) : rot)
}

func exifOrientation(_ src: CGImageSource) -> Int {
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    return props?[kCGImagePropertyOrientation] as? Int ?? 1
}
private func openPreviewSource(_ url: URL) -> CGImageSource? {
    CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
}

// Keep both stages tied to the same checked request. A camera frame
// can be displayed before this request gets a turn to decode the primary.
private struct PreviewRead {
    let request: Request
    let frame: CGImage?

    init?(_ request: Request, camera: Bool, snapshot: ((Data) -> Void)? = nil) {
        self.request = request
        #if LUMA2
        let s = request.shot
        // The MPF reader pins and checks the JPEG before and after reading.
        // A display-only grid tile need not stat the paired RAW again.
        let tile = camera && request.quality == .tile && s.usesPathPreview && s.browseVersion != nil && s.jpg != nil
        guard s.unidentified != true, tile || s.browseVersion?.matches(s) != false else { return nil }
        frame = camera && request.quality != .detail
            ? CameraPreview.image(for: s, maxSide: request.quality == .tile ? 380 : 2048, snapshot: snapshot) : nil
        if tile && frame == nil && s.browseVersion?.matches(s) == false { return nil }
        #else
        frame = nil
        #endif
    }

    func decoded(opened: ((String, CGImageSource) -> Void)?, afterCamera: Bool = false,
                 cancelled: () -> Bool = { false }, openSource: (URL) -> CGImageSource? = openPreviewSource) -> CGImage? {
        let req = request
        let s = req.shot
        let tile = req.quality == .tile
        if tile, let frame { return frame }
        #if !LUMA2
        guard (try? s.validateShared(s.main)) != nil else { return nil }
        if req.quality != .detail, ["arw", "raf", "jpg", "jpeg"].contains(ext(s.main)),
            let fast = embedded(s.path(s.main), small: tile)
        {
            return fast
        }
        #endif
        var names = [s.jpg ?? s.main]
        if names[0] != s.main { names.append(s.main) }
        for name in names {
            guard !cancelled() else { return nil }
            #if LUMA2
            // The JPEG can be decoded without fetching the paired RAW over SMB.
            // Validate the displayed member against a shared snapshot if present.
            guard (try? s.validateShared(name)) != nil else { continue }
            if req.quality != .detail, ["arw", "raf"].contains(ext(name)) || (tile && name == s.jpg),
               let fast = embedded(s.path(name), small: tile) { return fast }
            #else
            if name != s.main && (try? s.validateShared(name)) == nil { continue }
            #endif
            if let src = openSource(file(s.path(name))), !cancelled(),
                let cg = decode(src, tile ? 380 : req.quality == .detail ? 16000 : 2560)
            {
                guard !cancelled() else { return nil }
                #if LUMA2
                if frame != nil || afterCamera, !CameraPreview.currentAfterDecode(s) { return nil }
                #endif
                opened?(s.path(name), src)
                return cg
            }
        }
        return nil
    }
}

func render(_ req: Request, opened: ((String, CGImageSource) -> Void)? = nil,
            preview: ((CGImage) -> Void)? = nil) -> CGImage? {
    guard let read = PreviewRead(req, camera: preview != nil) else { return nil }
    if let frame = read.frame { preview?(frame) }
    return read.decoded(opened: opened)
}
final class Pipeline {
    private let details = NSCache<NSString, NSImage>()
    private let previews = NSCache<NSString, NSImage>()
    private let tiles = NSCache<NSString, NSImage>()
    private let disk = DispatchQueue(label: "luma.disk", qos: .utility)
    #if LUMA2
    // Disk lookups never queue behind a network read. Keep costly original
    // decodes bounded even when previously selected photos are slow to open.
    private static func workers(_ count: Int) -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = count
        return queue
    }
    private let local = workers(4)
    private let selected = workers(2)
    private let cameras = workers(2)
    private let originals = workers(2)
    private let thumbnails = workers(4)
    var workingRequests: [Request] {
        demand.filter { running[$0.key]?.operation.isExecuting == true }
    }
    var loadingMetadata: Bool { metadata.sourceStore != nil && metadata.fields == nil }
    private var running = [String: (operation: BlockOperation, queue: OperationQueue)]()
    private var cacheMisses = Set<String>()
    private var withoutCamera = Set<String>()
    private var settling: DispatchWorkItem?
    private let foreground = DispatchGroup()
    private var busy = false {
        didSet {
            guard oldValue != busy else { return }
            if busy { foreground.enter() } else { foreground.leave() }
        }
    }
    deinit { if busy { foreground.leave() } }

    private var recentVersions = [String: BrowseVersion]()

    // A name alone is useful during listing. When the directory has
    // positively reported a replacement, invalidate that path's displays.
    // Ignore ctime: smbfs can change it merely by opening the JPEG.
    private func observe(_ shot: Shot) {
        guard let version = shot.browseVersion, shot.usesPathPreview else { return }
        let id = shot.previewCacheID
        let prior = recentVersions[id]
        guard prior?.key != version.key else { return }
        if recentVersions.count >= 4096 { recentVersions.removeAll(keepingCapacity: true) }
        recentVersions[id] = version
        guard let prior, prior.primary.stamp != version.primary.stamp || prior.jpeg?.stamp != version.jpeg?.stamp
        else { return }
        let view = Request(shot: shot, quality: .view), tile = Request(shot: shot, quality: .tile)
        cacheMisses.formUnion([view.key, tile.key])
        previews.removeObject(forKey: view.pendingKey as NSString)
        cameraFrames.removeObject(forKey: view.pendingKey as NSString)
        tiles.removeObject(forKey: tile.pendingKey as NSString)
        let stamp = epoch
        disk.async {
            for url in [view.cacheURL(stamp), tile.cacheURL(stamp), view.cameraURL(stamp)] {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func discardOldRequests() {
        let wanted = Set(demand.map(\.key))
        for (key, op) in running where !wanted.contains(key) {
            op.operation.cancel()
            running.removeValue(forKey: key)
        }
        cacheMisses.formIntersection(wanted)
        withoutCamera.formIntersection(wanted)
    }
    #else
    private let normal = DispatchQueue(label: "luma.read", qos: .userInitiated, attributes: .concurrent)
    private var running = [String: Quality]()
    #endif
    private var failures = [String: Date]()
    private var demand = [Request]()
    private var generation = 0
    #if LUMA2
    // Keep a small history for quick reversals without treating a camera
    // frame as a finished view or retaining everything we have browsed.
    private final class CameraFrame {
        let read: PreviewRead?
        let picture: NSImage
        init(_ read: PreviewRead?, _ frame: CGImage) {
            self.read = read
            picture = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
        }
    }
    private let cameraFrames = NSCache<NSString, CameraFrame>()
    private func cameraFrame(_ shot: Shot) -> CameraFrame? {
        guard shot.sharedDigests == nil, shot.sharedRevision == nil else { return nil }
        if shot.unidentified != true, let frame = cameraFrames.object(forKey: shot.cacheID as NSString) { return frame }
        guard shot.usesPathPreview else { return nil }
        return cameraFrames.object(forKey: Request(shot: shot, quality: .view).pendingKey as NSString)
    }
    func hasCameraFrame(_ shot: Shot) -> Bool { cameraFrame(shot) != nil }

    func receivedThumbnails(_ frames: Set<String>) {
        var refresh = false
        for request in demand {
            guard let frame = request.shot.frameVersion, frames.contains(frame) else { continue }
            failures.removeValue(forKey: request.key)
            cacheMisses.remove(request.key)
            refresh = true
        }
        if refresh { pump(); changed?() }
    }

    func needsThumbnailVersion(_ shot: Shot) -> Bool {
        shot.unidentified == true && cacheMisses.contains(Request(shot: shot, quality: .tile).key)
    }

    func thumbnail(_ shot: Shot) -> NSImage? {
        guard shot.unidentified != true || shot.usesPathPreview else { return nil }
        return stored(shot, .tile) ?? cameraFrame(shot)?.picture ?? stored(shot, .view)
    }

    // Only a fully identified, upright preview may carry face coordinates.
    // Never use a path-only hit or a provisional camera frame here.
    func peoplePreview(_ shot: Shot) -> (CGImage?, URL)? {
        guard shot.frameVersion != nil, shot.unidentified != true else { return nil }
        let request = Request(shot: shot, quality: .view)
        let picture = previews.object(forKey: request.key as NSString)
        return (picture?.cgImage(forProposedRect: nil, context: nil, hints: nil), request.cacheURL(epoch))
    }

    // Rendering several full previews into a 102-point filmstrip makes
    // Core Animation repeatedly colour-convert millions of invisible pixels.
    // Scale the decoded, oriented image once on the worker, retaining its
    // RGB profile. The full preview and the originals are untouched.
    private static func tile(_ image: CGImage) -> CGImage? {
        let side = max(image.width, image.height)
        guard side > 380 else { return image }
        let width = max(1, (image.width * 380 + side / 2) / side)
        let height = max(1, (image.height * 380 + side / 2) / side)
        let color = image.colorSpace
        guard let space = color?.model == .rgb ? color : CGColorSpace(name: CGColorSpace.displayP3),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        bitmap.interpolationQuality = .medium
        bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bitmap.makeImage()
    }

    @discardableResult
    func storeTile(_ tile: CGImage, for shot: Shot) -> NSImage {
        let thumb = NSImage(cgImage: tile, size: NSSize(width: tile.width, height: tile.height))
        tiles.setObject(thumb, forKey: Request(shot: shot, quality: .tile).key as NSString,
                        cost: tile.bytesPerRow * tile.height)
        return thumb
    }

    private var gridCount: Int?
    private var initialPreview: (flag: StopFlag, startListing: () -> Void, needsPrimary: Bool)?

    func afterInitialPreview(_ flag: StopFlag, startListing: @escaping () -> Void) {
        initialPreview = (flag, startListing, false)
        // Grid sizing and visible file checks follow the initial empty
        // update. An offscreen window may never produce a first paint.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [weak self] in
            guard let self, gridCount != nil, let initial = initialPreview, initial.flag === flag else { return }
            initialPreview = nil
            if !flag.value { initial.startListing() }
        }
    }
    #endif
    private let metadata = InfoLoader()
    var infoUnavailable: Bool { metadata.unavailable }
    var photoInfo: PhotoInfo? { metadata.fields }
    var source = ""
    var epoch: String {
        prefs.string(forKey: "epoch." + hashName(source)) ?? prefs.string(forKey: "epoch") ?? "v1"
    }
    var changed: (() -> Void)?
    var preload = 8
    #if !LUMA2
    private var writes = 0
    #endif
    private let openSource: (URL) -> CGImageSource?
    init(openSource: @escaping (URL) -> CGImageSource? = openPreviewSource) {
        self.openSource = openSource
        details.countLimit = 1
        previews.totalCostLimit = 480 * 1024 * 1024
        tiles.totalCostLimit = 72 * 1024 * 1024
        #if LUMA2
        try? fm.createDirectory(at: OfflineThumbnails.directory, withIntermediateDirectories: true)
        cameraFrames.countLimit = 24
        cameraFrames.totalCostLimit = 192 * 1024 * 1024
        #endif
        try? fm.createDirectory(at: cacheBase, withIntermediateDirectories: true)
        disk.async { Self.trim() }
    }
    private func store(_ url: URL, thumbnail: Bool = false, _ bytes: @escaping () -> Data?) {
        #if LUMA2
        disk.async {
            autoreleasepool {
                guard let data = bytes() else { return }
                if thumbnail {
                    try? data.write(to: url, options: .atomic)
                } else {
                    try? PreviewBudget.write(data, to: url)
                }
            }
        }
        #else
        disk.async { [self] in
            autoreleasepool { try? bytes()?.write(to: url, options: .atomic) }
            writes += 1
            if writes % 500 == 0 { Self.trim() }
        }
        #endif
    }
    private static func trim() {
        #if LUMA2
        _ = PreviewBudget.canStore()
        #else
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let paths = try? fm.contentsOfDirectory(at: cacheBase, includingPropertiesForKeys: keys) else {
            return
        }
        var files = [(URL, Date, Int)]()
        var size = 0
        for url in paths where ["jpg", "json", "camera"].contains(url.pathExtension) {
            if let v = try? url.resourceValues(forKeys: Set(keys)), let n = v.fileSize,
                let d = v.contentModificationDate
            {
                size += n
                files.append((url, d, n))
            }
        }
        if size > 4_000_000_000 {
            for (u, _, n) in files.sorted(by: { $0.1 < $1.1 }) where size > 3_500_000_000 {
                try? fm.removeItem(at: u)
                size -= n
            }
        }
        #endif
    }
    func reset(_ root: String) {
        if source == root { metadata.update([], stamp: "", changed: changed) }
        generation += 1
        prefs.set(UUID().uuidString, forKey: "epoch." + hashName(root))
        details.removeAllObjects()
        previews.removeAllObjects()
        #if LUMA2
        cameraFrames.removeAllObjects()
        recentVersions.removeAll()
        busy = false
        #endif
        tiles.removeAllObjects()
        failures.removeAll()
        demand = []
        #if LUMA2
        discardOldRequests()
        #endif
    }
    func get(_ s: Shot, _ q: Quality) -> NSImage? {
        #if LUMA2
        guard s.unidentified != true || (s.usesPathPreview && q != .detail) else { return nil }
        if q == .tile, let frame = cameraFrame(s) { return frame.picture }
        #endif
        return stored(s, q)
    }
    private func stored(_ s: Shot, _ q: Quality) -> NSImage? {
        let request = Request(shot: s, quality: q)
        let cache = q == .tile ? tiles : q == .detail ? details : previews
        if let image = cache.object(forKey: request.key as NSString) { return image }
        #if LUMA2
        // Preserve a displayed name-only hit across the listing handoff.
        if q != .detail && s.unidentified != true && s.usesPathPreview {
            return cache.object(forKey: request.pendingKey as NSString)
        }
        #endif
        return nil
    }
    func failed(_ s: Shot, _ q: Quality) -> Bool {
        #if LUMA2
        guard s.unidentified != true else { return false }
        #endif
        if let d = failures[Request(shot: s, quality: q).key] { return d.timeIntervalSinceNow > -20 }
        return false
    }
    func retry() {
        metadata.update([], stamp: "", changed: changed)
        changed?()
        failures.removeAll()
        pump()
    }
    func update(_ list: [Shot], _ index: Int, _ direction: Int, _ visible: [Int], _ detail: Bool, _ grid: Bool,
                info: Bool = false, tiles: [Int: Shot] = [:]) {
        #if LUMA2
        let previous = demand.first
        gridCount = grid ? visible.count : nil
        #endif
        demand = []
        guard list.indices.contains(index) else {
            metadata.update([], stamp: "", changed: changed)
            #if LUMA2
            discardOldRequests()
            pump()
            #endif
            return
        }
        func add(_ i: Int, _ q: Quality) {
            guard list.indices.contains(i) else { return }
            let shot = q == .tile ? tiles[i] ?? list[i] : list[i]
            let request = Request(shot: shot, quality: q)
            #if LUMA2
            guard shot.unidentified != true || (shot.usesPathPreview && (q == .tile || (q == .view && i == index)))
            else { return }
            observe(shot)
            if shot.unidentified != true && shot.usesPathPreview && cacheMisses.contains(request.pendingKey) {
                cacheMisses.insert(request.key)
            }
            #endif
            demand.append(request)
        }
        #if LUMA2
        // A grid can scroll independently of its selection. Only visible
        // tiles are needed until we switch back to a single photo.
        if !grid { add(index, .view) }
        #else
        add(index, .view)
        #endif
        let currentRequested = !demand.isEmpty && demand.first?.shot.unidentified != true
        if detail && currentRequested { add(index, .detail) }
        if !grid {
            for j in 1...max(1, preload) where preload > 0 {
                add(index + direction * j, .view)
                if j <= 2 { add(index - direction * j, .view) }
            }
        }
        let photos = currentRequested && info && !grid ? demand.filter { $0.quality == .view }.map(\.shot) : []
        metadata.update(photos, stamp: photos.isEmpty ? "" : epoch, changed: changed)
        for i in visible.sorted(by: { abs($0 - index) < abs($1 - index) }) { add(i, .tile) }
        #if LUMA2
        discardOldRequests()
        if previous?.quality == .view, let first = demand.first, first.quality == .view, previous?.key != first.key {
            // Do not open a new full JPEG for every keyboard repeat. A
            // missing first frame, zoom or a local hit never waits for this.
            settling?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.settling = nil
                self?.pump()
            }
            settling = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: work)
        }
        #endif
        pump()
    }
    private func finish(_ operation: BlockOperation, key: String) -> Bool {
        #if LUMA2
        // Cancelling an already completed operation has no effect while its
        // delivery is queued. Only the current owner may publish this key.
        guard running[key]?.operation === operation else { return false }
        #endif
        running.removeValue(forKey: key)
        return true
    }

    private func pump() {
        #if LUMA2
        // A cold SMB enumeration can stall all reads in this folder. Keep
        // the current full image and up to eight nearby camera frames ahead
        // of it. Without embedded frames protect only the first two photos.
        let views = demand.filter { $0.quality == .view && $0.shot.unidentified != true }
        func complete(_ r: Request) -> Bool { get(r.shot, .view) != nil || failed(r.shot, .view) }
        func visible(_ r: Request) -> Bool { hasCameraFrame(r.shot) || complete(r) }
        let currentVisible = views.first.map(visible) ?? true
        let currentComplete = views.first.map(complete) ?? true
        let nearby = views.prefix(9)
        let needsPrimary = initialPreview?.needsPrimary == true ||
            nearby.contains { $0.shot.jpg == nil || $0.shot.browseVersion == nil }
        let nearbyVisible = nearby.prefix(needsPrimary ? 2 : 9).allSatisfy(visible)
        let pendingTiles = gridCount != nil && demand.contains {
            get($0.shot, .tile) == nil && !failed($0.shot, .tile) &&
                ($0.shot.unidentified != true || !cacheMisses.contains($0.key))
        }
        let waitingForDetail = demand.contains {
            $0.quality == .detail && get($0.shot, .detail) == nil && !failed($0.shot, .detail)
        }
        busy = !currentComplete || !nearbyVisible || pendingTiles || waitingForDetail
        if currentComplete {
            for view in views where complete(view) { metadata.previewFinished(view.shot) }
        }
        if let initial = initialPreview {
            let gridReady = gridCount == nil || (gridCount == demand.count && !demand.isEmpty && demand.allSatisfy {
                get($0.shot, .tile) != nil || failed($0.shot, .tile)
            })
            if initial.flag.value { initialPreview = nil }
            else if currentComplete && nearbyVisible && gridReady {
                initialPreview = nil
                initial.startListing()
            }
        }
        #endif
        for (i, r) in demand.enumerated() {
            let q = r.quality
            let key = r.key
            let s = r.shot
            if get(s, q) != nil || failed(s, q) { continue }
            #if LUMA2
            let current = i == 0 || (q == .view && views.first?.key == key)
            if let job = running[key] {
                // Promote queued preloads on selection without duplicating
                // an original that is already being decoded.
                guard current, job.queue === originals || job.queue === cameras,
                      !job.operation.isExecuting, !job.operation.isFinished else { continue }
                job.operation.cancel()
                running.removeValue(forKey: key)
            }
            if q == .tile && views.contains(where: { $0.shot.cacheID == s.cacheID }) { continue }
            let staged = q == .view ? cameraFrame(s) : nil
            let checkDisk = staged == nil && q != .detail && !cacheMisses.contains(key)
            // Names from SourceOrder may display existing cache entries only.
            // A miss remains pending until the source supplies a real version.
            guard checkDisk || s.unidentified != true else { continue }
            let prepare = !checkDisk && q == .view && staged == nil && s.browseVersion != nil && s.jpg != nil &&
                !withoutCamera.contains(key)
            let queue: OperationQueue
            if checkDisk {
                queue = local
            } else if prepare {
                guard current || currentVisible else { continue }
                queue = current ? selected : cameras
            } else if q == .tile {
                guard currentVisible, nearbyVisible else { continue }
                queue = thumbnails
            } else {
                guard current || currentVisible else { continue }
                if staged != nil {
                    if current && settling != nil { continue }
                    if !current && initialPreview != nil && !nearbyVisible { continue }
                }
                queue = current || q == .detail ? selected : originals
            }
            // Limit queued work too, so a change of direction can reorder
            // remaining reads without waiting behind the previous window.
            let urgent = current || q == .detail
            let limit = queue === thumbnails && !views.isEmpty ? 1 : queue.maxConcurrentOperationCount
            if !urgent && running.values.filter({ $0.queue === queue }).count >= limit { continue }
            #else
            if running.count >= 5 { return }
            if running[key] != nil { continue }
            let checkDisk = q != .detail
            if q == .tile {
                if running.values.filter({ $0 == .tile }).count >= 2 { continue }
                if running[Request(shot: s, quality: .view).key] != nil || get(s, .view) != nil { continue }
            } else if i > 0 && running.values.filter({ $0 != .tile }).count >= 3 {
                continue
            }
            running[key] = q
            #endif
            let gen = generation
            let stamp = epoch
            let reuse = q == .view ? metadata.sourceStore : nil
            let operation = BlockOperation()
            operation.addExecutionBlock { [self, weak operation] in
                guard let operation, !operation.isCancelled else { return }
                autoreleasepool {
                    let url = r.cacheURL(stamp)
                    var cg: CGImage?
                    if checkDisk, let data = try? Data(contentsOf: url) { cg = image(data, 3000) }
                    if checkDisk && cg == nil && q == .tile {
                        let larger = Request(shot: s, quality: .view).cacheURL(stamp)
                        if let data = try? Data(contentsOf: larger) {
                            cg = image(data, 360)
                            #if LUMA2
                            if cg != nil { PreviewBudget.used(larger) }
                            #endif
                        }
                    }
                    #if LUMA2
                    if checkDisk, cg == nil, q == .view, let frame = s.frameVersion,
                       let bytes = try? Data(contentsOf: OfflineThumbnails.file(frame)), let thumb = image(bytes, 480) {
                        DispatchQueue.main.async { [self] in
                            guard running[key]?.operation === operation else { return }
                            storeTile(thumb, for: s)
                            changed?()
                        }
                    }
                    if checkDisk, cg != nil, q == .view { PreviewBudget.used(url) }
                    let cameraURL = r.cameraURL(stamp)
                    var cachedFrame: CGImage?
                    if checkDisk && cg == nil && s.usesPathPreview && s.jpg != nil,
                       let bytes = try? Data(contentsOf: cameraURL) {
                        cachedFrame = CameraPreview.cached(bytes, maxSide: q == .tile ? 380 : 2048)
                        if cachedFrame != nil { PreviewBudget.used(cameraURL) }
                        if q == .tile { cg = cachedFrame }
                    }
                    let afterCamera = staged != nil
                    #else
                    let afterCamera = false
                    #endif
                    let hit = cg != nil
                    if !hit {
                        #if LUMA2
                        guard !operation.isCancelled else { return }
                        var snapshot: Data?
                        let read = checkDisk ? nil : staged?.read ?? PreviewRead(r, camera: prepare || q == .tile,
                                                                                snapshot: { snapshot = $0 })
                        guard !operation.isCancelled else { return }
                        if let snapshot, read?.frame != nil, s.usesPathPreview {
                            store(cameraURL) { snapshot }
                        }
                        if checkDisk || prepare {
                            let frame = cachedFrame ?? read?.frame
                            let thumb = frame.flatMap(Self.tile)
                            DispatchQueue.main.async { [self] in
                                guard finish(operation, key: key) else { return }
                                if let frame {
                                    let cacheKey = s.unidentified == true ? r.pendingKey : s.cacheID
                                    cameraFrames.setObject(CameraFrame(read, frame), forKey: cacheKey as NSString,
                                                           cost: frame.bytesPerRow * frame.height)
                                    if let thumb { storeTile(thumb, for: s) }
                                    changed?()
                                } else if checkDisk {
                                    cacheMisses.insert(key)
                                    if s.unidentified == true && q == .tile { changed?() }
                                } else {
                                    withoutCamera.insert(key)
                                    initialPreview?.needsPrimary = true
                                }
                                pump()
                            }
                            return
                        }
                        guard !operation.isCancelled else { return }
                        #else
                        let read = PreviewRead(r, camera: false)
                        #endif
                        cg = read?.decoded(opened: { path, src in
                            reuse?.setObject(src, forKey: (stamp + s.cacheID + path) as NSString)
                        }, afterCamera: afterCamera, cancelled: { operation.isCancelled }, openSource: openSource)
                    }
                    guard !operation.isCancelled else { return }
                    let result = cg
                    #if LUMA2
                    let tile = q == .view ? result.flatMap(Self.tile) : nil
                    #endif
                    DispatchQueue.main.async { [self] in
                        guard finish(operation, key: key) else { return }
                        #if LUMA2
                        cacheMisses.remove(key)
                        withoutCamera.remove(key)
                        #endif
                        if gen == generation {
                            #if LUMA2
                            if q == .view {
                                cameraFrames.removeObject(forKey: s.cacheID as NSString)
                                cameraFrames.removeObject(forKey: r.pendingKey as NSString)
                            }
                            if let tile { storeTile(tile, for: s) }
                            #endif
                            if let pic = result {
                                failures.removeValue(forKey: key)
                                let ns = NSImage(cgImage: pic, size: NSSize(width: pic.width, height: pic.height))
                                (q == .tile ? tiles : q == .detail ? details : previews).setObject(
                                    ns, forKey: key as NSString, cost: pic.bytesPerRow * pic.height)
                                if !hit && q != .detail {
                                    store(url, thumbnail: q == .tile) { compressPreview(pic, q == .tile ? 0.8 : 0.92) }
                                }
                            } else {
                                failures[key] = Date()
                            }
                            changed?()
                        }
                        pump()
                    }
                }
            }
            #if LUMA2
            running[key] = (operation, queue)
            operation.queuePriority = urgent ? .veryHigh : .normal
            operation.qualityOfService = urgent || checkDisk || views.isEmpty ? .userInitiated : .utility
            queue.addOperation(operation)
            #else
            normal.async { operation.start() }
            #endif
        }
    }
}

extension Pipeline {
    func warm(_ shots: [Shot], _ stop: StopFlag, info: Bool = false, progress: @escaping (Int, Int) -> Void) {
        let stamp = epoch
        let session = metadata.session
        #if LUMA2
        let priority = foreground
        #endif
        DispatchQueue.global(qos: .utility).async {
            // Pause only between files, never at a UI or database lock.
            func ready() -> Bool {
                guard (try? stop.checkpoint()) != nil else { return false }
                #if LUMA2
                while !stop.value && priority.wait(timeout: .now() + 0.1) == .timedOut {}
                #endif
                return !stop.value
            }
            var missed = 0
            for (index, shot) in shots.enumerated() {
                guard ready() else { return }
                autoreleasepool {
                    #if LUMA2
                    guard shot.unidentified != true else { missed += 1; return }
                    #endif
                    let req = Request(shot: shot, quality: .view)
                    let url = req.cacheURL(stamp)
                    defer {
                        if info && !session.value && ready() {
                            let request = InfoRequest(shot: shot, stamp: stamp)
                            if request.cached() == nil && request.read() == nil { missed += 1 }
                        }
                    }
                    if fm.fileExists(atPath: url.path) { return }
                    #if LUMA2
                    guard PreviewBudget.canStore() else { missed += 1; return }
                    #endif
                    guard let pic = render(req), !stop.value, let data = compressPreview(pic, 0.92) else {
                        missed += 1
                        return
                    }
                    do {
                        #if LUMA2
                        try PreviewBudget.write(data, to: url)
                        #else
                        try data.write(to: url, options: .atomic)
                        #endif
                    } catch { missed += 1 }
                }
                if index % 250 == 249 { Self.trim() }
                if index % 5 == 0 || index + 1 == shots.count {
                    let errors = missed
                    DispatchQueue.main.async { progress(index + 1, errors) }
                }
            }
            Self.trim()
        }
    }
}

#if LUMA2
extension Browser {
    func cacheLocalThumbnails() {
        guard let state = sharedCheckpoint, state.complete, state.revoked != true, !macLoading, copyCheck == nil,
              state.root == root, thumbnailGeneration != macGeneration else { return }
        thumbnailGeneration = macGeneration
        let photos = mac.managedPhotos
        guard !photos.isEmpty else { return }
        let flag = holds.flag(.thumbnail)
        localThumbnails = flag
        pipe.cacheThumbnails(photos, folder: priorityFolder(under: target.path), flag: flag) { [weak self] in
            if self?.localThumbnails === flag { self?.localThumbnails = nil }
        }
    }
}

extension Pipeline {
    func cacheThumbnails(_ photos: [Shot], folder: String, flag: StopFlag, done: @escaping () -> Void) {
        let stamp = epoch, priority = foreground
        DispatchQueue.global(qos: .background).async {
            defer { DispatchQueue.main.async(execute: done) }
            for preferred in [true, false] {
                for shot in photos {
                    guard (try? flag.checkpoint()) != nil else { return }
                    let inside = folder.isEmpty || shot.folder == folder || shot.folder.hasPrefix(folder + "/")
                    guard inside == preferred, shot.unidentified != true else { continue }
                    let request = Request(shot: shot, quality: .tile)
                    let url = request.cacheURL(stamp)
                    if fm.fileExists(atPath: url.path) { continue }
                    while !flag.value && priority.wait(timeout: .now() + 0.1) == .timedOut {}
                    guard !flag.value else { return }
                    autoreleasepool {
                        guard let tile = render(request), !flag.value, let data = compressPreview(tile, 0.8) else { return }
                        try? data.write(to: url, options: .atomic)
                    }
                }
                if folder.isEmpty { break }
            }
        }
    }
}
#endif
