import AppKit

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
            .compactMap { try? JSONDecoder().decode(Self.self, from: Data(contentsOf: $0)) }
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
    private var phase: String?
    private var checking = false
    private var route = Route.backup
    private var timing = TransferTiming()
    private var read: Int64 = 0, write: Int64 = 0
    private let process: ProcessInfo
    private var activity: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private let sleeping = StopFlag()
    private var last: TimeInterval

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
        activity = process.beginActivity(options: background ? .background : .userInitiated, reason: "Luma · " + route.rawValue)
    }

    func finish() {
        if let activity { process.endActivity(activity) }
        activity = nil
    }

    func beginPass(_ part: String, checking: Bool) throws {
        if phase != nil { try update(force: true) }
        self.checking = checking
        phase = part + (checking ? " · 回读校验" : " · 写入")
        name = ""
        last = process.systemUptime
        try update(force: true)
    }

    func update(_ r: Int64 = 0, _ w: Int64 = 0, force: Bool = false) throws {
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
        let rates = checking ? "\(target) 回读 \(speed(read))"
            : "\(source)读取 \(speed(read))    \(target) 写入 \(speed(write))"
        if phase != nil { timing.record(checking: checking, bytes: read, seconds: elapsed) }
        var eta = "估算中"
        if let seconds = timing.remaining(volume: volume) {
            let minutes = Int(ceil(seconds / 60))
            eta = minutes < 60 ? "约 \(minutes) 分钟" : "约 \(minutes / 60) 小时 \(minutes % 60) 分钟"
        }
        let detail = phase == nil ? "正在统计文件大小…"
            : "\(rates)    已写 \(size(bytes))    来源 \(size(volume))\n剩余（含校验）\(eta)    \(name)"
        progress?(currentID, nil, nil)
        publish("\(phase ?? "扫描文件")    已写入或复用 \(written)/\(total) 组    已校验 \(verified)/\(total) 组",
                detail, Double(written + verified) / Double(max(1, total * 2)))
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
        let selected = (requestedGroups ?? current).subtracting(meter.deferred)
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
        try save(in: records)
        do {
            try transferBatches(meter, limit: limit, records: records, volumes: volumes,
                                localPhotos: localPhotos, access: access, confirmAI: confirmAI,
                                beforePublish: beforePublish, validate: validate, accepted: accepted)
        } catch {
            if meter.flag.value { resumePending = false }
            // A stop can arrive between two groups in the same readback pass.
            try save(in: records)
            throw error
        }
        finished = meter.deferred.isEmpty
        resumePending = !finished
        requestedGroups = finished ? nil : meter.deferred
        try save(in: records)
    }

    private mutating func transferBatches(_ meter: TransferMeter, limit: Int64, records: URL?,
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
        var pending = [BatchInput]()
        for i in items.indices {
            let id = items[i].photo.id
            if requestedGroups?.contains(id) == false || meter.deferred.contains(id) { continue }
            meter.currentID = id
            try meter.update()
            let s = items[i].photo
            if route != .backup && !(s.folder == source || s.folder.hasPrefix(source + "/")) { throw fault("来源已切换") }
            guard s.validTransferGroup, !s.isVideo || (route != .download && automatic != true),
                  items[i].outputStem == nil else { throw fault("无效照片组") }
            // Reuse bytes, never a previous verification. Size and mtime
            // can both survive in-place corruption or a remounted volume.
            items[i].bytes = try s.files.reduce(Int64(0)) { try $0 + FileStamp.read(file(s.path($1))).size }
            meter.volume += items[i].bytes
            pending.append(items[i])
        }
        meter.total = pending.count
        let candidates = Dictionary(grouping: route == .download ? localPhotos : [], by: \.transferSize)
        let groups = batches(pending, limit: limit)
        #if !LUMA2
        // Scope consent to one run and one concrete source/destination pair.
        var decisions = [String: [String: Bool]]()
        #endif
        for (index, group) in groups.enumerated() {
            let part = "第 \(index+1)/\(groups.count) 批"
            var compare = [(BatchInput, [Shot])]()
            var planned = [TransferDestination]()
            for item in group {
                meter.currentID = item.photo.id
                do {
                    try meter.update()
                    let size = try FileStamp.read(file(item.photo.path(item.photo.main))).size
                    let local = (candidates[size] ?? []) + (candidates[nil] ?? [])
                    do { planned.append(try TransferDestination.plan(item, base: base, local: local,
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
                try meter.beginPass(part, checking: false)
                var staged = [StagedGroup]()
                for plan in planned {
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
                        let editRating = route == .download && !plan.reuseOnly && automatic != true
                        try autoreleasepool { try stage.write(editRating: editRating, checkMount: volumes.checkMount,
                                                             reserve: volumes.reserveDownload) { try meter.update($0, $1) } }
                        staged.append(stage)
                        meter.written += 1
                    } catch let e as ImportConflict {
                        failed(s.id, e, meter)
                    }
                }
                try meter.beginPass(part, checking: true)
                for stage in staged {
                    let s = stage.input.photo
                    meter.currentID = s.id
                    meter.name = s.main
                    try meter.update()
                    do {
                        let result = try autoreleasepool {
                            try stage.verify(beforePublish: {
                                try volumes.checkMount()
                                try beforePublish(stage.input, stage.folder)
                                try meter.update()
                            }) { try meter.update($0, $1) }
                        }
                        try meter.update()
                        if !s.isVideo && previousProofs?[s.id] != result { try accepted(stage.input, stage.folder) }
                        previousProofs?[s.id] = nil
                        proofs[s.id] = result
                        if stage.existing {
                            reused.insert(s.id)
                            if stage.reuseOnly { localCopies?[s.id] = result.first?.destinationID }
                        }
                        meter.verified += 1
                        if let report = meter.progress, let receipt = transferProof(for: s) {
                            report(s.id, receipt.digest.base64EncodedString(), nil)
                        }
                    } catch let e as ImportConflict {
                        failed(s.id, e, meter)
                    }
                }
                planned.removeAll()
                for (item, local) in compare {
                    meter.currentID = item.photo.id
                    meter.name = item.photo.main
                    do {
                        try volumes.checkMount()
                        planned.append(try TransferDestination.plan(item, base: base, local: local,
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
