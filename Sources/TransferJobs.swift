import AppKit

#if LUMA2
struct NASPacing {
    static let key = "nasTransferMBps"
    static let limits = [0, 10, 25, 50, 80, 100, 200, 500]
    var last: TimeInterval = 0

    // Account for time already spent reading, hashing and writing each block.
    // Never bank idle credit or carry a delay across pauses.
    func delay(bytes: Int64, now: TimeInterval, limit: Int, interactive: Bool) -> TimeInterval {
        let cap = Self.limits.contains(limit) ? limit : 0
        let rate = interactive ? min(cap == 0 ? 25 : cap, 25) : cap
        guard rate > 0, bytes > 0 else { return 0 }
        return max(0, Double(bytes) / (Double(rate) * 1e6) - (now - last))
    }
}

// The coordinator reserves unique stems and runs all policy checks first.
// A lane owns one complete group and its flush callbacks. Join the whole
// window before publishing results or leaving the pass, even on cancellation.
enum UploadWriters {
    static let width = 3

    static func write(_ window: [StagedGroup], listing: TransferListing?, meter: TransferMeter,
                      checkMount: () throws -> Void) throws -> [Result<StagedGroup, Error>] {
        precondition(window.count <= width)
        let lock = NSLock()
        var results = [Int: Result<StagedGroup, Error>]()
        DispatchQueue.concurrentPerform(iterations: window.count) { index in
            let stage = window[index], shot = stage.input.photo
            let result = Result<StagedGroup, Error> {
                try autoreleasepool {
                    // One shared meter means a manual rate is a limit on
                    // the entire upload, not an allowance per writer.
                    func report(_ read: Int64, _ written: Int64) throws {
                        try lock.withLock {
                            meter.currentID = shot.id
                            meter.name = shot.main
                            try meter.update(read, written)
                        }
                    }
                    try report(0, 0)
                    let flushes = UploadFlushes()
                    try stage.write(editRating: false, listing: listing, flushes: flushes,
                                    checkMount: checkMount, traffic: report)
                    try flushes.drain()
                    return stage
                }
            }
            lock.withLock { results[index] = result }
        }
        return try window.indices.map { index in
            guard let result = results[index] else { throw fault("缺少上传写入结果") }
            return result
        }
    }
}
#endif

enum Route: String, Codable {
    case card = "存储卡 → Mac"
    case backup = "Mac → NAS"
    case download = "NAS → Mac"
}

struct TransferJob: Codable {
    var id = UUID()
    let route: Route
    let source: String
    let destination: String
    var items: [BatchInput]
    var catalog: URL?
    var cardID: String?
    var reviewFiles: [String]?
    var automatic: Bool?
    var historical: Bool?
    var ratingVersions: Set<UUID>?
    var ratingWithdrawn: Bool?
    var requireZero = false
    var requireCatalogued: Bool? = nil
    var proofs = [String: [Proof]]()
    // A verified path batch can relocate either end (including a stable
    // suffix). Pin both exact primary file identities for that exception.
    var pathProofs: [String: Proof]?
    // Previously accepted groups awaiting fresh readback. Only proofs from this
    // run can count towards completion, backup status or cleanup.
    private(set) var previousProofs: [String: [Proof]]?
    // Each path is assigned to one bridge request before its .job becomes
    // visible. The plug-in writes .job.result before removing that request.
    private(set) var bridgeRequests: [String: UUID]?
    private(set) var submitted: Set<UUID>?

    mutating func queueDownloads(in box: URL = Lightroom.folder, records: URL? = nil) throws -> (job: URL, count: Int)? {
        guard route == .download, automatic != true, let catalog else { return nil }
        var requests = bridgeRequests ?? [:]
        var imports = [ImportItem]()
        let next = UUID()
        for item in items {
            guard let proof = photoProof(for: item.photo) else { continue }
            guard let group = try? verifiedMembers(item.photo),
                  let copy = assemble([[""] + group.map { $0.destination.lastPathComponent }],
                                      root: proof.destination.deletingLastPathComponent().path).first else { continue }
            let entry = ImportItem(shot: copy, folder: dir(copy.folder), rating: item.rating)
            if let id = requests[entry.path] {
                if submitted?.contains(id) == true { continue }
                let job = box.appendingPathComponent(id.uuidString + ".job")
                // Check both in this order so completion between the checks
                // cannot turn a delivered group back into a pending one.
                if try Self.bridgeFile(job) || Self.bridgeFile(job.appendingPathExtension("result")) { continue }
            }
            requests[entry.path] = next
            imports.append(entry)
        }
        guard !imports.isEmpty else { return nil }
        bridgeRequests = requests
        try save(in: records)
        let job = try Lightroom.enqueue(imports, catalog: catalog, in: box, id: next)
        submitted = (submitted ?? []).union([next])
        try save(in: records)
        return (job, imports.count)
    }

