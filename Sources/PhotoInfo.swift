import AppKit
import ImageIO

enum PhotoField: String, Codable {
    case dimensions, size, camera, lens, captured, focalLength, equivalent, aperture, shutter
    case iso, compensation, program, metering, whiteBalance, flash
}
typealias PhotoInfo = [PhotoField: String]

private func imageTags(_ url: URL, opened: CGImageSource? = nil) -> [CFString: Any]? {
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = opened ?? CGImageSourceCreateWithURL(url as CFURL, options),
        let tags = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any]
    else { return nil }
    return tags
}

// Camera-local dates and numeric values stay independent of display formatting.
// Share immutable capture data across the scope, date, result and identity indexes.
final class Capture: Codable, Equatable {
    let day: String?
    let captured: String?
    let camera: String?
    let lens: String?
    let focalLength: Double?
    let equivalent: Double?
    let companion: FileStamp?

    init(day: String? = nil, camera: String? = nil, lens: String? = nil, focalLength: Double? = nil,
         equivalent: Double? = nil, companion: FileStamp? = nil, captured: String? = nil) {
        self.captured = captured
        self.day = day
        self.camera = camera
        self.lens = lens
        self.focalLength = focalLength
        self.equivalent = equivalent
        self.companion = companion
    }

    static func == (lhs: Capture, rhs: Capture) -> Bool {
        lhs === rhs || (lhs.day == rhs.day && lhs.captured == rhs.captured && lhs.camera == rhs.camera && lhs.lens == rhs.lens
            && lhs.focalLength == rhs.focalLength && lhs.equivalent == rhs.equivalent && lhs.companion == rhs.companion)
    }

    func discrepancy(with other: Capture) -> String? {
        var fields = [String]()
        if let camera, let model = other.camera, camera.caseInsensitiveCompare(model) != .orderedSame { fields.append("机型") }
        if let captured, let time = other.captured, captured != time { fields.append("拍摄时间") }
        if let focalLength, let length = other.focalLength, abs(focalLength - length) > 1 { fields.append("焦距") }
        return fields.isEmpty ? nil : "RAW 与 JPG 的" + fields.joined(separator: "、") + "不一致"
    }

    func supplement(_ extra: Capture, stamp: FileStamp) -> Capture {
        Capture(day: day ?? extra.day, camera: camera ?? extra.camera, lens: lens ?? extra.lens,
                focalLength: focalLength ?? extra.focalLength, equivalent: equivalent ?? extra.equivalent,
                companion: stamp, captured: captured ?? extra.captured)
    }

