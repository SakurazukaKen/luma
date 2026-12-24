import AppKit
import CryptoKit

// A path or a rating record alone is never evidence of a surviving copy.
struct FileStamp: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let seconds: Int
    let nanos: Int
    let birth: Int
    let birthNanos: Int
    init(_ s: stat) throws {
        guard s.st_mode & S_IFMT == S_IFREG, s.st_size > 0 else { throw fault("不是有效的普通文件") }
        device = s.st_dev
        inode = s.st_ino
        size = s.st_size
        seconds = s.st_mtimespec.tv_sec
        nanos = s.st_mtimespec.tv_nsec
        birth = s.st_birthtimespec.tv_sec
        birthNanos = s.st_birthtimespec.tv_nsec
    }
    static func read(_ url: URL) throws -> FileStamp {
        var s = stat()
        guard lstat(url.path, &s) == 0 else { throw fault("无法读取 " + url.path) }
        return try FileStamp(s)
    }
}

struct Proof: Codable, Equatable {
    let source: URL
    let destination: URL
    let original: FileStamp
    let copy: FileStamp
    let digest: Data
    var sourceDigest: Data? = nil  // XMP rewritten on export
}

typealias Traffic = (Int64, Int64) throws -> Void

// Hash the source during the write pass. Reused targets are read only in the verify pass.
func streamHash(_ url: URL, to target: URL? = nil, pinned: PinnedFile? = nil,
                reserved: (stat) throws -> Void = { _ in }, frame: JPEGFrame? = nil, created: (FileStamp) -> Void = { _ in }, traffic: Traffic = { _,_ in }) throws -> Data {
    let source = try FileStamp.read(url)
    let input = try FileHandle(forReadingFrom: url)
    defer { try? input.close() }
    var output: FileHandle?
    var count: Int64 = 0
    var complete = false
    if let target {
        try requireLiveLibrary()
        // Create and write through the same handle, never reopen by path for writing.
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        let fd: Int32
        if let pinned {
            guard pinned.url == target else { throw fault("目标路径已变化") }
            fd = openat(pinned.fd, pinned.name, flags, 0o666)
        } else { fd = open(target.path, flags, 0o666) }
        guard fd >= 0 else {
            if errno == EEXIST { throw ImportConflict(message: "目标已存在 · " + target.path) }
            throw fault("无法创建文件 · " + String(cString: strerror(errno)) + " · " + target.path)
        }
        output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    defer {
        if !complete, let output, let target {
            // Only discard an interrupted write while we still hold its original descriptor.
            var held = stat(), current = stat()
            if fstat(output.fileDescriptor, &held) == 0, lstat(target.path, &current) == 0,
               current.st_mode & S_IFMT == S_IFREG, current.st_nlink == 1,
               current.st_dev == held.st_dev, current.st_ino == held.st_ino, current.st_size == count {
                if let pinned { unlinkat(pinned.fd, pinned.name, 0) }
                else { unlink(target.path) }
            }
        }
        try? output?.close()
    }
    func setTimestamp(_ output: FileHandle) throws {
        var times = [timeval(), timeval(tv_sec: source.seconds, tv_usec: Int32(source.nanos / 1000))]
        gettimeofday(&times[0], nil)
        guard futimes(output.fileDescriptor, &times) == 0 else { throw fault("无法保留文件时间") }
    }
    if pinned != nil, let output {
        // APFS and HFS+ can lower birth time to match an earlier mtime.
        // Do that before journaling the new inode, before any payload bytes.
        try setTimestamp(output)
        var held = stat()
        guard fstat(output.fileDescriptor, &held) == 0, held.st_nlink == 1 else { throw fault("无法确认新文件身份") }
        try reserved(held)
    }
    var hash = SHA256()
    // FileHandle bridges reads through autoreleased NSData. The worker runs
    // for an entire job, so drain each block before asking for the next one.
    while true {
        let more = try autoreleasepool { () throws -> Bool in
            guard let block = try input.read(upToCount: 2 * 1024 * 1024), !block.isEmpty else { return false }
            try output?.write(contentsOf: block)
            hash.update(data: block)
            frame?.update(block)
            count += Int64(block.count)
            try traffic(Int64(block.count), output == nil ? 0 : Int64(block.count))
            return true
        }
        if !more { break }
    }
    try output?.synchronize()
    guard count == source.size, try FileStamp.read(url) == source else { throw fault("文件在读取时改变 · " + url.path) }
    if let output, let target {
        try setTimestamp(output)
        var held = stat()
        guard fstat(output.fileDescriptor, &held) == 0, held.st_size == count,
              try FileStamp(held) == FileStamp.read(target) else { throw fault("写入时目标文件已替换") }
        created(try FileStamp(held))
        try output.close()
    }
    complete = true
    return Data(hash.finalize())
}

struct BatchInput: Codable {
    let photo: Shot
    let rating: Int
    var catalogDate: String? = nil
    var bytes: Int64 = 0
    var outputStem: String?
    var video: VideoArchive?
}

// On SMB a destination can be visible before readback. Leave pending
// receipts in place on interruption, even when no temporary file survives.
struct TransferReceipt: Codable, Equatable {
    let files: [String]
    var complete = false
    var sha256 = [String: Data]()
    var attempt: UUID?
    var aiExcluded: Bool?
    var videoDay: String?

    static func name(_ stem: String) -> String {
        ".luma-transfer-" + hashName(stem.lowercased().precomposedStringWithCanonicalMapping)
    }

    private static func snapshot(_ url: URL) throws -> (record: Self, data: Data, stamp: FileStamp)? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            if errno == ENOENT { return nil }
            throw fault("无法读取传输记录")
        }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_size < 1024 * 1024,
              let data = try? Data(contentsOf: url),
              let prior = try? JSONDecoder().decode(Self.self, from: data),
              !prior.files.isEmpty, Set(prior.files).count == prior.files.count,
              Set(prior.sha256.keys).isSubset(of: Set(prior.files)),
              prior.sha256.values.allSatisfy({ $0.count == 32 }),
              !prior.complete || prior.sha256.count == prior.files.count
        else { throw ImportConflict(message: "有待核对的传输记录 · " + url.path, kind: .review) }
        return (prior, data, try FileStamp(st))
    }

    static func read(_ url: URL) throws -> Self? {
        try snapshot(url)?.record
    }

    // Group by the same normalized stem as the writer and server. Other
    // photos in this folder remain available even when a receipt is damaged.
    static func visible(_ names: [String], in folder: String, markers: Set<String>) -> [String] {
        let ordinary = names.filter { !$0.hasPrefix(".") }
        guard !markers.isEmpty else { return ordinary }
        var allowed = [String: Bool]()
        let present = Set(ordinary)
        return ordinary.filter { file in
            let stem = (file as NSString).deletingPathExtension.lowercased()
            if let known = allowed[stem] { return known }
            let marker = name(stem)
            if !markers.contains(marker) { allowed[stem] = true; return true }
            let prior = try? read(dir(folder).appendingPathComponent(marker, isDirectory: false))
            let ready = prior?.complete == true && Set(prior?.files ?? []).isSubset(of: present)
            allowed[stem] = ready
            return ready
        }
    }

    struct Publication {
        let stamp: FileStamp
        let data: Data
        let expected: [String: Data]
        let aiExcluded: Bool?
        let previous: (record: TransferReceipt, data: Data, stamps: [String: FileStamp])?

        func owns(_ url: URL) -> Bool {
            guard let current = try? TransferReceipt.snapshot(url) else { return false }
            return current.stamp == stamp && current.data == data
        }

        // Restore only a complete group. Recheck its own hashes, even when the
        // incoming source disagreed or failed before reaching every member.
        func restore(at url: URL, stem: String) throws {
            guard let previous, owns(url) else { return }
            let folder = url.deletingLastPathComponent()
            for (name, original) in previous.stamps {
                guard let digest = previous.record.sha256[name] else { return }
                let file = try PinnedFile(folder.appendingPathComponent(name, isDirectory: false), allowVideo: true)
                try file.verify(original, digest)
            }
            try checkMembers(in: folder, stem: stem, expected: previous.record.files)
            guard owns(url) else { return }
            try previous.data.write(to: url, options: .atomic)
        }
    }

    func begin(at url: URL, existing: [String: FileStamp]) throws -> Publication? {
        try requireLiveLibrary()
        let adding = existing.count < files.count
        var pending = self
        var previous: (record: TransferReceipt, data: Data, stamps: [String: FileStamp])?
        if let prior = try Self.snapshot(url) {
            let names = Set(prior.record.files)
            guard prior.record.complete ? names.isSubset(of: Set(files)) : names == Set(files)
            else { throw ImportConflict(message: "有待核对的传输记录 · " + url.path, kind: .review) }
            if prior.record.complete {
                if !adding { return nil }
                if names == Set(existing.keys) { previous = (prior.record, prior.data, existing) }
            }
            // A missing member of an earlier verified group still has a
            // known digest. Carry it through retries, without marking it ready.
            pending.sha256 = prior.record.sha256
            if prior.record.aiExcluded == true { pending.aiExcluded = true }
            guard try FileStamp.read(url) == prior.stamp else { throw fault("传输记录已变化") }
        } else {
            if !adding { return nil }
        }
        pending.attempt = UUID()
        let data = try JSONEncoder().encode(pending)
        try data.write(to: url, options: .atomic)
        return try Publication(stamp: FileStamp.read(url), data: data, expected: pending.sha256,
                               aiExcluded: pending.aiExcluded, previous: previous)
    }
}