    private static func bridgeFile(_ file: URL) throws -> Bool {
        var info = stat()
        if lstat(file.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw fault("无法复核 LrC 回执")
    }

    var failures = [String: String]()
    var failureKinds: [String: TransferFailureKind]?

    func failureKind(_ id: String) -> TransferFailureKind? {
        failures[id].map { failureKinds?[id] ?? .legacy($0) }
    }

    private mutating func failed(_ id: String, _ error: ImportConflict, _ meter: TransferMeter) {
        failures[id] = error.message
        if failureKinds == nil { failureKinds = [:] }
        failureKinds?[id] = error.kind
        meter.progress?(id, nil, error)
    }
    var reused = Set<String>()
    var localCopies: [String: String]?
    var resumePending: Bool?
    var requestedGroups: Set<String>?
    #if LUMA2
    private(set) var checkpointID: UUID?

    // One small record per verified group. The job JSON points to one run
    // only, so a log left over from a previous attempt can never win.
    private struct Checkpoint: Codable {
        let photo: String
        let group: [Proof]
        let reused: Bool
        let localCopy: String?
    }

    private func journal(in folder: URL?) -> URL? {
        checkpointID.map { (folder ?? url.deletingLastPathComponent()).appendingPathComponent("\(id).\($0).groups") }
    }

    static func load(at url: URL) throws -> Self {
        var job = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard !job.finished, let log = job.journal(in: url.deletingLastPathComponent()),
              let data = try? Data(contentsOf: log) else { return job }
        let photos = Dictionary(job.items.map { ($0.photo.id, $0.photo) }, uniquingKeysWith: { first,_ in first })
        for line in data.split(separator: 10) {
            guard let row = try? JSONDecoder().decode(Checkpoint.self, from: line),
                  let shot = photos[row.photo], job.proofs[row.photo] == nil,
                  job.requestedGroups?.contains(row.photo) != false else { continue }
            job.proofs[row.photo] = row.group
            if row.reused { job.reused.insert(row.photo) }
            job.localCopies?[row.photo] = row.localCopy
            guard job.transferProof(for: shot) != nil else {
                job.proofs.removeValue(forKey: row.photo)
                job.reused.remove(row.photo)
                job.localCopies?[row.photo] = nil
                continue
            }
            job.previousProofs?[row.photo] = nil
        }
        return job
    }

    mutating func resumeUnverified() {
        guard route == .backup, !proofs.isEmpty else { return }
        var pending = requestedGroups ?? Set(items.map { $0.photo.id })
        for item in items where proofs[item.photo.id] != nil && transferProof(for: item.photo) != nil {
            pending.remove(item.photo.id)
        }
        requestedGroups = pending
    }
    #endif
    var retryCount: Int?
    var lastProblem: String?
    var finished = false
    var cleared = false
    var date = Date()
    var photoGroupCount: Int { items.filter { !$0.photo.isVideo }.count }
    var complete: Bool {
        finished && !items.isEmpty && failures.isEmpty && proofs.count == items.count &&
            items.allSatisfy { transferProof(for: $0.photo) != nil }
    }
    var url: URL { support.appendingPathComponent("Transfers/\(id).json") }
    var summary: String {
        "\(route.rawValue)   ·   \(proofs.count)/\(items.count) 组   ·   \(date.formatted())"
    }
    func save(in folder: URL? = nil) throws {
        let url = folder?.appendingPathComponent("\(id).json") ?? self.url
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
    static func history() -> [TransferJob] {
        let folder = support.appendingPathComponent("Transfers")
        return ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> Self? in
                #if LUMA2
                return try? load(at: url)
                #else
                return try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
                #endif
            }
            .sorted { $0.date > $1.date }
    }

    func log() throws -> URL {
        let folder = support.appendingPathComponent("TransferLogs")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let log = folder.appendingPathComponent("\(id).csv")
        var body = "\u{FEFF}来源,目标,星级,结果\n"
        for item in items {
            let s = item.photo
            let dest = proofs[s.id]?.first { $0.source.lastPathComponent == s.main }?.destination.path ?? ""
            let outcome = failures[s.id] ?? (reused.contains(s.id) ? "已存在且相同" : dest.isEmpty ? "未完成" : "已校验")
            body += [s.path(s.main), dest, String(item.rating), outcome].map {
                "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }.joined(separator: ",") + "\n"
        }
        for path in reviewFiles ?? [] {
            body += "\"" + path.replacingOccurrences(of: "\"", with: "\"\"") + "\",,,伴随文件归属待核对 · 已留在原位\n"
        }
        try Data(body.utf8).write(to: log, options: .atomic)
        return log
    }
}

func batches(_ items: [BatchInput], limit: Int64) -> [[BatchInput]] {
    var result = [[BatchInput]]()
    var stems = Set<String>()
    var size: Int64 = 0
    for item in items {
        if result.isEmpty || size + item.bytes > limit || stems.contains(item.photo.stem.lowercased()) {
            result.append([])
            size = 0
            stems.removeAll()
        }
        stems.insert(item.photo.stem.lowercased())
        result[result.count - 1].append(item)
        size += item.bytes
    }
    return result
}

// Measure the two passes independently. Each source byte needs both passes,
// but the two devices need not sustain the same rate.
struct TransferTiming {
    private var inputBytes: Int64 = 0, verifiedBytes: Int64 = 0
    private var inputSeconds = 0.0, verifySeconds = 0.0
    mutating func record(checking: Bool, bytes: Int64, seconds: Double) {
        if checking {
            verifiedBytes += bytes
            verifySeconds += seconds
        } else {
            inputBytes += bytes
            inputSeconds += seconds
        }
    }

    func remaining(volume: Int64) -> TimeInterval? {
        guard inputBytes > 0, verifiedBytes > 0, inputSeconds >= 2, verifySeconds >= 2 else { return nil }
        let upload = Double(max(0, volume - inputBytes)) * inputSeconds / Double(inputBytes)
        let verify = Double(max(0, volume - verifiedBytes)) * verifySeconds / Double(verifiedBytes)
        return upload + verify
    }
}

final class TransferMeter {
    let flag: StopFlag
    let publish: (String, String, Double) -> Void
    var progress: ((String, String?, ImportConflict?) -> Void)?
    var currentID = ""
    var parked: ((String) -> Bool)?
    var deferred = Set<String>()
    private(set) var suspended = false
    var name = ""
    var total = 0, written = 0, verified = 0
    var bytes: Int64 = 0, volume: Int64 = 0
    var background = false
    enum Pass: String {
        case scan = "扫描文件", plan = "检查目标", compare = "比对已有文件"
        case write = "写入或复用", verify = "回读校验"
    }
    private var pass: Pass = .scan
    private var phase: String?
    private var checking: Bool { pass == .verify || pass == .compare }
    private var passTotal = 0
    var processed = 0
    private var route = Route.backup
    private var timing = TransferTiming()
    private var read: Int64 = 0, write: Int64 = 0
    private let process: ProcessInfo
    private var activity: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private let sleeping = StopFlag()
    private var last: TimeInterval
    #if LUMA2
    private var pacing = NASPacing()
    var readbackReason = ""
    private var localReadback = false
    #endif

    init(_ flag: StopFlag, process: ProcessInfo = .processInfo, publish: @escaping (String, String, Double) -> Void) {
        self.process = process
        last = process.systemUptime
        self.flag = flag
        self.publish = publish
        #if LUMA2
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
        ) { [sleeping] _ in sleeping.stop() }
        #endif
    }

    deinit {
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
    }

    func start(_ route: Route) {
        self.route = route
        #if LUMA2
        pacing.last = process.systemUptime
        #endif
        activity = process.beginActivity(options: background ? .background : .userInitiated, reason: "Luma · " + route.rawValue)
    }

    func finish() {
        if let activity { process.endActivity(activity) }
        activity = nil
    }

    func beginPass(_ part: String, _ next: Pass, count: Int) throws {
        guard count > 0 else { return }
        if phase != nil { try update(force: true) }
        pass = next
        passTotal = count
        processed = 0
        phase = (part.isEmpty ? "" : part + " · ") + next.rawValue
        name = ""
        #if LUMA2
        localReadback = false
        readbackReason = ""
        #endif
        last = process.systemUptime
        try update(force: true)
    }

    func update(_ r: Int64 = 0, _ w: Int64 = 0, force: Bool = false, serverRead: Bool = false) throws {
        #if LUMA2
        if checking && r > 0 { localReadback = serverRead }
        let network = route == .backup ? (checking ? r : w) : (route == .download && !checking ? r : 0)
        if network > 0 && !serverRead {
            let delay = pacing.delay(bytes: network, now: process.systemUptime,
                                     limit: prefs.integer(forKey: NASPacing.key), interactive: NASWorkload.shared.shouldYield)
            if delay > 0 {
                let end = process.systemUptime + delay
                while !flag.value && !flag.isPaused && !sleeping.value {
                    let remaining = end - process.systemUptime
                    if remaining <= 0 { break }
                    Thread.sleep(forTimeInterval: min(remaining, 0.05))
                }
            }
            pacing.last = process.systemUptime
        }
        #endif
        if parked?(currentID) == true {
            suspended = true
            throw fault("传输已暂停")
        }
        if sleeping.value { throw fault("休眠中断传输，唤醒后重新核验") }
        if flag.isPaused || flag.value {
            let pause = process.systemUptime
            finish()
            try flag.checkpoint()
            start(route)
            last += process.systemUptime - pause
        }
        bytes += w
        read += r
        write += w
        let now = process.systemUptime
        let elapsed = now - last
        guard force || elapsed >= 0.35 else { return }
        func speed(_ n: Int64) -> String { String(format: "%.1f MB/s", Double(n) / max(elapsed, 0.01) / 1e6) }
        func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        let source = route == .backup ? "Mac" : route == .card ? "存储卡" : "来源"
        let target = route == .backup ? "NAS" : "Mac"
        #if LUMA2
        let reading = route == .backup && pass == .verify ? "Mac 经 SMB 回读" : target + " 回读"
        let verification = localReadback ? "NAS 端校验" : reading + (readbackReason.isEmpty ? "" : "（" + readbackReason + "）")
        #else
        let verification = target + " 回读"
        #endif
        let rates = checking ? "\(verification) \(speed(read))"
            : "\(source)读取 \(speed(read))    \(target) 写入 \(speed(write))"
        if pass == .write || pass == .verify {
            timing.record(checking: checking, bytes: read, seconds: elapsed)
        }
        var eta = "估算中"
        if let seconds = timing.remaining(volume: volume) {
            let minutes = Int(ceil(seconds / 60))
            eta = minutes < 60 ? "约 \(minutes) 分钟" : "约 \(minutes / 60) 小时 \(minutes % 60) 分钟"
        }
        progress?(currentID, nil, nil)
        #if LUMA2
        let counts = "本次写入或复用 \(written)/\(total) 组    已校验 \(verified)/\(total) 组"
        let info: String
        switch pass {
        case .scan: info = "正在统计文件大小"
        case .plan: info = "检查同名文件与已有记录"
        case .compare: info = "比对读取 \(speed(read)) · 比对后仍需校验"
        case .write, .verify:
            info = "\(rates) · 新写 \(size(bytes)) · 剩余\(eta)"
        }
        publish("\(phase ?? pass.rawValue)  \(processed)/\(passTotal) 组", "\(counts)\n\(info)\n\(name)",
                Double(processed) / Double(max(1, passTotal)))
        #else
        let detail = phase == nil ? "正在统计文件大小…"
            : "\(rates)    已写 \(size(bytes))    来源 \(size(volume))\n剩余（含校验）\(eta)    \(name)"
        publish("\(phase ?? "扫描文件")    已写入或复用 \(written)/\(total) 组    已校验 \(verified)/\(total) 组",
                detail, Double(written + verified) / Double(max(1, total * 2)))
        #endif
        read = 0
        write = 0
        last = now
    }
}

extension TransferJob {
    private static let writer = NSLock()

