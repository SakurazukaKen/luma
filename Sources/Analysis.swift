import AppKit
import CryptoKit

// Store beside results. Only an equal version may reuse image-space coordinates.
struct VisualVersion: Codable, Equatable {
    enum Source: String, Codable {
        case jpeg = "JPG"
        case embedded = "RAW 内嵌预览"
        case decoded = "原片解码"
    }
    let source: Source
    let preprocessing: String
    let digest: String
    let orientation: Int
    let width: Int
    let height: Int
}

struct AnalysisInput {
    let image: CGImage
    let version: VisualVersion
    let fileName: String

    // Only a manual comparison opts in. Never part of the persisted visual
    // version, and never taken from the RAW-first group capture or a cache.
    let focal35: Double?

    static func poseFocal35(_ exif: [CFString: Any]?) -> Double? {
        guard let number = exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber,
              CFGetTypeID(number) == CFNumberGetTypeID(), number.doubleValue.isFinite,
              (1...65535).contains(number.doubleValue) else { return nil }
        return number.doubleValue
    }

    // No preview pixels are persisted. A previous version is evidence for
    // comparison only, never a substitute for reading the selected copy.
    func record(for shot: Shot, in directory: URL) throws -> VisualVersion? {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let index = try SemanticIndex(directory: directory.deletingLastPathComponent())
        try index.rememberPreview(shot)
        let url = directory.appendingPathComponent(hashName(shot.id) + ".json")
        let previous = try? JSONDecoder().decode(VisualVersion.self, from: Data(contentsOf: url))
        if previous != version { try JSONEncoder().encode(version).write(to: url, options: .atomic) }
        return previous
    }

    init(_ cg: CGImage, name: String, source: VisualVersion.Source, orientation: Int,
         poseSource: CGImageSource? = nil, embeddedSource: CGImageSource? = nil) throws {
        // Hash exactly the upright sRGB pixels handed to analysis. Neither the
        // filesystem location nor EXIF/IPTC text participates in this version.
        let w = cg.width, h = cg.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let bytes = ctx.data else { throw fault("无法转换分析画面") }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let result = ctx.makeImage() else { throw fault("无法生成分析画面") }
        let digest = withExtendedLifetime(ctx) {
            SHA256.hash(data: Data(bytesNoCopy: bytes, count: w * h * 4, deallocator: .none))
        }
        image = result
        fileName = name
        func equivalent(_ source: CGImageSource) -> Double? {
            let tags = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            return Self.poseFocal35(tags?[kCGImagePropertyExifDictionary] as? [CFString: Any])
        }
        focal35 = poseSource.flatMap(equivalent) ?? embeddedSource.flatMap(equivalent)
        version = VisualVersion(source: source, preprocessing: "sRGB-2560-v1",
            digest: Data(digest).base64EncodedString(), orientation: orientation, width: w, height: h)
    }
}

struct SharedRead: Equatable, Codable {
    let root: String
    let service: String

    func verify(_ folder: URL, token: String?, device: MacDevice?) throws {
        let path = safeParentPath(folder.path)
        let base = safeParentPath(root)
        guard path.caseInsensitiveCompare(base) == .orderedSame ||
                path.range(of: base + "/", options: [.anchored, .caseInsensitive]) != nil else {
            // A second network mount could be an alias for the same share.
            guard try folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
                throw fault("请先同步新的共享来源")
            }
            return
        }
        guard let token, let device = try device ?? MacDevice.saved(), device.serviceID == service,
              try device.call("protection.check", ["token": token])["current"] as? Bool == true else {
            throw fault("共享 AI 权限待核对，请同步共享图库")
        }
    }
}

enum PhotoInputIssue: LocalizedError {
    case missing, changed, excluded, deleted, unverified

    var errorDescription: String? {
        switch self {
        case .missing: return "找不到原片，请检查文件位置"
        case .changed: return "原片已变化，请刷新文件夹后重新选择"
        case .excluded: return "此文件夹已排除 AI 分析，请选择其他文件夹的照片"
        case .deleted: return "当前副本已删除，请检查 Luma 回收站或选择其他照片"
        case .unverified: return "未能核对当前照片，请刷新文件夹后重试"
        }
    }
}

struct AnalysisAccess: Equatable {
    let folders: Set<String>
    var deleted = [String: [String: Int]]()
    var purgedPhotos = Set<String>()
    var token: String?
    var shared: SharedRead?
    var device: MacDevice?
    var browseOnly = Set<String>()

