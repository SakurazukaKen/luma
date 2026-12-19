import AppKit
import ImageIO

enum PhotoField: String, Codable {
    case dimensions, size, camera, lens, captured, focalLength, equivalent, aperture, shutter
    case iso, compensation, program, metering, whiteBalance, flash
}
typealias PhotoInfo = [PhotoField: String]

private func properties(_ url: URL, opened: CGImageSource?) -> PhotoInfo? {
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let source = opened ?? CGImageSourceCreateWithURL(url as CFURL, options),
        let tags = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any]
    else { return nil }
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
        cacheBase.appendingPathComponent(hashName(stamp + shot.id + "/" + shot.main) + ".json", isDirectory: false)
    }
    func cached() -> PhotoInfo? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PhotoInfo.self, from: data)
    }
    func read(using sources: NSCache<NSString, CGImageSource>? = nil) -> PhotoInfo? {
        func readFile(_ name: String) -> PhotoInfo? {
            let path = shot.path(name)
            return properties(file(path), opened: sources?.object(forKey: (stamp + path) as NSString))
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

    func update(_ shots: [Shot], stamp: String, changed: (() -> Void)?) {
        let ids = shots.map { stamp + $0.id }
        guard ids != requestIDs else { return }
        requestIDs = ids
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
        foreground.async { [self] in
            guard !flag.value else { return }
            if let cached = request.cached() { publish(cached) }
            else {
                foreground.asyncAfter(deadline: .now() + 0.15) {
                    guard !flag.value else { return }
                    publish(request.cached() ?? request.read(using: sources))
                }
            }
        }
        background.asyncAfter(deadline: .now() + 0.18) {
            for shot in shots.dropFirst() {
                if flag.value { return }
                autoreleasepool {
                    let next = InfoRequest(shot: shot, stamp: stamp)
                    if next.cached() == nil { _ = next.read(using: sources) }
                }
            }
        }
    }
}