    static func read(_ url: URL) -> Capture? {
        guard let tags = imageTags(url) else { return nil }
        let exif = tags[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = tags[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        func positive(_ key: CFString) -> Double? {
            guard let n = exif[key] as? NSNumber, n.doubleValue.isFinite, n.doubleValue > 0 else { return nil }
            return n.doubleValue
        }
        func text(_ value: Any?) -> String? {
            guard let s = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }
        return Capture(day: text(exif[kCGImagePropertyExifDateTimeOriginal]).flatMap { canonicalDate(String($0.prefix(10))) },
                       camera: text(tiff?[kCGImagePropertyTIFFModel]), lens: text(exif[kCGImagePropertyExifLensModel]),
                       focalLength: positive(kCGImagePropertyExifFocalLength), equivalent: positive(kCGImagePropertyExifFocalLenIn35mmFilm),
                       captured: text(exif[kCGImagePropertyExifDateTimeOriginal]))
    }
}

private func properties(_ url: URL, opened: CGImageSource?) -> PhotoInfo? {
    guard let tags = imageTags(url, opened: opened) else { return nil }
    let exif = tags[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
    let tiff = tags[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
    var fields = PhotoInfo()
    func number(_ key: CFString) -> NSNumber? { exif[key] as? NSNumber }
    func positive(_ key: CFString) -> Double? {
        guard let v = number(key)?.doubleValue, v.isFinite, v > 0 else { return nil }
        return v
    }
    if let w = tags[kCGImagePropertyPixelWidth] as? Int, let h = tags[kCGImagePropertyPixelHeight] as? Int {
        fields[.dimensions] = String(format: "%d × %d · %.1f MP", w, h, Double(w) * Double(h) / 1e6)
    }
    if let n = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
        fields[.size] = ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }
    fields[.camera] = tiff?[kCGImagePropertyTIFFModel] as? String
    fields[.lens] = exif[kCGImagePropertyExifLensModel] as? String
    fields[.captured] = exif[kCGImagePropertyExifDateTimeOriginal] as? String
    fields[.focalLength] = positive(kCGImagePropertyExifFocalLength).map { String(format: "%g mm", $0) }
    fields[.equivalent] = positive(kCGImagePropertyExifFocalLenIn35mmFilm).map { String(format: "%g mm", $0) }
    fields[.aperture] = positive(kCGImagePropertyExifFNumber).map { String(format: "ƒ/%g", $0) }
    fields[.shutter] = positive(kCGImagePropertyExifExposureTime).map {
        let reciprocal = 1 / $0
        if $0 <= 0.5 && abs(reciprocal.rounded() - reciprocal) < 0.01 {
            return String(format: "1/%.0f s", reciprocal)
        }
        return String(format: "%g s", $0)
    }
    fields[.iso] = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.stringValue
    fields[.compensation] = number(kCGImagePropertyExifExposureBiasValue).map { String(format: "%+.1f EV", $0.doubleValue) }
    fields[.program] = number(kCGImagePropertyExifExposureProgram).flatMap {
        [1:"M", 2:"P", 3:"A", 4:"S", 5:"创意", 6:"运动", 7:"人像", 8:"风景"][$0.intValue]
    }
    fields[.metering] = number(kCGImagePropertyExifMeteringMode).flatMap {
        [1:"平均", 2:"中央重点", 3:"点测光", 4:"多点", 5:"矩阵", 6:"局部"][$0.intValue]
    }
    fields[.whiteBalance] = number(kCGImagePropertyExifWhiteBalance).map { $0.intValue == 0 ? "自动" : "手动" }
    fields[.flash] = number(kCGImagePropertyExifFlash).map { $0.intValue & 1 == 1 ? "已闪光" : "未闪光" }
    return fields.filter { !$0.value.isEmpty }
}

struct InfoRequest {
    let shot: Shot
    let stamp: String
    var url: URL {
        cacheBase.appendingPathComponent(hashName(stamp + shot.cacheID + "/" + shot.main) + ".json", isDirectory: false)
    }
    func cached() -> PhotoInfo? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PhotoInfo.self, from: data)
    }
    func read(using sources: NSCache<NSString, CGImageSource>? = nil) -> PhotoInfo? {
        func readFile(_ name: String) -> PhotoInfo? {
            guard (try? shot.validateShared(name)) != nil else { return nil }
            let path = shot.path(name)
            return properties(file(path), opened: sources?.object(forKey: (stamp + shot.cacheID + path) as NSString))
        }
        var fields = readFile(shot.main)
        if shot.paired, let jpg = shot.jpg {
            // Temporary read failures must not become permanent metadata for the pair.
            guard let extra = readFile(jpg) else { return fields }
            let shooting = extra.filter { $0.key != .dimensions && $0.key != .size }
            guard fields != nil else { return shooting }
            fields?.merge(shooting) { primary, _ in primary }
        }
        if let fields, !fields.isEmpty { try? JSONEncoder().encode(fields).write(to: url, options: .atomic) }
        return fields
    }
}

final class InfoLoader {
    private let opened = NSCache<NSString, CGImageSource>()
    var sourceStore: NSCache<NSString, CGImageSource>? { requestIDs.isEmpty ? nil : opened }
    init() { opened.countLimit = 4 }
    private var requestIDs = [String]()
    private let background = DispatchQueue(label: "luma.exif.preload", qos: .utility)
    private let foreground = DispatchQueue(label: "luma.exif.current", qos: .userInitiated)
    private var pending = StopFlag()
    private(set) var session = StopFlag()
    private(set) var fields: PhotoInfo?
    private(set) var unavailable = false
    #if LUMA2
    private var waiting = [String: () -> Void]()

    func previewFinished(_ shot: Shot) {
        waiting.removeValue(forKey: shot.cacheID)?()
    }
    #endif

    func update(_ shots: [Shot], stamp: String, changed: (() -> Void)?) {
        let ids = shots.map { stamp + $0.cacheID }
        guard ids != requestIDs else { return }
        requestIDs = ids
        #if LUMA2
        waiting.removeAll()
        #endif
        pending.stop()
        pending = StopFlag()
        fields = nil
        unavailable = false
        guard let first = shots.first else {
            opened.removeAllObjects()
            session.stop()
            session = StopFlag()
            return
        }
        let sources = opened
        let flag = pending
        let request = InfoRequest(shot: first, stamp: stamp)
        func publish(_ result: PhotoInfo?) {
            let missing = result == nil && access(first.path(first.main), R_OK) != 0
            DispatchQueue.main.async { [weak self] in
                guard !flag.value else { return }
                self?.unavailable = missing
                self?.fields = result ?? [:]
                changed?()
            }
        }
        let current = DispatchWorkItem {
            guard !flag.value else { return }
            publish(request.cached() ?? request.read(using: sources))
        }
        // Cached fields are local and available even when a share is offline.
        foreground.async {
            if !flag.value, let cached = request.cached() {
                current.cancel()
                publish(cached)
            }
        }
        let preload: (Shot) -> Void = { shot in
            guard !flag.value else { return }
            autoreleasepool {
                let next = InfoRequest(shot: shot, stamp: stamp)
                if next.cached() == nil { _ = next.read(using: sources) }
            }
        }
        #if LUMA2
        // Fixed delays expire before the first frame on a cold share.
        // Wait for each decode to supply its already-open JPEG instead.
        if first.browseVersion != nil {
            waiting[first.cacheID] = { [foreground] in foreground.async(execute: current) }
            for shot in shots.dropFirst() {
                waiting[shot.cacheID] = { [background] in background.async { preload(shot) } }
            }
            return
        }
        #endif
        foreground.asyncAfter(deadline: .now() + 0.15, execute: current)
        background.asyncAfter(deadline: .now() + 0.18) {
            for shot in shots.dropFirst() { preload(shot) }
        }
    }
}
