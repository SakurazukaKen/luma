import AppKit
import CryptoKit
import ImageIO

let defaultTarget = home.appendingPathComponent("ImportPhotos", isDirectory: true)
let xmpNS = "http://ns.adobe.com/xap/1.0/"
let rdfNS = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
func sidecar(_ url: URL, _ stars: Int) throws {
    let template = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="\(rdfNS)"><rdf:Description rdf:about="" xmlns:xmp="\(xmpNS)" xmp:Rating="\(stars)"/></rdf:RDF></x:xmpmeta>
        """
    if !fm.fileExists(atPath: url.path) {
        try Data(template.utf8).write(to: url, options: .withoutOverwriting)
        return
    }
    let xml = try XMLDocument(
        data: Data(contentsOf: url), options: [.nodeLoadExternalEntitiesNever, .nodePreserveWhitespace])
    let nodes = try xml.nodes(forXPath: "//* | //@*")
    let ratings = nodes.filter { $0.localName == "Rating" && $0.uri == xmpNS }
    if ratings.isEmpty {
        guard let rdf = nodes.first(where: { $0.localName == "RDF" && $0.uri == rdfNS }) as? XMLElement else {
            throw fault("无法合并 XMP，已保留原文件")
        }
        let desc = try XMLElement(
            xmlString:
                "<rdf:Description xmlns:rdf=\"\(rdfNS)\" rdf:about=\"\" xmlns:xmp=\"\(xmpNS)\" xmp:Rating=\"\(stars)\"/>"
        )
        rdf.addChild(desc)
    } else {
        for attr in ratings { attr.stringValue = String(stars) }
    }
    let data = xml.xmlData(options: [.nodePreserveWhitespace])
    _ = try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever])
    try data.write(to: url, options: .atomic)
}
func verifiedCopy(_ src: URL, _ dst: URL) throws {
    let before = try fm.attributesOfItem(atPath: src.path)
    guard before[.type] as? FileAttributeType == .typeRegular,
        let size = before[.size] as? NSNumber, size.intValue > 0
    else { throw fault("源文件异常 · " + src.lastPathComponent) }
    let input = try FileHandle(forReadingFrom: src)
    defer { try? input.close() }
    try Data().write(to: dst, options: .withoutOverwriting)
    let out = try FileHandle(forWritingTo: dst)
    defer { try? out.close() }
    var a = SHA256()
    var b = SHA256()
    var count = 0
    while let block = try input.read(upToCount: 2 * 1024 * 1024), !block.isEmpty {
        try out.write(contentsOf: block)
        a.update(data: block)
        count += block.count
    }
    try out.synchronize()
    try out.close()
    let after = try fm.attributesOfItem(atPath: src.path)
    guard count == size.intValue, after[.size] as? NSNumber == size,
        after[.modificationDate] as? Date == before[.modificationDate] as? Date
    else { throw fault("源文件在传输时发生变化") }
    let test = try FileHandle(forReadingFrom: dst)
    defer { try? test.close() }
    while let block = try test.read(upToCount: 2 * 1024 * 1024), !block.isEmpty { b.update(data: block) }
    guard a.finalize() == b.finalize() else { throw fault("SHA-256 校验失败 · " + src.lastPathComponent) }
    if let time = before[.modificationDate] {
        try fm.setAttributes([.modificationDate: time], ofItemAtPath: dst.path)
    }
}

func importRoot(_ stored: String?) -> URL {
    guard let stored, !stored.isEmpty else { return defaultTarget }
    let url = dir(stored).standardizedFileURL
    return url.path == defaultTarget.appendingPathComponent("Luma").path ? defaultTarget : url
}

// Keep camera-local dates independent of the Mac's time zone.
func canonicalDate(_ value: String) -> String? {
    var digits = value
    if value.count == 10 {
        guard ["-", ":"].contains(String(value.dropFirst(4).prefix(1))),
            value.dropFirst(4).first == value.dropFirst(7).first
        else { return nil }
        digits = value.filter { $0 != "-" && $0 != ":" }
    }
    if digits.count == 6 && value.count == 6 { digits = "20" + digits }
    guard digits.count == 8, digits.utf8.allSatisfy({ (48...57).contains($0) }),
        let y = Int(digits.prefix(4)), let m = Int(digits.dropFirst(4).prefix(2)), let d = Int(digits.suffix(2)),
        (1900...2199).contains(y)
    else { return nil }
    let c = Calendar(identifier: .gregorian)
    guard DateComponents(year: y, month: m, day: d).isValidDate(in: c) else { return nil }
    return String(format: "%04d-%02d-%02d", y, m, d)
}

func captureDay(_ shot: Shot, staged: URL) throws -> String {
    for name in [shot.jpg, shot.raw, shot.main].compactMap({ $0 }) {
        let url = staged.appendingPathComponent(name, isDirectory: false)
        guard
            let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
            let value = exif[kCGImagePropertyExifDateTimeOriginal] as? String,
            let date = canonicalDate(String(value.prefix(10)))
        else { continue }
        return date
    }
    for part in shot.folder.split(separator: "/").reversed() {
        if let date = canonicalDate(String(part)) { return date }
    }
    throw ImportConflict(message: "没有明确拍摄日期，已跳过")
}

struct ImportConflict: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func prepareDestination(_ target: URL, root: String) throws -> URL {
    let base = target.standardizedFileURL.resolvingSymlinksInPath()
    let source = dir(root).resolvingSymlinksInPath().path
    guard base.path != source, !base.path.hasPrefix(source + "/") else { throw fault("请选择照片来源之外的本机文件夹") }
    var parent = base
    while parent.path != "/" && !fm.fileExists(atPath: parent.path) { parent.deleteLastPathComponent() }
    guard try parent.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
        throw fault("目的地应为本机磁盘")
    }
    try fm.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

@discardableResult
func transfer(_ shot: Shot, _ stars: Int, root: String, destination: URL) throws -> URL {
    let temp = destination.appendingPathComponent("." + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: temp) }
    guard shot.folder == root || shot.folder.hasPrefix(root + "/") else { throw fault("来源已切换") }
    for name in shot.files {
        try verifiedCopy(file(shot.path(name)), temp.appendingPathComponent(name, isDirectory: false))
    }
    let date = try captureDay(shot, staged: temp)
    var folder = destination
    for component in [String(date.prefix(4)), date] {
        folder = folder.appendingPathComponent(component, isDirectory: true)
        guard folder.resolvingSymlinksInPath().path == folder.path else { throw fault("日期目录指向其他位置，已停止") }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    if let r = shot.raw, ext(r) != "dng" {
        let name = shot.files.first { ext($0) == "xmp" } ?? shot.stem + ".xmp"
        try sidecar(temp.appendingPathComponent(name), stars)
    }
    // Preflight the whole group before moving anything into an existing LrC folder.
    var pending = [(URL, URL)]()
    for src in try fm.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil) {
        let dst = folder.appendingPathComponent(src.lastPathComponent, isDirectory: false)
        if fm.fileExists(atPath: dst.path) {
            let info = try fm.attributesOfItem(atPath: dst.path)
            guard info[.type] as? FileAttributeType == .typeRegular,
                fm.contentsEqual(atPath: src.path, andPath: dst.path)
            else {
                throw ImportConflict(message: "本机同名文件内容不同，已保留原文件 · " + dst.path)
            }
        } else {
            pending.append((src, dst))
        }
    }
    var moved = [URL]()
    do {
        for (src, dest) in pending {
            try fm.moveItem(at: src, to: dest)
            moved.append(dest)
        }
    } catch {
        for url in moved { try? fm.removeItem(at: url) }
        throw error
    }
    return folder
}