final class StagedGroup {
    let input: BatchInput
    let folder: URL
    let stage: URL
    struct Part {
        let source: URL
        let stamp: FileStamp
        let digest: Data
        let sourceDigest: Data?
        let temp: URL?
        let target: URL
    }
    var parts = [Part]()
    // Some SMB servers cannot do an exclusive rename. On those shares a new
    // file is visible before verification, but is never a receipt until verified.
    private let direct: Bool
    private let receipt: URL
    private let nas: Bool
    var excludeAI = false
    private var publishing: TransferReceipt.Publication?
    private var reused = [String: FileStamp]()
    private var localEdits = [String]()
    private var pending = [URL: FileStamp]()
    var existing: Bool { parts.allSatisfy { $0.temp == nil } }
    let reuseOnly: Bool
    private let preserveEdits: Bool
    private var keepPending = false
    private let resumable: Bool
    init(_ input: BatchInput, base: URL, nas: Bool, direct: Bool = false, plan: TransferDestination? = nil,
         preserveEdits: Bool = false) throws {
        self.preserveEdits = preserveEdits
        resumable = plan != nil && direct && nas
        reuseOnly = plan?.reuseOnly ?? false
        try requireLiveLibrary()
        self.nas = nas
        self.direct = nas && direct
        self.input = input
        let s = input.photo
        guard s.validTransferGroup else { throw fault("无效传输清单") }
        guard s.files.allSatisfy({ s.validTransferMember(input.destinationName($0), stem: input.destinationStem) }) else {
            throw fault("目标组名无效")
        }
        let path = try plan?.folder ?? Self.directory(input, base: base)
        receipt = path.appendingPathComponent(TransferReceipt.name(input.destinationStem), isDirectory: false)
        folder = path
        stage = path.appendingPathComponent(".transfer-" + UUID().uuidString, isDirectory: true)
    }

