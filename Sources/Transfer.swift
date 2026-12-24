import AppKit
import CryptoKit
import ImageIO

let xmpNS = "http://ns.adobe.com/xap/1.0/"
let rdfNS = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
func ratedXMP(_ original: Data?, _ stars: Int) throws -> Data {
    let template = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="\(rdfNS)"><rdf:Description rdf:about="" xmlns:xmp="\(xmpNS)" xmp:Rating="\(stars)"/></rdf:RDF></x:xmpmeta>
        """
    guard let original else {
        return Data(template.utf8)
    }
    let xml = try XMLDocument(
        data: original, options: [.nodeLoadExternalEntitiesNever, .nodePreserveWhitespace])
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
    return data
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

extension Shot {
    var indexedCaptureDay: String? {
        capture?.day.flatMap(canonicalDate)
            ?? capture?.captured.flatMap { canonicalDate(String($0.prefix(10))) }
    }
}

func captureDay(_ input: BatchInput) throws -> String {
    let shot = input.photo
    if shot.isVideo {
        if let day = input.catalogDate.flatMap(canonicalDate), shot.sharedDigests?[shot.main] != nil { return day }
        if let day = input.video?.captureDay(of: file(shot.path(shot.main))) { return day }
        throw ImportConflict(message: VideoArchive.dateIssue + " · " + shot.main, kind: .videoDate)
    }
    for name in [shot.photoName, shot.paired ? shot.jpg : nil].compactMap({ $0 }) {
        if let day = Capture.read(file(shot.path(name)))?.day { return day }
    }
    // Shot.date is a browsing label and can come from a folder. Only use
    // capture metadata bound to this photo or its matched catalog master.
    if let date = input.catalogDate.flatMap(canonicalDate) ?? shot.indexedCaptureDay { return date }
    throw ImportConflict(message: "拍摄日期待核对 · " + shot.main, kind: .review)
}

enum TransferFailureKind: String, Codable {
    case failed, review, videoDate

    static func legacy(_ message: String) -> Self {
        if message.hasPrefix("视频开录日期待核对") { return .videoDate }
        return message.contains("核对") ? .review : .failed
    }
}

struct ImportConflict: LocalizedError {
    let message: String
    var kind: TransferFailureKind = .failed
    var errorDescription: String? { message }
}

func prepareDestination(_ target: URL, root: String) throws -> URL {
    try requireLiveLibrary()
    let base = target.standardizedFileURL.resolvingSymlinksInPath()
    guard !retiredImportRoot(target), !retiredImportRoot(base) else { throw fault(retiredImportNotice) }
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
    guard shot.folder == root || shot.folder.hasPrefix(root + "/") else { throw fault("来源已切换") }
    guard !retiredImportRoot(destination) else { throw fault(retiredImportNotice) }
    let staged = try StagedGroup(BatchInput(photo: shot, rating: stars), base: destination, nas: false)
    try staged.write(editRating: true) { _,_ in }
    _ = try staged.verify { _,_ in }
    return staged.folder
}
