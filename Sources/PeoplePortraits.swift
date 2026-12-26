#if LUMA2
import AppKit

extension PeopleFace {
    // Group names, counts and IDs are not pixel identities. A replacement
    // frame, changed rectangle or different crop algorithm gets a new file.
    var portraitKey: String { frame + ":" + box.map { String($0.bitPattern, radix: 16) }.joined(separator: ".") }
    var portraitURL: URL {
        // Reuse the original slot. The dimension check rejects legacy 256px
        // crops and the next successful write replaces them atomically.
        let name = hashName(frame) + hashName("square-v1-256:" + portraitKey)
        return PreviewBudget.covers.appendingPathComponent(name + ".jpg", isDirectory: false)
    }
}

// The same detached square is used at every display size. Keep I/O off the
// main actor and never put grants, filenames or the source bitmap on disk.
final class PeoplePortraitCache {
    static let side = 384
    private static let writes = DispatchQueue(label: "Luma.people.coverWrites", qos: .utility)
    private let images = NSCache<NSString, CGImage>()
    private let revoked = StopFlag()

    init() { images.totalCostLimit = 96 * 1024 * 1024 }

    var valid: Bool { !revoked.value }

    func revoke() {
        revoked.stop()
        images.removeAllObjects()
    }

    func image(_ key: String) -> CGImage? {
        revoked.value ? nil : images.object(forKey: key as NSString)
    }

