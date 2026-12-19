import AppKit
import CoreImage
import ImageIO

enum Quality: Int { case tile, view, detail }
struct Request {
    let shot: Shot
    let quality: Quality
    var key: String { String(quality.rawValue) + shot.id }
}
private let context = CIContext(options: [.cacheIntermediates: false])
private func image(_ data: Data, _ maxSide: Int, orientation: Int = 0) -> CGImage? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return decode(src, maxSide, orientation)
}
private func decode(_ src: CGImageSource, _ maxSide: Int, _ orientation: Int = 0) -> CGImage? {
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxSide,
        kCGImageSourceCreateThumbnailWithTransform: orientation == 0, kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    if orientation > 1 && orientation <= 8 {
        let ci = CIImage(cgImage: cg).oriented(forExifOrientation: Int32(orientation))
        return context.createCGImage(ci, from: ci.extent)
    }
    return cg
}
private func compress(_ cg: CGImage, _ quality: Double) -> Data? {
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    return CGImageDestinationFinalize(dest) ? out as Data : nil
}
private func embedded(_ path: String, small: Bool) -> CGImage? {
    guard let handle = try? FileHandle(forReadingFrom: file(path)) else { return nil }
    defer { try? handle.close() }
    guard var b = try? handle.read(upToCount: small ? 65536 : 524288), b.count > 128 else { return nil }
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
                    as CFDictionary)
        }
    } else if small, b[0] == 255, b[1] == 216, let s = CGImageSourceCreateWithData(b as CFData, nil) {
        return CGImageSourceCreateThumbnailAtIndex(
            s, 0,
            [kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
                as CFDictionary)
    } else {
        return nil
    }
    guard start > 0, size > 100, start + size < 16 * 1024 * 1024 else { return nil }
    if b.count < start + size, let more = try? handle.read(upToCount: start + size - b.count) { b.append(more) }
    guard start + size <= b.count else { return nil }
    return image(b.subdata(in: start..<start + size), small ? 300 : 2560, orientation: rot)
}
func render(_ req: Request, opened: ((String, CGImageSource) -> Void)? = nil) -> CGImage? {
    let s = req.shot
    let tile = req.quality == .tile
    if req.quality != .detail, ["arw", "raf", "jpg", "jpeg"].contains(ext(s.main)),
        let fast = embedded(s.path(s.main), small: tile)
    {
        return fast
    }
    var names = [s.jpg ?? s.main]
    if names[0] != s.main { names.append(s.main) }
    for name in names {
        if let src = CGImageSourceCreateWithURL(
            file(s.path(name)) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let cg = decode(src, tile ? 380 : req.quality == .detail ? 16000 : 2560)
        {
            opened?(s.path(name), src)
            return cg
        }
    }
    return nil
}
final class Pipeline {
    private let details = NSCache<NSString, NSImage>()
    private let previews = NSCache<NSString, NSImage>()
    private let tiles = NSCache<NSString, NSImage>()
    private let normal = DispatchQueue(label: "luma.read", qos: .userInitiated, attributes: .concurrent)
    private let disk = DispatchQueue(label: "luma.disk", qos: .utility)
    private var running = [String: Quality]()
    private var failures = [String: Date]()
    private var demand = [Request]()
    private var generation = 0
    private let metadata = InfoLoader()
    var infoUnavailable: Bool { metadata.unavailable }
    var photoInfo: PhotoInfo? { metadata.fields }
    var source = ""
    private var epoch: String {
        prefs.string(forKey: "epoch." + hashName(source)) ?? prefs.string(forKey: "epoch") ?? "v1"
    }
    var changed: (() -> Void)?
    var preload = 8
    private var writes = 0
    init() {
        details.countLimit = 1
        previews.totalCostLimit = 480 * 1024 * 1024
        tiles.totalCostLimit = 72 * 1024 * 1024
        try? fm.createDirectory(at: cacheBase, withIntermediateDirectories: true)
        disk.async { Self.trim() }
    }
    private static func trim() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let paths = try? fm.contentsOfDirectory(at: cacheBase, includingPropertiesForKeys: keys) else {
            return
        }
        var files = [(URL, Date, Int)]()
        var size = 0
        for url in paths where ["jpg", "json"].contains(url.pathExtension) {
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
    }
    func reset(_ root: String) {
        if source == root { metadata.update([], stamp: "", changed: changed) }
        generation += 1
        prefs.set(UUID().uuidString, forKey: "epoch." + hashName(root))
        details.removeAllObjects()
        previews.removeAllObjects()
        tiles.removeAllObjects()
        failures.removeAll()
        demand = []
    }
    func get(_ s: Shot, _ q: Quality) -> NSImage? {
        (q == .tile ? tiles : q == .detail ? details : previews).object(
            forKey: Request(shot: s, quality: q).key as NSString)
    }
    func failed(_ s: Shot, _ q: Quality) -> Bool {
        if let d = failures[Request(shot: s, quality: q).key] { return d.timeIntervalSinceNow > -20 }
        return false
    }
    func retry() {
        metadata.update([], stamp: "", changed: changed)
        changed?()
        failures.removeAll()
        pump()
    }
    func update(_ list: [Shot], _ index: Int, _ direction: Int, _ visible: [Int], _ detail: Bool, _ grid: Bool, info: Bool = false) {
        demand = []
        guard list.indices.contains(index) else { metadata.update([], stamp: "", changed: changed); return }
        func add(_ i: Int, _ q: Quality) {
            if list.indices.contains(i) { demand.append(Request(shot: list[i], quality: q)) }
        }
        add(index, .view)
        if detail { add(index, .detail) }
        if !grid {
            for j in 1...max(1, preload) where preload > 0 {
                add(index + direction * j, .view)
                if j <= 2 { add(index - direction * j, .view) }
            }
        }
        let photos = info && !grid ? demand.filter { $0.quality == .view }.map(\.shot) : []
        metadata.update(photos, stamp: photos.isEmpty ? "" : epoch, changed: changed)
        for i in visible.sorted(by: { abs($0 - index) < abs($1 - index) }) { add(i, .tile) }
        pump()
    }
    private func pump() {
        for (i, r) in demand.enumerated() {
            if running.count >= 5 { return }
            let q = r.quality
            let key = r.key
            let s = r.shot
            if running[key] != nil || get(s, q) != nil || failed(s, q) { continue }
            if q == .tile {
                if running.values.filter({ $0 == .tile }).count >= 2 { continue }
                if running[Request(shot: s, quality: .view).key] != nil || get(s, .view) != nil { continue }
            } else if i > 0 && running.values.filter({ $0 != .tile }).count >= 3 {
                continue
            }
            running[key] = q
            let gen = generation
            let stamp = epoch
            let reuse = q == .view ? metadata.sourceStore : nil
            normal.async { [self] in
                autoreleasepool {
                    let url = cacheBase.appendingPathComponent(hashName(stamp + key) + ".jpg", isDirectory: false)
                    var cg: CGImage?
                    if q != .detail, let data = try? Data(contentsOf: url) { cg = image(data, 3000) }
                    if cg == nil && q == .tile {
                        let larger = cacheBase.appendingPathComponent(
                            hashName(stamp + Request(shot: s, quality: .view).key) + ".jpg", isDirectory: false)
                        if let data = try? Data(contentsOf: larger) { cg = image(data, 360) }
                    }
                    let hit = cg != nil
                    if !hit {
                        cg = render(r) { path, src in
                            reuse?.setObject(src, forKey: (stamp + path) as NSString)
                        }
                    }
                    let result = cg
                    DispatchQueue.main.async { [self] in
                        running.removeValue(forKey: key)
                        if gen == generation {
                            if let pic = result {
                                failures.removeValue(forKey: key)
                                let ns = NSImage(cgImage: pic, size: NSSize(width: pic.width, height: pic.height))
                                (q == .tile ? tiles : q == .detail ? details : previews).setObject(
                                    ns, forKey: key as NSString, cost: pic.bytesPerRow * pic.height)
                                if !hit && q != .detail {
                                    writes += 1
                                    let trim = writes % 500 == 0
                                    disk.async {
                                        try? compress(pic, q == .tile ? 0.8 : 0.92)?.write(
                                            to: url, options: .atomic)
                                        if trim { Self.trim() }
                                    }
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
        }
    }
}

extension Pipeline {
    func warm(_ shots: [Shot], _ stop: StopFlag, info: Bool = false, progress: @escaping (Int, Int) -> Void) {
        let stamp = epoch
        let session = metadata.session
        DispatchQueue.global(qos: .utility).async {
            var missed = 0
            for (index, shot) in shots.enumerated() {
                if stop.value { return }
                autoreleasepool {
                    let req = Request(shot: shot, quality: .view)
                    let url = cacheBase.appendingPathComponent(
                        hashName(stamp + req.key) + ".jpg", isDirectory: false)
                    defer {
                        if info && !stop.value && !session.value {
                            let request = InfoRequest(shot: shot, stamp: stamp)
                            if request.cached() == nil && request.read() == nil { missed += 1 }
                        }
                    }
                    if fm.fileExists(atPath: url.path) { return }
                    guard let pic = render(req), !stop.value, let data = compress(pic, 0.92) else {
                        missed += 1
                        return
                    }
                    do { try data.write(to: url, options: .atomic) } catch { missed += 1 }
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