    func allows(_ shot: Shot) -> Bool {
        shot.inheritedAIExclusion != true && exclusion(shot.folder) == nil && visible(shot)
    }

    func visible(_ shot: Shot) -> Bool {
        guard !browseOnly.contains(shot.id) else { return false }
        guard let frames = deleted[shot.id] else { return true }
        guard let frame = shot.frameVersion else { return false }
        guard let revision = frames[frame] else { return true }
        return (shot.sharedRevision ?? 0) > revision
    }

    func exclusion(_ folder: String) -> String? {
        guard !folders.isEmpty else { return nil }
        if let rule = folders.excludingFolder(folder) { return rule }
        // A case-insensitive SMB mount may accept another spelling.
        if let match = folders.first(where: {
            folder.caseInsensitiveCompare($0) == .orderedSame ||
            folder.range(of: $0 + "/", options: [.anchored, .caseInsensitive]) != nil
        }) { return match }
        // F_GETPATH may return /private/var for a path opened through /var.
        if folder.hasPrefix("/private/var/folders/") {
            return folders.excludingFolder(String(folder.dropFirst("/private".count)))
        }
        return nil
    }

    private func checkFolder(_ path: String) throws {
        guard exclusion(path) == nil else { throw fault("此文件夹已排除 AI 分析") }
        var caches = Set([safeParentPath(cacheBase.path)])
        #if LUMA2
        caches.insert(safeParentPath(OfflineThumbnails.directory.path))
        #endif
        guard !isRecyclePath(path), caches.excludingFolder(safeParentPath(path)) == nil,
            !path.split(separator: "/").contains(where: { $0.hasPrefix(".transfer-") })
        else { throw fault("不能使用缓存、传输临时文件或回收站中的内容") }
    }

    func checkRuntime(_ root: URL, models: String = "model") throws {
        for name in [models, ".venv", ".venv/bin/python"] {
            let location = root.appendingPathComponent(name)
            try checkFolder(location.path)
            try checkFolder(location.resolvingSymlinksInPath().path)
        }
    }