    static func directory(_ input: BatchInput, base: URL, checkFolder: ((URL) throws -> Void)? = nil) throws -> URL {
        let s = input.photo
        let day = try captureDay(input)
        let components = [String(day.prefix(4)), day] + (s.isVideo ? ["video"] : [])
        try checkFolder?(components.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) })
        var path = base
        for component in components {
            path = path.appendingPathComponent(component, isDirectory: true)
            guard path.resolvingSymlinksInPath().path == path.path, !isRecyclePath(path.path) else { throw fault("无效目标目录") }
            if !fm.fileExists(atPath: path.path) { try fm.createDirectory(at: path, withIntermediateDirectories: false) }
        }
        guard path.path != dir(s.folder).resolvingSymlinksInPath().path else { throw fault("来源和目标相同") }
        return path
    }

    func write(editRating: Bool, checkMount: () throws -> Void = {},
               reserve: ((URL, Int64) throws -> Void)? = nil, traffic: Traffic) throws {
        var written = false
        defer { if !written { rollback() } }
        let s = input.photo
        try checkMembers(in: dir(s.folder), stem: s.stem, expected: s.files, source: true)
        let edit = !nas && editRating && input.rating > 0 && s.raw.map { ext($0) != "dng" } == true
        var names = s.files
        if preserveEdits {
            // Local-only edits belong to the destination. Verify them and
            // include them in its marker without inventing a source file.
            let types = Set(names.map(ext))
            localEdits = try fm.contentsOfDirectory(atPath: folder.path).filter {
                validMember($0, stem: input.destinationStem) && ["xmp", "acr"].contains(ext($0)) && !types.contains(ext($0))
            }
        }
        if edit && !(names + localEdits).contains(where: { ext($0) == "xmp" }) { names.append(s.stem + ".xmp") }
        let destinations = names.map(input.destinationName) + localEdits
        try checkMembers(in: folder, stem: input.destinationStem, expected: destinations, allowMissing: true)
        for name in destinations {
            let dst = folder.appendingPathComponent(name, isDirectory: false)
            var st = stat()
            if lstat(dst.path, &st) == 0 {
                reused[name] = try FileStamp(st)
            } else if errno != ENOENT { throw fault("无效目标 · " + dst.path) }
        }
        if !reused.isEmpty && !reused.keys.contains(where: { rawTypes.contains(ext($0)) || otherTypes.contains(ext($0)) || VideoArchive.formats.contains(ext($0)) }) {
            // A sidecar alone cannot identify a photo. Only a surviving receipt
            // can still establish which original is missing.
            let name = input.destinationName(s.main)
            guard let prior = try TransferReceipt.read(receipt), let expected = prior.sha256[name],
                  try streamHash(file(s.path(s.main)), traffic: traffic) == expected else {
                throw ImportConflict(message: "附属文件归属待核对 · " + folder.path, kind: .review)
            }
        }
        if reuseOnly {
            guard reused.count == destinations.count, try TransferReceipt.read(receipt)?.complete != false else {
                throw ImportConflict(message: "本机副本待核对", kind: .review)
            }
        }
        if let reserve {
            var needed: Int64 = 0
            for name in s.files where reused[input.destinationName(name)] == nil {
                needed += try FileStamp.read(file(s.path(name))).size
            }
            try reserve(folder, needed)
        }
        if nas {
            // Reuse of a fully present external group does not make it a new transfer.
            publishing = try TransferReceipt(files: destinations, aiExcluded: excludeAI).begin(at: receipt, existing: reused)
        }
        for name in names {
            try checkMount()
            let src = file(s.path(name))
            let dst = folder.appendingPathComponent(input.destinationName(name), isDirectory: false)
            var found = reused[dst.lastPathComponent] != nil
            let modify = edit && ext(name) == "xmp" && (!preserveEdits || !found || !s.files.contains(name))
            let tmp = direct ? dst : stage.appendingPathComponent(name, isDirectory: false)
            if !found {
                guard !nas || publishing != nil else { throw fault("目标文件发生变化，请重试") }
                if !direct && pending.isEmpty { try fm.createDirectory(at: stage, withIntermediateDirectories: false) }
            }
            let hash: Data
            var sourceDigest: Data?
            let original = try FileStamp.read(s.files.contains(name) ? src : file(s.path(s.main)))
            if modify {
                let originalData = try s.files.contains(name) ? Data(contentsOf: src) : nil
                if let originalData {
                    sourceDigest = Data(SHA256.hash(data: originalData))
                    try s.validateShared(name, digest: sourceDigest)
                }
                let data = try ratedXMP(originalData, input.rating)
                hash = Data(SHA256.hash(data: data))
                if !found {
                    try data.write(to: tmp, options: .withoutOverwriting)
                    pending[tmp] = try FileStamp.read(tmp)
                }
                try traffic(s.files.contains(name) ? original.size : 0, found ? 0 : Int64(data.count))
            } else {
                do {
                    hash = try streamHash(src, to: found ? nil : tmp, created: { pending[tmp] = $0 }, traffic: traffic)
                } catch is ImportConflict where direct && !found {
                    // Another SMB client won O_EXCL. Never open their file for
                    // writing or rollback. Let normal batch readback decide.
                    reused[dst.lastPathComponent] = try FileStamp.read(dst)
                    found = true
                    hash = try streamHash(src, traffic: traffic)
                }
                try s.validateShared(name, digest: hash)
                if name == s.photoName, let evidence = s.evidence, evidence.digest != hash.base64EncodedString() {
                    throw ImportConflict(message: "来源照片已更换，请刷新图库 · " + src.path)
                }
            }
            parts.append(Part(source: src, stamp: original, digest: hash, sourceDigest: sourceDigest, temp: found ? nil : tmp, target: dst))
        }
        written = true
        // An interrupted readback is recoverable. The files are hidden by
        // their pending marker, and retry must read them all from disk.
        keepPending = resumable
    }

    func verify(beforePublish: () throws -> Void = {}, traffic: Traffic) throws -> [Proof] {
        do { return try readback(traffic, beforePublish: beforePublish) }
        catch let error as ImportConflict {
            keepPending = false
            rollback()
            throw error
        }
    }

    private func readback(_ traffic: Traffic, beforePublish: () throws -> Void) throws -> [Proof] {
        var proofs = [Proof]()
        for part in parts {
            let path = part.temp ?? part.target
            let stamp = try FileStamp.read(path)
            guard (part.temp == nil ? reused[path.lastPathComponent] : pending[path]) == stamp else {
                throw ImportConflict(message: "写入后目标文件已替换 · " + path.path)
            }
            let digest = try streamHash(path, traffic: traffic)
            let newerEdit = preserveEdits && !nas && part.temp == nil && ["xmp", "acr"].contains(ext(path.path)) &&
                (stamp.seconds, stamp.nanos) > (part.stamp.seconds, part.stamp.nanos)
            guard digest == part.digest || newerEdit else {
                if part.temp == nil { throw ImportConflict(message: "同名内容不同 · " + path.path) }
                throw fault("SHA-256 校验失败 · " + path.path)
            }
            if let known = publishing?.expected[part.target.lastPathComponent], known != digest && !newerEdit {
                throw ImportConflict(message: "与原备份的内容不同 · " + part.target.path)
            }
            proofs.append(Proof(source: part.source, destination: part.target, original: part.stamp, copy: stamp, digest: digest,
                                sourceDigest: digest == part.digest ? part.sourceDigest : part.sourceDigest ?? part.digest))
        }
        for part in parts where input.photo.files.contains(part.source.lastPathComponent) {
            guard try FileStamp.read(part.source) == part.stamp else { throw fault("来源在回读期间已变化") }
        }
        var edits = [String: Data]()
        for name in localEdits {
            let path = folder.appendingPathComponent(name, isDirectory: false)
            edits[name] = try streamHash(path, traffic: traffic)
            guard try FileStamp.read(path) == reused[name] else { throw ImportConflict(message: "修图文件已改变") }
        }
        let names = parts.map { $0.target.lastPathComponent } + localEdits
        guard !names.isEmpty, Set(input.photo.files.map(input.destinationName)).isSubset(of: Set(names)) else { throw fault("照片组未完整校验") }
        let shot = input.photo
        try beforePublish()
        try checkMembers(in: dir(shot.folder), stem: shot.stem, expected: shot.files, source: true)
        try checkMembers(in: folder, stem: input.destinationStem, expected: names, allowMissing: !direct && !existing)
        if !nas && !reuseOnly {
            // Each individual rename is exclusive, but a crash between two
            // renames must not publish a partial RAW/JPG group.
            publishing = try TransferReceipt(files: names, aiExcluded: excludeAI).begin(at: receipt, existing: reused)
        }
        for (part, proof) in zip(parts, proofs) {
            if let temp = part.temp, !direct {
                guard renamex_np(temp.path, part.target.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw ImportConflict(message: "无法安全写入 · " + part.target.path)
                }
            }
            guard try FileStamp.read(part.target) == proof.copy else { throw fault("目标文件发生变化") }
        }
        if !direct && !existing {
            try checkMembers(in: folder, stem: input.destinationStem, expected: names)
        }
        if let publishing {
            var record = TransferReceipt(files: names, complete: true, aiExcluded: publishing.aiExcluded)
            if shot.isVideo { record.videoDay = folder.deletingLastPathComponent().lastPathComponent }
            record.sha256 = edits
            for proof in proofs { record.sha256[proof.destination.lastPathComponent] = proof.digest }
            let data = try JSONEncoder().encode(record)
            guard publishing.owns(receipt) else { throw fault("待核验记录已变化") }
            try data.write(to: receipt, options: .atomic)
            self.publishing = nil
        } else if nas, let marker = try TransferReceipt.read(receipt), !marker.complete {
            // Another writer can have staged hidden members since our scan.
            throw ImportConflict(message: "照片组正在补同步，请重试 · " + folder.path)
        }
        pending.removeAll()
        return proofs
    }

    private func rollback() {
        defer { publishing = nil; pending.removeAll() }
        guard !keepPending else { return }
        // A retry can already have verified our exclusive writes. Only files
        // inside the private staging directory are ours regardless of marker.
        var clean = true
        for (url, stamp) in pending {
            guard !direct || publishing?.owns(receipt) == true else { return }
            do { try PinnedFile(url, allowVideo: input.photo.isVideo).remove(stamp) }
            catch { clean = false }
        }
        if !direct && rmdir(stage.path) != 0 && errno != ENOENT { clean = false }
        if clean && nas { try? publishing?.restore(at: receipt, stem: input.destinationStem) }
    }

    deinit { rollback() }
}