    private func keep(_ image: CGImage, key: String) {
        images.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    static func decodeCover(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(src) as String? == "public.jpeg",
              CGImageSourceGetStatus(src) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              info[kCGImagePropertyPixelWidth] as? Int == side,
              info[kCGImagePropertyPixelHeight] as? Int == side else { return nil }
        return decode(src, side)
    }

    func read(_ face: PeopleFace) -> CGImage? {
        guard !revoked.value, !Task.isCancelled else { return nil }
        let key = face.portraitKey
        if let cached = image(key) { return cached }
        let url = face.portraitURL
        guard let data = try? Data(contentsOf: url), let portrait = Self.decodeCover(data),
              !revoked.value, !Task.isCancelled else { return nil }
        keep(portrait, key: key)
        PreviewBudget.used(url)
        return portrait
    }

    func store(_ image: CGImage, for face: PeopleFace, jpeg: Data? = nil) {
        guard !revoked.value else { return }
        keep(image, key: face.portraitKey)
        let url = face.portraitURL
        Self.writes.async { [revoked] in
            guard !revoked.value, let bytes = jpeg ?? compressPreview(image, 0.94) else { return }
            try? fm.createDirectory(at: PreviewBudget.covers, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
            if !revoked.value { try? PreviewBudget.write(bytes, to: url) }
        }
    }

    // Analysis cleanup runs on a worker. Drain older writes before purging.
    static func clearDisk(frames: Set<String>? = nil) throws {
        try writes.sync { try PreviewBudget.removeCovers(frames: frames) }
    }
}

// A slow original read must not delay hits for the next visible row.
actor PeoplePortraits {
    private nonisolated let access: AnalysisAccess
    private nonisolated let cache: PeoplePortraitCache
    private nonisolated let reader = DiskReader()

    struct Remote {
        let device: LibraryDevice
        let token, inventory: String
    }
    private let remote: Remote?

    init(access: AnalysisAccess, cache: PeoplePortraitCache = PeoplePortraitCache(), remote: Remote? = nil) {
        self.remote = remote
        self.access = access
        self.cache = cache
    }

    private nonisolated func allowed(_ face: PeopleFace) -> Bool {
        guard cache.valid, !Task.isCancelled, let shot = face.shot, shot.unidentified != true, shot.frameVersion == face.frame else { return false }
        return access.allows(shot) && NormalizedBox(face.box) != nil
    }

    nonisolated func cached(_ face: PeopleFace) -> CGImage? {
        guard allowed(face) else { return nil }
        return cache.image(face.portraitKey)
    }

    private actor DiskReader {
        func read(_ face: PeopleFace, cache: PeoplePortraitCache) -> CGImage? { cache.read(face) }
    }

    nonisolated func stored(_ face: PeopleFace) async -> CGImage? {
        guard allowed(face) else { return nil }
        return await reader.read(face, cache: cache)
    }

    enum Delivery { case ready, pending, offline, local, unavailable }

    // Shared portraits are produced by the NAS queue. Never start an SMB
    // decode or store a lower resolution fallback while it is working.
    @discardableResult func fetch(_ faces: [PeopleFace]) -> Delivery {
        guard let remote else { return .local }
        guard faces.count <= 4 else { return .unavailable }
        let missing = faces.filter { allowed($0) && cache.read($0) == nil }
        guard !missing.isEmpty, !Task.isCancelled else { return .ready }
        let payload: [String: Any] = ["members": missing.map(\.id), "token": remote.token, "inventory": remote.inventory]
        let reply: [String: Any]
        do { reply = try remote.device.call("faces.portraits", payload) }
        catch DeviceFailure.connection { return .offline }
        catch { return .unavailable }
        guard reply["state"] as? String == "ok", let tiles = reply["tiles"] as? [String: [String: Any]]
        else { return .unavailable }
        var pending = false
        for face in missing {
            guard let tile = tiles[face.id] else { pending = true; continue }
            guard allowed(face), tile["frame"] as? String == face.frame,
                  let box = tile["box"] as? [Double], NormalizedBox(box) != nil,
                  // Group pages cross JSONDecoder; tiles use NSNumber. Allow
                  // only decimal roundoff, keeping the original cache key.
                  zip(box, face.box).allSatisfy({ abs($0 - $1) <= 1e-12 }),
                  let text = tile["jpeg"] as? String,
                  let bytes = Data(base64Encoded: text), let image = PeoplePortraitCache.decodeCover(bytes) else { continue }
            cache.store(image, for: face, jpeg: bytes)
        }
        return pending && reply["cacheOnly"] as? Bool == true ? .pending : .ready
    }

    func image(_ face: PeopleFace, preview: CGImage?, file: URL?, fetchRemote: Bool = true) -> CGImage? {
        guard allowed(face), let shot = face.shot, let box = NormalizedBox(face.box) else { return nil }
        if let existing = cache.read(face) { return existing }
        if fetchRemote {
            fetch([face])
            if let existing = cached(face) { return existing }
        }
        guard remote == nil, shot.sharedRevision == nil, allowed(face) else { return nil }
        // Never persist a magnified crop from the offline whole-photo tile.
        var source = preview
        if source == nil, let file, let data = try? Data(contentsOf: file),
           let src = CGImageSourceCreateWithData(data as CFData, nil) {
            source = decode(src, 2560)
        }
        let side = PeoplePortraitCache.side
        let needsOriginal = source.map { image in
            let rect = box.pixels(width: image.width, height: image.height)
            return max(rect.width, rect.height) * 1.52 < CGFloat(side)
        } ?? true
        if needsOriginal, !Task.isCancelled, let input = try? access.verifiedInput(shot, maxSide: 6144),
           input.fileName == (shot.jpg ?? shot.photoName) {
            source = input.image
        }
        guard cache.valid, !Task.isCancelled, let source, let portrait = Self.crop(source, box: box, size: side) else { return nil }
        cache.store(portrait, for: face)
        return portrait
    }

    private static func crop(_ image: CGImage, box: NormalizedBox, size: Int) -> CGImage? {
        let rect = box.pixels(width: image.width, height: image.height)
        let side = min(CGFloat(min(image.width, image.height)), max(1, ceil(max(rect.width, rect.height) * 1.52)))
        let x = min(CGFloat(image.width) - side, max(0, floor(rect.midX - side / 2)))
        let y = min(CGFloat(image.height) - side, max(0, floor(rect.midY - side * 0.53)))
        // A subimage retains the entire source. Draw a separate small bitmap.
        guard let part = image.cropping(to: CGRect(x: x, y: y, width: side, height: side)),
              let bitmap = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.interpolationQuality = .high
        bitmap.draw(part, in: CGRect(x: 0, y: 0, width: size, height: size))
        return bitmap.makeImage()
    }
}
#endif