    // Resolve neither a link nor a cached preview on behalf of analysis.
    // Check the OS spelling as well (case-insensitive mounts) before reading.
    private func openOriginal(_ url: URL) throws -> FileHandle? {
        guard url.isFileURL, url.path == url.standardizedFileURL.path, !url.path.utf8.contains(0)
        else { throw fault("分析输入路径无效") }
        try checkFolder(url.deletingLastPathComponent().path)
        try shared?.verify(url.deletingLastPathComponent(), token: token, device: device)
        let fd = open(safeParentPath(url.path), O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw fault("无法安全访问分析输入") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
              fcntl(fd, F_GETPATH, &path) == 0 else { throw fault("分析仅可使用普通文件") }
        try checkFolder(file(String(cString: path)).deletingLastPathComponent().path)
        return handle
    }

    // Do not follow a replacement path between claim and commit. A receipt
    // that is still in progress makes the entire group ineligible.
    func stamps(_ shot: Shot, inspect: (String, FileHandle, stat) throws -> Void = { _, _, _ in }) throws -> [FileStamp] {
        guard allows(shot) else { throw fault("该副本已删除或排除") }
        try checkFolder(shot.folder)
        try verifyTransfer(dir(shot.folder), stem: shot.stem) { $0.isSubset(of: shot.files) }
        return try Set([shot.photoName, shot.jpg].compactMap { $0 }).sorted().map { name in
            guard validMember(name, stem: shot.stem), shot.files.contains(name) else { throw PhotoInputIssue.unverified }
            guard let handle = try openOriginal(file(shot.path(name))) else { throw PhotoInputIssue.missing }
            defer { try? handle.close() }
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else { throw fault("无法核验分析输入") }
            let current = try FileStamp(info)
            let prior = name == shot.photoName ? shot.evidence : shot.evidence?.companions?[name]
            if let saved = prior?.stamp, saved != current { throw PhotoInputIssue.changed }
            try inspect(name, handle, info)
            return current
        }
    }

    private func verifyTransfer(_ folder: URL, stem: String, accepts: (Set<String>) -> Bool) throws {
        let marker = folder.appendingPathComponent(TransferReceipt.name(stem))
        if let handle = try openOriginal(marker) {
            defer { try? handle.close() }
            guard let bytes = try handle.read(upToCount: 1024 * 1024), bytes.count < 1024 * 1024,
                  let receipt = try? JSONDecoder().decode(TransferReceipt.self, from: bytes),
                  receipt.complete, receipt.aiExcluded != true, !receipt.files.isEmpty, receipt.files.allSatisfy({ validMember($0, stem: stem) }),
                  accepts(Set(receipt.files)),
                  Set(receipt.files) == Set(receipt.sha256.keys),
                  receipt.sha256.values.allSatisfy({ $0.count == 32 }) else { throw fault("传输尚未核验") }
        }
    }

    func reference(_ url: URL, limit: Int? = nil) throws -> Data {
        let key = url.deletingLastPathComponent().path + "/" + url.deletingPathExtension().lastPathComponent.lowercased()
        guard deleted[key] == nil else { throw fault("不能使用已删除路径作为参考资料") }
        try verifyTransfer(url.deletingLastPathComponent(), stem: url.deletingPathExtension().lastPathComponent) {
            $0.contains(url.lastPathComponent)
        }
        guard let handle = try openOriginal(url) else { throw fault("无法读取参考资料") }
        defer { try? handle.close() }
        if let limit {
            guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else {
                throw fault("请选择不超过 24 MB 的截图")
            }
            return data
        }
        guard let data = try handle.readToEnd() else { throw fault("无法读取参考资料") }
        return data
    }

    func input(_ shot: Shot, forPhotoPose: Bool = false, maxSide: Int = 2560) throws -> AnalysisInput {
        guard allows(shot) else { throw fault("该副本已删除或排除") }
        try checkFolder(shot.folder)
        try verifyTransfer(dir(shot.folder), stem: shot.stem) { $0.isSubset(of: shot.files) }
        guard let name = shot.jpg ?? shot.photoName, validMember(name, stem: shot.stem),
              shot.files.contains(name) else { throw fault("无效照片组") }
        // A failed pair must never silently change the frame used for analysis.
        let unavailable = shot.paired ? "配对 JPG 离线或无法解码，已跳过该张" : "原片离线或无法解码，分析不使用浏览缓存"
        guard let handle = try openOriginal(file(shot.path(name))) else { throw fault(unavailable) }
        defer { try? handle.close() }
        var verified: Data?
        if shot.sharedDigests != nil {
            guard let data = try handle.readToEnd() else { throw fault(unavailable) }
            try shot.validateShared(name, digest: Data(SHA256.hash(data: data)))
            verified = data
        }
        guard let input = try Self.decodeInput(name: name, verified: verified, handle: handle,
                                              raw: name == shot.raw, jpeg: name == shot.jpg, forPhotoPose: forPhotoPose, maxSide: maxSide)
        else { throw fault(unavailable) }
        return input
    }

    static func decodeInput(name: String, verified: Data?, handle: FileHandle? = nil,
                            raw: Bool, jpeg: Bool, forPhotoPose: Bool = false, maxSide: Int = 2560) throws -> AnalysisInput? {
        let useExif = forPhotoPose && verified != nil
        if raw {
            var offset = 0
            var embeddedSource: CGImageSource?
            let preview = embeddedPreview(small: false, inspectFrame: { if useExif { embeddedSource = $0 } }) { count in
                guard let verified else { return try? handle?.read(upToCount: count) }
                defer { offset += count }
                return Data(verified.dropFirst(offset).prefix(count))
            }
            if let preview, usable(preview.image) {
                // Prefer the verified RAW header. Some containers only expose
                // EXIF in the very JPEG used to decode this embedded frame.
                let source = useExif ? verified.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) } : nil
                return try AnalysisInput(preview.image, name: name, source: .embedded,
                                         orientation: preview.orientation, poseSource: source, embeddedSource: embeddedSource)
            }
            if verified == nil { try handle?.seek(toOffset: 0) }
        }
        guard let data = try verified ?? handle?.readToEnd() else { return nil }
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        if raw, let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ] as CFDictionary), usable(cg) {
            return try AnalysisInput(cg, name: name, source: .embedded,
                                     orientation: exifOrientation(src), poseSource: useExif ? src : nil)
        }
        if let cg = decode(src, maxSide) {
            return try AnalysisInput(cg, name: name, source: jpeg ? .jpeg : .decoded,
                orientation: exifOrientation(src), poseSource: useExif ? src : nil)
        }
        return nil
    }

    private static func usable(_ preview: CGImage) -> Bool {
        max(preview.width, preview.height) >= 1024
    }
}