    mutating func execute(_ meter: TransferMeter, limit: Int64, records: URL? = nil,
                          volumes: TransferVolumes = TransferVolumes(),
                          localPhotos: [Shot] = [],
                          access: AnalysisAccess = AnalysisAccess(folders: Set(LibrarySettings().aiExclusions)),
                          confirmAI: (String, String) -> Bool = { _,_ in false },
                          beforePublish: (BatchInput, URL) throws -> Void = { _,_ in },
                          validate: (BatchInput) throws -> Void,
                          accepted: (BatchInput, URL) throws -> Void) throws {
        try requireLiveLibrary()
        // The UI also queues jobs. Keep the two passes indivisible even if
        // concurrent callers enter directly for the same destination disk.
        Self.writer.lock()
        defer { Self.writer.unlock() }
        #if LUMA2
        if route != .card { NASWorkload.shared.startTransfer() }
        defer { if route != .card { NASWorkload.shared.endTransfer() } }
        #endif
        meter.background = automatic == true
        meter.start(route)
        defer { meter.finish() }
        // A scoped retry must not read, overwrite or revoke any other
        // group's successful receipt. Only this pass's groups need readback.
        let current = Set(items.map { $0.photo.id })
        proofs = proofs.filter { current.contains($0.key) }
        failures = failures.filter { current.contains($0.key) }
        failureKinds = failureKinds?.filter { current.contains($0.key) }
        reused.formIntersection(current)
        localCopies = localCopies?.filter { current.contains($0.key) }
        previousProofs = previousProofs?.filter { current.contains($0.key) }
        #if LUMA2
        if !finished && resumePending != nil { resumeUnverified() }
        #endif
        let selected = (requestedGroups ?? current).subtracting(meter.deferred)
        let retryFirst = route == .backup && !finished && requestedGroups != nil
            ? selected.intersection(failures.keys) : []
        meter.total = current.intersection(selected).count
        previousProofs = (previousProofs ?? [:]).merging(proofs.filter { selected.contains($0.key) }) { _, latest in latest }
        for id in selected {
            proofs[id] = nil
            reused.remove(id)
            localCopies?[id] = nil
            failures[id] = nil
            failureKinds?[id] = nil
        }
        if localCopies == nil { localCopies = [:] }
        lastProblem = nil
        finished = false
        resumePending = true
        guard Set(items.map { $0.photo.id }).count == items.count else { throw fault("传输清单重复") }
        #if LUMA2
        let previousLog = journal(in: records)
        checkpointID = route == .backup && items.count > 1 ? UUID() : nil
        let log = journal(in: records)
        meter.written = proofs.count
        meter.verified = proofs.count
        meter.total += proofs.count
        #endif
        try save(in: records)
        #if LUMA2
        if let previousLog { try? fm.removeItem(at: previousLog) }
        #endif
        do {
            try transferBatches(meter, limit: limit, retryFirst: retryFirst, records: records, volumes: volumes,
                                localPhotos: localPhotos, access: access, confirmAI: confirmAI,
                                beforePublish: beforePublish, validate: validate, accepted: accepted)
        } catch {
            if meter.flag.value { resumePending = false }
            // A stop can arrive between two groups in the same readback pass.
            #if LUMA2
            checkpointID = nil
            #endif
            try save(in: records)
            #if LUMA2
            if let log { try? fm.removeItem(at: log) }
            #endif
            throw error
        }
        finished = meter.deferred.isEmpty
        resumePending = !finished
        requestedGroups = finished ? nil : meter.deferred
        #if LUMA2
        checkpointID = nil
        #endif
        try save(in: records)
        #if LUMA2
        if let log { try? fm.removeItem(at: log) }
        #endif
    }