func checkMembers(in folder: URL, stem: String, expected: [String], allowMissing: Bool = false, source: Bool = false) throws {
    let prefix = stem.lowercased() + "."
    let video = expected.contains { VideoArchive.formats.contains(ext($0)) }
    let files = try fm.contentsOfDirectory(atPath: folder.path).filter { $0.lowercased().hasPrefix(prefix) }
    if video && source, let main = expected.first {
        guard VideoArchive.ownership(files).members[main] == expected else {
            throw ImportConflict(message: "视频伴随文件归属待核对 · " + folder.path + "/" + main, kind: .review)
        }
        return
    }
    let current = files.filter {
        if video {
            let key = VideoArchive.stem($0)
            if VideoArchive.companions.contains(ext($0)) {
                return key == stem.lowercased() || (VideoArchive.formats.contains(ext(key)) && VideoArchive.stem(key) == stem.lowercased())
            }
            return key == stem.lowercased() && VideoArchive.formats.contains(ext($0))
        }
        return validMember($0, stem: stem)
    }
    guard (allowMissing || current.count == expected.count), Set(current).isSubset(of: Set(expected)) else {
        throw ImportConflict(message: "照片组成员已变化，请重新扫描 · " + folder.path + "/" + stem)
    }
}

func validMember(_ name: String, stem: String) -> Bool {
    let e = ext(name)
    return !name.hasPrefix(".") && !name.contains("/") && !name.utf8.contains(0)
        && (name as NSString).deletingPathExtension.lowercased() == stem.lowercased()
        && (rawTypes.contains(e) || otherTypes.contains(e) || ["xmp", "acr"].contains(e))
}

func isRecyclePath(_ path: String) -> Bool {
    path.split(separator: "/").contains { [".luma-trash", ".trashes", ".trash", "#recycle"].contains($0.lowercased()) }
}