extension AnalysisAccess {
    // Pin local input to the same file digests required of shared originals.
    func verifiedInput(_ shot: Shot, forPhotoPose: Bool = false, maxSide: Int = 2560) throws -> AnalysisInput {
        guard let main = shot.photoName, let digest = shot.evidence?.digest, shot.frameVersion != nil
        else { throw fault("分析前请核验照片") }
        var copy = shot
        copy.sharedDigests = [main: digest]
        if shot.paired, let jpg = shot.jpg { copy.sharedDigests?[jpg] = shot.pairedDigest }
        return try input(copy, forPhotoPose: forPhotoPose, maxSide: maxSide)
    }
}

#if LUMA2
extension AnalysisAccess {
    // Resolve only the two members that define a frame. Keep bytes for
    // decoding the displayed member, never buffer a paired RAW or read XMP.
    func readPoseFrame(_ shot: Shot, previous: RatingSnapshot, flag: StopFlag,
                       authorized: () throws -> Bool) throws -> (Shot, AnalysisInput) {
        guard shot.needsIdentity, let listed = shot.browseVersion, let main = shot.photoName,
              shot.sharedDigests == nil, shot.sharedRevision == nil, allows(shot) else {
            throw fault("原片暂不可用，请检查连接和分析权限")
        }
        try verifyTransfer(dir(shot.folder), stem: shot.stem) { $0.isSubset(of: shot.files) }
        let display = shot.jpg ?? main
        var bytes = Data()
        let jpeg = shot.paired ? JPEGFrame() : nil
        func read(_ name: String, keep: Bool) throws -> PhotoEvidence {
            guard try authorized(), validMember(name, stem: shot.stem), shot.files.contains(name)
            else { throw PhotoInputIssue.unverified }
            guard let handle = try openOriginal(file(shot.path(name))) else { throw PhotoInputIssue.missing }
            defer { try? handle.close() }
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0, let member = BrowseVersion.Member(info),
                  member.stamp == (name == main ? listed.primary.stamp : listed.jpeg?.stamp)
            else { throw fault("当前原片已变化，请重新选择") }
            var digest = SHA256(), count: Int64 = 0
            while count < member.stamp.size {
                try flag.checkpoint()
                try autoreleasepool {
                    guard let chunk = try handle.read(upToCount: 2 * 1024 * 1024), !chunk.isEmpty
                    else { throw fault("无法完整读取原片") }
                    count += Int64(chunk.count)
                    digest.update(data: chunk)
                    if keep { bytes.append(chunk); jpeg?.update(chunk) }
                }
            }
            guard count == member.stamp.size, fstat(handle.fileDescriptor, &info) == 0,
                  try FileStamp(info) == member.stamp else { throw fault("读取期间原片已变化") }
            return PhotoEvidence(digest: Data(digest.finalize()).base64EncodedString(), stamp: member.stamp,
                                 changeSeconds: member.seconds, changeNanos: member.nanos)
        }
        var photo = shot
        var proof = try read(main, keep: display == main)
        if shot.paired { proof.companions = [display: try read(display, keep: true)] }
        photo.evidence = proof
        let verified = listed.verified(photo, onSMB: BrowseDirectory.smbVolume, flag: flag,
                                       priorFrame: previous.priorFrame(shot)) { url, _ in
            try read(url.lastPathComponent, keep: false)
        }
        guard let verified, try authorized() else { throw PhotoInputIssue.unverified }
        guard let input = try Self.decodeInput(name: display, verified: bytes,
                                               raw: display == shot.raw, jpeg: display == shot.jpg, forPhotoPose: true)
        else { throw fault("无法解码当前原片，请检查文件是否完整") }
        photo.browseVersion = verified
        photo.evidence?.jpegFrame = jpeg?.digest(orientation: input.version.orientation)
        return (photo, input)
    }
}
#endif

#if LUMA2
// Per reader, never persisted. On metadata drift only the affected member
// is read, via the same pinned handle that passed the access policy.
final class FrameValidation {
    private var verified = [String: (BrowseVersion.Member, String)]()
    private(set) var bytesRead: Int64 = 0