    private mutating func transferBatches(_ meter: TransferMeter, limit: Int64, retryFirst: Set<String>, records: URL?,
                                          volumes: TransferVolumes, localPhotos: [Shot], access: AnalysisAccess,
                                          confirmAI: (String, String) -> Bool, beforePublish: (BatchInput, URL) throws -> Void,
                                          validate: (BatchInput) throws -> Void,
                                          accepted: (BatchInput, URL) throws -> Void) throws {
        let nas = route == .backup
        if route == .card { try checkCard(source, cardID, volumes) }
        try volumes.checkMount()
        let base = try nas ? volumes.writableNAS(destination) : prepareDestination(dir(destination), root: source)
        guard !isRecyclePath(base.path) else { throw fault("回收站不能用作接收目录") }
        if route == .card {
            guard try volumes.outsideCard(volumeDevice(dir(source)), base) else { throw fault("接收目录必须在存储卡之外") }
        }
        var primarySizes = [String: Int64]()
        var pending = [BatchInput]()
        #if LUMA2
        let uploadVolume = try nas ? volumeDevice(base) : nil
        var journalHandle: FileHandle?
        if let log = journal(in: records) {
            try Data().write(to: log, options: .withoutOverwriting)
            journalHandle = try FileHandle(forWritingTo: log)
        }
        defer { try? journalHandle?.close() }
        #endif
        try meter.beginPass("", .scan, count: meter.total - meter.verified)
        for i in items.indices {
            let id = items[i].photo.id
            if requestedGroups?.contains(id) == false || meter.deferred.contains(id) { continue }
            meter.currentID = id
            meter.name = items[i].photo.main
            try meter.update()
            let s = items[i].photo
            if route != .backup && !(s.folder == source || s.folder.hasPrefix(source + "/")) { throw fault("来源已切换") }
            if route == .card, source.hasSuffix("/M4ROOT/CLIP"), !s.isVideo || s.folder != source {
                throw fault("仅允许导入原卡视频")
            }
            guard s.validTransferGroup, !s.isVideo || (route != .download && automatic != true),
                  items[i].outputStem == nil else { throw fault("无效照片组") }
            // Unfinished groups still need a full verification, even if the
            // file size and mtime survived an interruption unchanged.
            do {
                items[i].bytes = try s.files.reduce(Int64(0)) { total, name in
                    let size = try FileStamp.read(file(s.path(name))).size
                    if name == s.main { primarySizes[id] = size }
                    return total + size
                }
            } catch {
                #if LUMA2
                // A missing local member is independent. A vanished source
                // disk or a lost destination is not a list of bad photos.
                if nas, try volumeDevice(base) == uploadVolume,
                   (try? dir(s.folder).resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true {
                    try volumes.checkMount()
                    failed(id, ImportConflict(message: error.localizedDescription, kind: .review), meter)
                    meter.processed += 1
                    continue
                }
                #endif
                throw error
            }
            meter.volume += items[i].bytes
            pending.append(items[i])
            meter.processed += 1
        }
        // The scan includes only requested groups. Prior failures outside
        // a scoped retry must not add phantom rows to this pass.
        meter.total = meter.processed + meter.verified
        let candidates = Dictionary(grouping: route == .download ? localPhotos : [], by: \.transferSize)
        // Finish explicitly requeued conflicts before writing a fresh 32 GB
        // batch. Never expand the user's retry scope or replay a success.
        let groups = retryFirst.isEmpty ? batches(pending, limit: limit) :
            batches(pending.filter { retryFirst.contains($0.photo.id) }, limit: limit) +
            batches(pending.filter { !retryFirst.contains($0.photo.id) }, limit: limit)
        #if !LUMA2
        // Scope consent to one run and one concrete source/destination pair.
        var decisions = [String: [String: Bool]]()
        #endif
        for (index, group) in groups.enumerated() {
            let part = "第 \(index+1)/\(groups.count) 批"
            var compare = [(BatchInput, [Shot])]()
            var planned = [TransferDestination]()
            try meter.beginPass(part, .plan, count: group.count)
            for item in group {
                meter.currentID = item.photo.id
                meter.name = item.photo.main
                defer { meter.processed += 1 }
                do {
                    try meter.update()
                    let size = primarySizes[item.photo.id]
                    let local = (size.flatMap { candidates[$0] } ?? []) + (candidates[nil] ?? [])
                    do { planned.append(try TransferDestination.plan(item, base: base, local: local, backup: nas,
                                                                     checkFolder: volumes.checkAutomaticFolder)) }
                    catch is TransferDestination.NeedsComparison { compare.append((item, local)) }
                } catch let error as ImportConflict {
                    failed(item.photo.id, error, meter)
                }
            }
            var targets = Set<String>()
            // Resolve ownership in the first read pass, after all unambiguous
            // writes. A repair or renamed group gets its own write and readback.
            repeat {
                try meter.beginPass(part, .write, count: planned.count)
                var staged = [StagedGroup]()
                #if LUMA2
                let listing = nas || route == .card ? TransferListing() : nil
                // Never reuse preflight listings for publication. Verification
                // indexes each folder after writes drain, refreshing on change.
                let directoryChecks = route == .card || nas ? TransferDirectoryChecks() : nil
                let flushes = nas ? UploadFlushes() : nil
                let parallel = nas && automatic != true && !requireZero && volumes.reserveDownload == nil
                    && planned.count > 1 && !planned.contains { $0.item.photo.isVideo }
                var window = [StagedGroup]()
                func writeWindow() throws {
                    guard !window.isEmpty else { return }
                    let results = try UploadWriters.write(window, listing: listing, meter: meter,
                                                          checkMount: volumes.checkMount)
                    for (stage, result) in zip(window, results) {
                        do {
                            staged.append(try result.get())
                            meter.written += 1
                        } catch let conflict as ImportConflict {
                            failed(stage.input.photo.id, conflict, meter)
                        }
                        meter.processed += 1
                    }
                    window.removeAll(keepingCapacity: true)
                }
                #else
                let listing: TransferListing? = nil
                let flushes: UploadFlushes? = nil
                #endif
                defer { try? flushes?.drain() }
                for plan in planned {
                    var queued = false
                    defer { if !queued { meter.processed += 1 } }
                    let item = plan.item
                    let s = item.photo
                    meter.currentID = s.id
                    meter.name = s.main
                    try meter.update()
                    do {
                        try volumes.checkMount()
                        try volumes.checkAutomaticFolder?(plan.folder)
                        try validate(item)
                        let stage = try autoreleasepool {
                            try StagedGroup(item, base: base, nas: nas, direct: nas, plan: plan,
                                            preserveEdits: route == .download)
                        }
                        let destination = stage.folder.path
                        #if LUMA2
                        if nas { stage.server = volumes.readback }
                        stage.directoryChecks = directoryChecks
                        let marker = dir(s.folder).appendingPathComponent(TransferReceipt.name(s.stem))
                        let receipt = try TransferReceipt.read(marker)
                        guard access.visible(s), receipt?.complete != false else {
                            throw ImportConflict(message: "来源已删除或尚未核验")
                        }
                        stage.excludeAI = s.isVideo || receipt?.aiExcluded == true || s.inheritedAIExclusion == true ||
                            access.exclusion(s.folder) != nil || access.exclusion(dir(s.folder).resolvingSymlinksInPath().path) != nil
                        #else
                        if !s.isVideo && !access.folders.isEmpty {
                            let agreed: Bool
                            if let previous = decisions[s.folder]?[destination] {
                                agreed = previous
                            } else {
                                let resolved = dir(s.folder).resolvingSymlinksInPath().path
                                let excluded = access.exclusion(s.folder) != nil || access.exclusion(resolved) != nil
                                agreed = !excluded || access.exclusion(destination) != nil || confirmAI(s.folder, destination)
                                decisions[s.folder, default: [:]][destination] = agreed
                            }
                            guard agreed else { throw ImportConflict(message: "目标允许 AI 分析，已按选择跳过") }
                        }
                        #endif
                        guard targets.insert(destination + "/" + item.destinationStem.lowercased()).inserted else {
                            throw ImportConflict(message: "本批次内目标重名，请核对后重试", kind: .review)
                        }
                        #if LUMA2
                        if parallel {
                            window.append(stage)
                            queued = true
                            if window.count == UploadWriters.width { try writeWindow() }
                            continue
                        }
                        #endif
                        let editRating = route == .download && !plan.reuseOnly && automatic != true
                        try autoreleasepool { try stage.write(editRating: editRating, listing: listing, flushes: flushes,
                                                             checkMount: volumes.checkMount,
                                                             reserve: volumes.reserveDownload) { try meter.update($0, $1) } }
                        staged.append(stage)
                        meter.written += 1
                    } catch let e as ImportConflict {
                        failed(s.id, e, meter)
                    }
                }
                #if LUMA2
                try writeWindow()
                #endif
                try flushes?.drain()
                try meter.beginPass(part, .verify, count: staged.count)
                for (index, stage) in staged.enumerated() {
                    defer { meter.processed += 1 }
                    let s = stage.input.photo
                    meter.currentID = s.id
                    meter.name = s.main
                    try meter.update()
                    do {
                        #if LUMA2
                        if index.isMultiple(of: 4), let server = stage.server {
                            server.prepare(staged[index..<min(index + 4, staged.count)])
                            try meter.update()
                        }
                        meter.readbackReason = stage.readbackReason
                        #endif
                        let result = try autoreleasepool {
                            try stage.verify(beforePublish: {
                                try volumes.checkMount()
                                try beforePublish(stage.input, stage.folder)
                                try meter.update()
                            }) {
                                #if LUMA2
                                try meter.update($0, $1, serverRead: stage.serverVerified)
                                #else
                                try meter.update($0, $1)
                                #endif
                            }
                        }
                        try meter.update()
                        if !s.isVideo && previousProofs?[s.id] != result { try accepted(stage.input, stage.folder) }
                        previousProofs?[s.id] = nil
                        proofs[s.id] = result
                        if stage.existing {
                            reused.insert(s.id)
                            if stage.reuseOnly { localCopies?[s.id] = result.first?.destinationID }
                        }
                        #if LUMA2
                        if let journalHandle {
                            let row = Checkpoint(photo: s.id, group: result, reused: stage.existing, localCopy: localCopies?[s.id])
                            var data = try JSONEncoder().encode(row)
                            data.append(10)
                            try journalHandle.write(contentsOf: data)
                            try journalHandle.synchronize()
                        }
                        #endif
                        meter.verified += 1
                        if let report = meter.progress, let receipt = transferProof(for: s) {
                            report(s.id, receipt.digest.base64EncodedString(), nil)
                        }
                    } catch let mismatch as MemberMismatch {
                        #if LUMA2
                        try volumes.checkMount()
                        let conflict = try stage.isolate(mismatch, on: uploadVolume)
                        failed(s.id, conflict, meter)
                        #else
                        throw mismatch
                        #endif
                    } catch let error as TransferReceipt.OwnershipChanged {
                        // Keep the competing marker and pending bytes untouched.
                        // A single lost publication must not restart the whole job.
                        try volumes.checkMount()
                        failed(s.id, ImportConflict(message: error.localizedDescription, kind: .review), meter)
                    } catch let e as ImportConflict {
                        failed(s.id, e, meter)
                    }
                }
                #if LUMA2
                if route == .card {
                    // Check final group membership from a new directory view,
                    // once per folder after this batch's exclusive renames.
                    let final = TransferListing()
                    for stage in staged where proofs[stage.input.photo.id] != nil {
                        let photo = stage.input.photo
                        do {
                            try checkMembers(in: stage.folder, stem: stage.input.destinationStem,
                                             expected: photo.files.map(stage.input.destinationName), listing: final)
                        } catch let error as ImportConflict {
                            proofs[photo.id] = nil
                            reused.remove(photo.id)
                            meter.verified -= 1
                            failed(photo.id, error, meter)
                        }
                    }
                }
                #endif
                planned.removeAll()
                try meter.beginPass(part, .compare, count: compare.count)
                for (item, local) in compare {
                    defer { meter.processed += 1 }
                    meter.currentID = item.photo.id
                    meter.name = item.photo.main
                    do {
                        try volumes.checkMount()
                        planned.append(try TransferDestination.plan(item, base: base, local: local, backup: nas,
                                                                   checkFolder: volumes.checkAutomaticFolder) {
                            try meter.update($0, $1)
                        })
                    } catch let error as ImportConflict {
                        failed(item.photo.id, error, meter)
                    }
                }
                compare.removeAll()
                try autoreleasepool { try save(in: records) }
            } while !planned.isEmpty
        }
        try meter.update(force: true)
    }
}
