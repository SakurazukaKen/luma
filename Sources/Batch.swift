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
    // Only receipts for retained, index-only copies use Linux identities.
    // These cannot compare equal to a Darwin/SMB stat, even after remount.
    private(set) var nasChange: Int64?
    init(nas fields: [String]) throws {
        guard fields.count == 5, let dev = Int32(fields[0]), let node = UInt64(fields[1]),
              let length = Int64(fields[2]), length > 0, let modified = Int(fields[3]), modified >= 0,
              let change = Int64(fields[4]) else { throw fault("NAS 文件版本无效") }
        device = dev
        inode = node
        size = length
        seconds = modified / 1_000_000_000
        nanos = modified % 1_000_000_000
        birth = 0
        birthNanos = 0
        nasChange = change
    }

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
    // Candidate for a fresh hash only. A matching stamp never authorizes deletion.
    func canRehash(from other: Self) -> Bool {
        guard nasChange == other.nasChange, device == other.device, inode == other.inode, size == other.size else { return false }
        if birth == other.birth && birthNanos == other.birthNanos { return true }
        // APFS clamps creation time when restoring an earlier mtime.
        return (birth, birthNanos) == (seconds, nanos) && (birth, birthNanos) < (other.birth, other.birthNanos)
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

// One queue per writer. Deliver stamps on the owning thread so that
// staging, rollback and publication never race a completion callback.
final class UploadFlushes {
    private var waits = [() throws -> Void]()
    private var failure: Error?

    func submit(_ finish: @escaping () throws -> FileStamp, created: @escaping (FileStamp) -> Void) throws {
        if waits.count == 2 { collect() }
        if let failure { throw failure }
        let ready = DispatchSemaphore(value: 0)
        let result = FlushResult()
        DispatchQueue.global(qos: .utility).async {
            result.value = Result { try autoreleasepool(invoking: finish) }
            ready.signal()
        }
        waits.append {
            ready.wait()
            created(try result.value.get())
        }
    }

    private final class FlushResult {
        var value: Result<FileStamp, Error>!
    }

    private func collect() {
        do { try waits.removeFirst()() }
        catch { if failure == nil { failure = error } }
    }

    func drain() throws {
        while !waits.isEmpty { collect() }
        if let failure { throw failure }
    }
}

// Hash the source during the write pass. Reused targets are read only in the verify pass.
func streamHash(_ url: URL, to target: URL? = nil, pinned: PinnedFile? = nil,
                reserved: (stat) throws -> Void = { _ in }, frame: JPEGFrame? = nil,
                flushes: UploadFlushes? = nil, created: @escaping (FileStamp) -> Void = { _ in }, traffic: Traffic = { _,_ in }) throws -> Data {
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
    func discard(_ handle: FileHandle, _ path: URL) {
        // Only discard an interrupted write while we still hold its original descriptor.
        var held = stat(), current = stat()
        if fstat(handle.fileDescriptor, &held) == 0, lstat(path.path, &current) == 0,
           current.st_mode & S_IFMT == S_IFREG, current.st_nlink == 1,
           current.st_dev == held.st_dev, current.st_ino == held.st_ino, current.st_size == count {
            if let pinned { unlinkat(pinned.fd, pinned.name, 0) }
            else { unlink(path.path) }
        }
    }
    defer {
        if !complete, let output, let target { discard(output, target) }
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
    func finish(_ handle: FileHandle, _ path: URL) throws -> FileStamp {
        try handle.synchronize()
        guard try FileStamp.read(url) == source else { throw fault("文件在读取时改变 · " + url.path) }
        try setTimestamp(handle)
        var held = stat()
        guard fstat(handle.fileDescriptor, &held) == 0, held.st_size == count,
              try FileStamp(held) == FileStamp.read(path) else { throw fault("写入时目标文件已替换") }
        let stamp = try FileStamp(held)
        try handle.close()
        return stamp
    }
    guard count == source.size else { throw fault("文件在读取时改变 · " + url.path) }
    if let handle = output, let target {
        if let flushes, pinned == nil {
            try flushes.submit({
                do { return try finish(handle, target) }
                catch {
                    discard(handle, target)
                    try? handle.close()
                    throw error
                }
            }, created: created)
            output = nil // the queued flush now owns the exclusive descriptor
        } else {
            created(try finish(handle, target))
        }
    } else if try FileStamp.read(url) != source {
        throw fault("文件在读取时改变 · " + url.path)
    }
    complete = true
    return Data(hash.finalize())
}

// Only definitive member failures may cross the per-group recovery seam.
// Generic I/O, cancellation and journal errors must still stop the pass.
struct MemberMismatch: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}

struct BatchInput: Codable {
    let photo: Shot
    let rating: Int
    var catalogDate: String? = nil
    var bytes: Int64 = 0
    var outputStem: String?
    var video: VideoArchive?
    var cardStamps: [String: FileStamp]?
}

// On SMB a destination can be visible before readback. Leave pending
// receipts in place on interruption, even when no temporary file survives.
struct TransferReceipt: Codable, Equatable {
    struct OwnershipChanged: LocalizedError {
        let file: String
        let reason: String
        var errorDescription: String? { reason + " · " + file }
    }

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

        // A timestamp observed immediately after an atomic SMB write may
        // settle later. Only publication may recheck it, never rollback.
        func confirm(_ url: URL, file: String, onNAS: Bool) throws {
            if owns(url) { return }
            guard onNAS else { throw OwnershipChanged(file: file, reason: "本机待核验记录已变化") }
            var reason = "无法读取待核验记录"
            for delay in [0.05, 0.2] {
                Thread.sleep(forTimeInterval: delay)
                let fd = open(safeParentPath(url.path), O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
                guard fd >= 0 else {
                    reason = errno == ENOENT ? "待核验记录缺失" : "无法打开待核验记录"
                    continue
                }
                defer { close(fd) }
                var st = stat()
                guard fstat(fd, &st) == 0, st.st_nlink == 1, let live = try? FileStamp(st),
                      live.device == stamp.device, live.inode == stamp.inode else {
                    reason = "待核验记录文件身份不符"
                    continue
                }
                guard live.size == stamp.size, live.size == data.count else {
                    throw OwnershipChanged(file: file, reason: "待核验记录长度已变化")
                }
                var bytes = Data(count: data.count)
                let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
                guard count == data.count else { reason = "待核验记录读取不完整"; continue }
                // Exact bytes include the unpredictable attempt UUID. Never
                // take over a different attempt, even with identical names.
                guard bytes == data else {
                    throw OwnershipChanged(file: file, reason: "待核验记录内容或写入批次已变化")
                }
                if (try? FileStamp.read(url)) == live { return }
                reason = "复核期间待核验记录仍在变化"
            }
            throw OwnershipChanged(file: file, reason: reason)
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

    func begin(at url: URL, existing: [String: FileStamp], resuming: TransferReceipt? = nil) throws -> Publication? {
        try requireLiveLibrary()
        let adding = existing.count < files.count
        var pending = self
        var previous: (record: TransferReceipt, data: Data, stamps: [String: FileStamp])?
        if let prior = try Self.snapshot(url) {
            if let resuming, prior.record != resuming { throw ImportConflict(message: "待核验记录已变化 · " + url.path, kind: .review) }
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
            if resuming != nil { throw ImportConflict(message: "待核验记录缺失 · " + url.path, kind: .review) }
            if !adding { return nil }
        }
        pending.attempt = UUID()
        let data = try JSONEncoder().encode(pending)
        try data.write(to: url, options: .atomic)
        return try Publication(stamp: FileStamp.read(url), data: data, expected: pending.sha256,
                               aiExcluded: pending.aiExcluded, previous: previous)
    }
}

#if LUMA2
// One instance per upload. Only a pending marker containing this writer's
// random attempt binds the server path to the file group just written via SMB.
final class BackupReadback {
    let root: String
    let device: LibraryDevice
    private var supportsBatch = true
    private let now: () -> TimeInterval
    private var probeAfter: TimeInterval?
    private var retryDelay: TimeInterval = 60
    private var smbRate: Double?

    init(root: String, device: LibraryDevice, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.root = root
        self.device = device
        self.now = now
    }

    // Measure only the SMB read and hash, including the user's bandwidth cap.
    // Directory checks and receipt publication are common to both paths.
    func recordSMB(bytes: Int64, seconds: TimeInterval) {
        guard bytes >= 1_000_000, seconds > 0 else { return }
        let rate = Double(bytes) / seconds
        smbRate = smbRate.map { 0.75 * $0 + 0.25 * rate } ?? rate
    }

    struct Request {
        let challenge: String
        let payload: [String: Any]
    }

    func request(_ folder: URL, marker: URL, record: Data, files: [String: String]) -> Request? {
        let day = folder.lastPathComponent
        guard folder.path == root + "/" + String(day.prefix(4)) + "/" + day else { return nil }
        let challenge = SHA256.hash(data: record).map { String(format: "%02x", $0) }.joined()
        return Request(challenge: challenge, payload: ["day": day, "marker": marker.lastPathComponent,
                                                      "challenge": challenge, "files": files])
    }

    // Keep every confirmed result. A slow response changes only future work.
    // During recovery probe one real group, never race two reads of a file.
    func prepare(_ stages: ArraySlice<StagedGroup>) {
        let pending = stages.compactMap { stage in stage.prepareRequest().map { (stage, $0) } }
        guard !pending.isEmpty else { return }
        let start = now()
        let probing = probeAfter != nil
        let count = probeAfter.map { start >= $0 ? 1 : 0 } ?? pending.count
        for (stage, request) in pending.dropFirst(count) {
            stage.receive(["reason": "slow"], for: request)
        }
        guard count > 0 else { return }
        let window = pending.prefix(count)
        send(window)
        let end = now(), elapsed = end - start
        let confirmed = window.allSatisfy { $0.0.serverVerified }
        let bytes = window.reduce(Int64(0)) { total, pair in
            total + pair.0.parts.reduce(Int64(0)) { $0 + $1.stamp.size }
        }
        // Ignore brief setup costs. Until we have an SMB sample, try it
        // below 30 MB/s. Thereafter prefer NAS when speeds are comparable.
        let threshold = smbRate.map { $0 * 0.75 } ?? 30_000_000
        if (probing && !confirmed) || (elapsed >= 2 && (!confirmed || Double(bytes) < elapsed * threshold)) {
            probeAfter = end + retryDelay
            retryDelay = min(300, retryDelay * 2)
        } else if confirmed {
            probeAfter = nil
            retryDelay = 60
        }
    }

    private func send(_ pending: ArraySlice<(StagedGroup, Request)>) {
        if supportsBatch {
            do {
                let result = try device.call("backup.verifyBatch", ["groups": pending.map { $0.1.payload }])
                if let replies = result["groups"] as? [[String: Any]], replies.count == pending.count {
                    for ((stage, request), reply) in zip(pending, replies) { stage.receive(reply, for: request) }
                } else {
                    for (stage, request) in pending { stage.receive(["reason": result["reason"] ?? "invalid"], for: request) }
                }
                return
            } catch DeviceFailure.forbidden {
                supportsBatch = false
            } catch {
                for (stage, request) in pending { stage.receive(["reason": "connection"], for: request) }
                return
            }
        }
        for (stage, request) in pending {
            let reply = try? device.call("backup.verify", request.payload)
            stage.receive(reply ?? ["reason": "connection"], for: request)
        }
    }
}
#endif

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
    var directoryChecks: TransferDirectoryChecks?
    // Some SMB servers cannot do an exclusive rename. On those shares a new
    // file is visible before verification, but is never a receipt until verified.
    private let direct: Bool
    private let receipt: URL
    private let resuming: TransferReceipt?
    #if LUMA2
    var server: BackupReadback?
    private(set) var serverVerified = false
    private(set) var readbackReason = ""
    private var prepared = false
    private var preparationError: Error?

    fileprivate func prepareRequest() -> BackupReadback.Request? {
        guard !prepared, let server else { return nil }
        prepared = true
        do { try claimPending() } catch { preparationError = error; return nil }
        guard direct, !input.photo.isVideo, let publishing, parts.count <= 16,
              parts.reduce(0, { $0 + $1.stamp.size }) <= 256 * 1024 * 1024 else { return nil }
        var files = [String: String]()
        for part in parts { files[part.target.lastPathComponent] = part.digest.base64EncodedString() }
        guard files.count == parts.count else { return nil }
        return server.request(folder, marker: receipt, record: publishing.data, files: files)
    }

    fileprivate func receive(_ reply: [String: Any], for request: BackupReadback.Request) {
        serverVerified = reply["state"] as? String == "verified" && reply["challenge"] as? String == request.challenge
        if serverVerified { return }
        switch reply["reason"] as? String {
        case "slow": readbackReason = "NAS 端较慢"
        case "busy": readbackReason = "校验服务忙"
        case "volume", "offline": readbackReason = "索引卷离线"
        case "connection": readbackReason = "服务连接异常"
        case "unreadable": readbackReason = "服务端读取失败"
        default: readbackReason = "服务端未确认整组"
        }
    }
    #endif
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
        resuming = plan?.pending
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

    func write(editRating: Bool, listing: TransferListing? = nil, flushes: UploadFlushes? = nil,
               checkMount: () throws -> Void = {},
               reserve: ((URL, Int64) throws -> Void)? = nil, traffic: Traffic) throws {
        var written = false
        defer {
            if !written {
                try? flushes?.drain()
                rollback()
            }
        }
        let s = input.photo
        try checkMembers(in: dir(s.folder), stem: s.stem, expected: s.files, source: true, listing: listing)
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
        try checkMembers(in: folder, stem: input.destinationStem, expected: destinations, allowMissing: true, listing: listing)
        // A listing is only a hint to avoid negative SMB stats. New files
        // still require O_EXCL. A racing writer goes through full readback.
        let absent = direct && !s.isVideo && resuming == nil && listing != nil
        let fresh = try absent && listing?.members(in: folder, stem: input.destinationStem).isEmpty == true
        for name in destinations where !fresh {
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
        if input.cardStamps != nil, !reused.isEmpty, reused.count != destinations.count {
            throw ImportConflict(message: "已有部分副本，整组保留 · " + s.main, kind: .review)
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
        if resuming != nil {
            guard direct, reused.count == destinations.count else {
                throw ImportConflict(message: "待核验组缺件 · " + s.main, kind: .review)
            }
        } else if nas {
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
            if let expected = input.cardStamps, expected[name] != original {
                throw ImportConflict(message: "存储卡文件已变化，请重新扫描", kind: .review)
            }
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
                    hash = try streamHash(src, to: found ? nil : tmp, flushes: direct ? flushes : nil,
                                          created: { self.pending[tmp] = $0 }, traffic: traffic)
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

    #if LUMA2
    func isolate(_ failure: MemberMismatch, on volume: Int32?) throws -> ImportConflict {
        guard nas, let volume, try volumeDevice(folder) == volume else { throw failure }
        // Keep interrupted writes hidden. Never roll back a competing marker.
        if let publishing, !publishing.owns(receipt) {
            return ImportConflict(message: "待核验记录归属待核对 · " + input.photo.main, kind: .review)
        }
        return ImportConflict(message: failure.reason, kind: .review)
    }
    #endif

    private func claimPending() throws {
        if let resuming {
            // Acquire a fresh attempt immediately before verification, after
            // rechecking the interrupted marker, never during the source pass.
            directoryChecks?.invalidateIfChanged(folder.path)
            publishing = try TransferReceipt(files: resuming.files, aiExcluded: excludeAI)
                .begin(at: receipt, existing: reused, resuming: resuming)
            if publishing != nil { directoryChecks?.changed(folder.path) }
        }
    }

    private func readback(_ traffic: Traffic, beforePublish: () throws -> Void) throws -> [Proof] {
        func memberStamp(_ url: URL) throws -> FileStamp {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT, nas, (try? volumeDevice(url.deletingLastPathComponent())) != nil {
                    throw MemberMismatch("组内文件缺失 · " + url.lastPathComponent)
                }
                throw fault("无法读取 " + url.path)
            }
            return try FileStamp(info)
        }
        var proofs = [Proof]()
        #if LUMA2
        if let server {
            if !prepared { server.prepare([self][...]) }
            if let preparationError { throw preparationError }
        } else { try claimPending() }
        #else
        try claimPending()
        #endif
        #if LUMA2
        let reading = ProcessInfo.processInfo.systemUptime
        #endif
        for part in parts {
            let path = part.temp ?? part.target
            guard let stamp = part.temp == nil ? reused[path.lastPathComponent] : pending[path] else {
                throw ImportConflict(message: "写入后目标文件已替换 · " + path.path)
            }
            let digest: Data
            #if LUMA2
            if serverVerified {
                // verifyBatch checks the pending receipt challenge and every
                // member's identity before and after hashing on the NAS. Keep
                // the final SMB identity check after beforePublish below.
                digest = part.digest
                try traffic(stamp.size, 0)
            } else {
                guard try memberStamp(path) == stamp else {
                    throw ImportConflict(message: "写入后目标文件已替换 · " + path.path)
                }
                digest = try streamHash(path, traffic: traffic)
            }
            #else
            guard try memberStamp(path) == stamp else {
                throw ImportConflict(message: "写入后目标文件已替换 · " + path.path)
            }
            digest = try streamHash(path, traffic: traffic)
            #endif
            let newerEdit = preserveEdits && !nas && part.temp == nil && ["xmp", "acr"].contains(ext(path.path)) &&
                (stamp.seconds, stamp.nanos) > (part.stamp.seconds, part.stamp.nanos)
            guard digest == part.digest || newerEdit else {
                if resuming != nil { throw ImportConflict(message: "已有副本待核对 · " + path.path, kind: .review) }
                if part.temp == nil { throw ImportConflict(message: "同名内容不同 · " + path.path) }
                throw MemberMismatch("SHA-256 校验失败 · " + path.path)
            }
            if let known = publishing?.expected[part.target.lastPathComponent], known != digest && !newerEdit {
                throw ImportConflict(message: "与原备份的内容不同 · " + part.target.path)
            }
            proofs.append(Proof(source: part.source, destination: part.target, original: part.stamp, copy: stamp, digest: digest,
                                sourceDigest: digest == part.digest ? part.sourceDigest : part.sourceDigest ?? part.digest))
        }
        #if LUMA2
        if !serverVerified, !readbackReason.isEmpty {
            server?.recordSMB(bytes: parts.reduce(0) { $0 + $1.stamp.size },
                              seconds: ProcessInfo.processInfo.systemUptime - reading)
        }
        #endif
        for (offset, part) in parts.enumerated() where input.photo.files.contains(part.source.lastPathComponent) {
            let live = try memberStamp(part.source)
            if live == part.stamp { continue }
            #if LUMA2
            if nas, live.canRehash(from: part.stamp),
               try streamHash(part.source, traffic: traffic) == part.digest,
               try memberStamp(part.source) == live {
                let old = proofs[offset]
                proofs[offset] = Proof(source: old.source, destination: old.destination, original: live,
                                       copy: old.copy, digest: old.digest, sourceDigest: old.sourceDigest)
                continue
            }
            #endif
            throw MemberMismatch("来源文件或内容不符 · " + part.source.lastPathComponent)
        }
        var edits = [String: Data]()
        for name in localEdits {
            let path = folder.appendingPathComponent(name, isDirectory: false)
            edits[name] = try streamHash(path, traffic: traffic)
            guard try memberStamp(path) == reused[name] else { throw ImportConflict(message: "修图文件已改变") }
        }
        let names = parts.map { $0.target.lastPathComponent } + localEdits
        guard !names.isEmpty, Set(input.photo.files.map(input.destinationName)).isSubset(of: Set(names)) else { throw MemberMismatch("照片组未完整校验") }
        let shot = input.photo
        try beforePublish()
        try checkMembers(in: dir(shot.folder), stem: shot.stem, expected: shot.files, source: true,
                         listing: directoryChecks?.listing(shot.folder))
        try checkMembers(in: folder, stem: input.destinationStem, expected: names, allowMissing: !direct && !existing,
                         listing: directoryChecks?.listing(folder.path))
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
            guard try memberStamp(part.target) == proof.copy else { throw MemberMismatch("目标文件发生变化") }
        }
        if !direct && !existing && directoryChecks == nil {
            try checkMembers(in: folder, stem: input.destinationStem, expected: names)
        }
        if let publishing {
            var record = TransferReceipt(files: names, complete: true, aiExcluded: publishing.aiExcluded)
            if shot.isVideo { record.videoDay = folder.deletingLastPathComponent().lastPathComponent }
            record.sha256 = edits
            for proof in proofs { record.sha256[proof.destination.lastPathComponent] = proof.digest }
            let data = try JSONEncoder().encode(record)
            try publishing.confirm(receipt, file: shot.main, onNAS: nas)
            try data.write(to: receipt, options: .atomic)
            // A hidden receipt changes the directory mtime, but never adds a
            // photo member. Keep the post-write index across our own renames.
            if nas { directoryChecks?.changed(folder.path) }
            self.publishing = nil
        } else if nas, let marker = try TransferReceipt.read(receipt), !marker.complete {
            // Another writer can have staged hidden members since our scan.
            throw ImportConflict(message: "照片组正在补同步，请重试 · " + folder.path)
        }
        // Every published member has just been checked against its staged
        // inode. Stems are unique per batch, so the next group only needs
        // a fresh directory scan if another writer changed the directory.
        if !nas && !existing { directoryChecks?.changed(folder.path) }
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

// In a transfer or archive pass each stem is visited once. Keep a version per directory
// to avoid listing thousands of unrelated photos for every member.
final class TransferDirectoryChecks {
    private var cache = [String: (version: [UInt64], listing: TransferListing)]()
    private let list: (String) throws -> [String]

    init(list: @escaping (String) throws -> [String] = fm.contentsOfDirectory(atPath:)) {
        self.list = list
    }

    private func version(_ path: String) -> [UInt64] {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return [] }
        return [UInt64(bitPattern: Int64(info.st_dev)), info.st_ino,
                UInt64(bitPattern: Int64(info.st_mtimespec.tv_sec)), UInt64(info.st_mtimespec.tv_nsec)]
    }

    func listing(_ path: String) -> TransferListing {
        let token = version(path)
        if !token.isEmpty, let prior = cache[path], prior.version == token { return prior.listing }
        let fresh = TransferListing(list: list)
        cache[path] = (token, fresh)
        return fresh
    }

    func invalidateIfChanged(_ path: String) {
        if let prior = cache[path], prior.version != version(path) { cache[path] = nil }
    }

    func changed(_ path: String) {
        guard let prior = cache[path] else { return }
        let token = version(path)
        guard !token.isEmpty, token.prefix(2) == prior.version.prefix(2) else {
            cache[path] = nil
            return
        }
        cache[path]?.version = token
    }
}

// A single read pass, shared by all groups in a folder.
final class TransferListing {
    private var folders = [String: [String: [String]]]()
    private let lock = NSLock()
    private let list: (String) throws -> [String]

    init(list: @escaping (String) throws -> [String] = fm.contentsOfDirectory(atPath:)) {
        self.list = list
    }

    func members(in folder: URL, stem: String) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let path = folder.path
        if folders[path] == nil {
            let names = try list(path).filter { !$0.hasPrefix(".") }
            folders[path] = Dictionary(grouping: names) { ($0 as NSString).deletingPathExtension.lowercased() }
        }
        return folders[path]?[stem.lowercased()] ?? []
    }
}

func checkMembers(in folder: URL, stem: String, expected: [String], allowMissing: Bool = false, source: Bool = false,
                  listing: TransferListing? = nil) throws {
    let prefix = stem.lowercased() + "."
    let video = expected.contains { VideoArchive.formats.contains(ext($0)) }
    let files: [String]
    if let listing, !video {
        files = try listing.members(in: folder, stem: stem)
    } else {
        files = try fm.contentsOfDirectory(atPath: folder.path).filter { $0.lowercased().hasPrefix(prefix) }
    }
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