    func check(_ shot: Shot, access: AnalysisAccess, flag: StopFlag? = nil) throws {
        try flag?.checkpoint()
        _ = try access.stamps(shot) { name, handle, info in
            let path = shot.path(name)
            guard let live = BrowseVersion.Member(info),
                  let prior = name == shot.photoName ? shot.evidence : shot.evidence?.companions?[name],
                  live.stamp == prior.stamp else { throw PhotoInputIssue.unverified }
            if live.matches(prior) { return }
            if let last = verified[path], last.0 == live, last.1 == prior.digest { return }
            var hash = SHA256()
            var size: Int64 = 0
            while let block = try handle.read(upToCount: 2 * 1024 * 1024), !block.isEmpty {
                try flag?.checkpoint()
                hash.update(data: block)
                size += Int64(block.count)
                bytesRead += Int64(block.count)
            }
            var end = stat(), current = stat()
            guard size == live.stamp.size, Data(hash.finalize()).base64EncodedString() == prior.digest,
                  fstat(handle.fileDescriptor, &end) == 0, BrowseVersion.Member(end) == live,
                  lstat(path, &current) == 0, BrowseVersion.Member(current) == live else { throw PhotoInputIssue.changed }
            verified[path] = (live, prior.digest)
        }
    }
}
#endif

// A mounted original may lack reliable change times. During the initial
// full verification retain only block digests. Recheck the header (EXIF)
// and rotate through the rest without rereading a large RAW on every tick.
// New mesh requests still require the full file proof.
struct PoseReadback {
    private struct Block {
        let offset: UInt64
        let count: Int
        let digest: SHA256.Digest
    }
    private var blocks = [String: [Block]]()
    private var changes = [String: timespec]()

    mutating func record(_ name: String, change: timespec, bytes: Data) {
        changes[name] = change
        let last = blocks[name]?.last
        let offset = (last?.offset ?? 0) + UInt64(last?.count ?? 0)
        blocks[name, default: []].append(Block(offset: offset, count: bytes.count, digest: SHA256.hash(data: bytes)))
    }

    func check(_ name: String, handle: FileHandle, info: stat, pass: Int) throws {
        guard let parts = blocks[name], let header = parts.first else { return }
        // smbfs can substitute mtime for ctime, or change ctime on every
        // open. Only a stable, independently reported ctime saves the read.
        let change = info.st_ctimespec, modified = info.st_mtimespec
        if let old = changes[name], change.tv_sec == old.tv_sec, change.tv_nsec == old.tv_nsec,
           change.tv_sec != modified.tv_sec || change.tv_nsec != modified.tv_nsec { return }
        func verify(_ block: Block) throws {
            try handle.seek(toOffset: block.offset)
            guard let bytes = try handle.read(upToCount: block.count), bytes.count == block.count,
                  SHA256.hash(data: bytes) == block.digest else { throw PhotoInputIssue.changed }
        }
        try verify(header)
        if parts.count > 1 { try verify(parts[1 + pass % (parts.count - 1)]) }
    }
}

extension AnalysisAccess {
    // A shared inventory digest alone cannot prove that the current mount
    // still holds that frame. Check every unstamped member via the safe fd.
    func poseStamps(_ shot: Shot, observe: (String, timespec, Data) -> Void = { _, _, _ in }) throws -> [FileStamp] {
        let before = try stamps(shot)
        var unstamped = false
        for name in Set([shot.photoName, shot.jpg].compactMap({ $0 })) {
            let main = name == shot.photoName
            let evidence = main ? shot.evidence : shot.evidence?.companions?[name]
            if evidence?.stamp != nil { continue }
            unstamped = true
            guard let handle = try openOriginal(file(shot.path(name))) else { throw fault("请重新核验画面") }
            defer { try? handle.close() }
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0 else { throw PhotoInputIssue.unverified }
            var digest = SHA256()
            while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
                digest.update(data: data)
                observe(name, info.st_ctimespec, data)
            }
            let expected = main ? shot.evidence?.digest : shot.pairedDigest
            guard Data(digest.finalize()).base64EncodedString() == expected else { throw fault("画面已更换，请刷新") }
        }
        if unstamped, try stamps(shot) != before { throw fault("核验时画面已变化") }
        return before
    }
}

extension AnalysisAccess {
    func temporaryInput(_ url: URL) throws -> AnalysisInput {
        guard try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true,
              let input = try AnalysisAccess.decodeInput(name: "temporary",
                  verified: reference(url, limit: 24 * 1024 * 1024), raw: false, jpeg: false) else {
            throw fault("请选择可读取的本机截图")
        }
        return input
    }
}
