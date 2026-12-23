import Foundation
import IOKit.ps

struct SemanticSettings: Codable, Equatable {
    var runtime: URL
    // Required when decoding. Legacy settings without a profile meant Base.
    var selected: SemanticProfile = .gemma560
    var profile: SemanticProfile { selected }
    var installation: SemanticInstallation { SemanticInstallation(profile: profile, runtime: runtime) }
    var syncEnabled: Bool { mirrorNAS == true }
    var paused = false
    var mirrorNAS: Bool?
    var allowBattery = false
    var continueAfterExit = false
}

extension Shot {
    var analysisFailureKey: String { hashName(id + "\0" + (frameVersion ?? "")) }
}

struct SemanticProgress: Codable {
    var errors: [String: String]?
    var profile: SemanticProfile?
    var protection: String?
    var completed = 0, reused = 0, failed = 0, offline = 0, total = 0
    var issue = "", state = "正在准备"
    var finished = false
}

private struct SemanticWork: Codable {
    let id: UUID
    let settings: SemanticSettings
    let folders: Set<String>
    let protection: String?
    let shared: SharedRead?
    let shots: [Shot]
    let offline: Set<String>
}

// Only the latest inventory is authorized. A saved queue alone never confers
// permission to reopen originals, even after a crash or while Luma is closed.
final class SemanticService {
    let directory: URL
    let resources: URL
    let queue = DispatchQueue(label: "Luma.Semantic.Queue", qos: .utility)
    let queries = DispatchQueue(label: "Luma.Semantic.Search", qos: .userInitiated)
    private let lock = NSLock()
    private var epoch = UUID()
    private var process: Process?
    var computing: Bool { lock.withLock { process?.isRunning == true } }
    private var encoder: SemanticEncoder?
    private let searchQueue = DispatchSpecificKey<Bool>()
    private var reader: SemanticIndex?
    private var releaseReader: DispatchWorkItem?
    private var pressure: DispatchSourceMemoryPressure?
    private var config: URL { directory.appendingPathComponent("semantic-settings.json") }
    private var token: URL { directory.appendingPathComponent("semantic-active") }
    private var inventory: URL { directory.appendingPathComponent("semantic-queue.json") }
    private var report: URL { directory.appendingPathComponent("semantic-progress.json") }

    init(directory: URL, resources: URL = Bundle.main.resourceURL!) {
        self.directory = directory
        self.resources = resources
        queries.setSpecific(key: searchQueue, value: true)
        retireLegacyWork()
    }

    private func retireLegacyWork() {
        // Never promote a historical Python path to a trusted Gemma installation.
        let retired = ["Siglip2-75de2d55-sRGB2560-v1", "Siglip2-3f9f96cb-sRGB2560-v1",
                       "Siglip2-787800c8-sRGB2560-v1"]
        func object(_ url: URL) -> [String: Any]? {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        func obsolete(_ settings: [String: Any]) -> Bool {
            settings["runtime"] is String && (settings["selected"] == nil ||
                retired.contains(settings["selected"] as? String ?? ""))
        }
        if let settings = object(config), obsolete(settings) { _ = unlink(config.path) }
        if let job = object(inventory), let settings = job["settings"] as? [String: Any], obsolete(settings) {
            if let id = job["id"] as? String, (try? Data(contentsOf: token)) == Data(id.utf8) {
                _ = unlink(token.path)
            }
            _ = unlink(inventory.path)
        }
        if let profile = object(report)?["profile"] as? String, retired.contains(profile) {
            _ = unlink(report.path)
        }
    }

    // Only the serial query queue can reuse a connection. Other callers
    // (including model comparisons) retain their own short-lived readers.
    func activeIndex() throws -> SemanticIndex {
        guard let settings else { throw fault("请先启用本机模型") }
        guard DispatchQueue.getSpecific(key: searchQueue) == true else {
            return try SemanticIndex(directory: directory, profile: settings.profile)
        }
        if pressure == nil {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queries)
            source.setEventHandler { [weak self] in self?.reader = nil }
            source.resume()
            pressure = source
        }
        let index: SemanticIndex
        if let reader, reader.profile == settings.profile, reader.isCurrentFile { index = reader }
        else {
            reader = nil
            index = try SemanticIndex(directory: directory, profile: settings.profile, cacheQueries: true)
            reader = index
        }
        releaseReader?.cancel()
        let release = DispatchWorkItem { [weak self] in self?.reader = nil }
        releaseReader = release
        queries.asyncAfter(deadline: .now() + 60, execute: release)
        return index
    }

    var settings: SemanticSettings? {
        try? JSONDecoder().decode(SemanticSettings.self, from: Data(contentsOf: config))
    }

    func configure(_ value: SemanticSettings?) throws {
        cancel()
        if let value {
            let data = try JSONEncoder().encode(value)
            if let prior = settings?.profile, value.profile != prior {
                try SemanticIndex(directory: directory, profile: value.profile).replace(prior) {
                    try data.write(to: config, options: .atomic)
                }
            } else {
                try data.write(to: config, options: .atomic)
            }
        } else if fm.fileExists(atPath: config.path) {
            try fm.removeItem(at: config)
        }
        queries.async { self.encoder = nil }
    }

    private func queryEncoder() throws -> SemanticEncoder {
        guard let settings else { throw fault("请先导入并启用本机模型") }
        if encoder?.runtime != settings.runtime || encoder?.profile != settings.profile {
            encoder = SemanticEncoder(runtime: settings.runtime, resources: resources, profile: settings.profile)
        }
        return encoder!
    }

    func query(_ text: String) throws -> SemanticVector {
        try queryEncoder().text(text)
    }

    func screenshot(_ url: URL, access: AnalysisAccess) throws -> SemanticVector {
        let input = try access.temporaryInput(url)
        return try queryEncoder().image(input.image)
    }

    func cancel() {
        queries.async { [weak self] in self?.reader = nil }
        lock.withLock {
            epoch = UUID()
            try? fm.removeItem(at: token)
            if let process, process.isRunning { process.terminate() }
            process = nil
            try? fm.removeItem(at: inventory)
        }
    }

    func pauseAndClear() throws {
        if var settings {
            settings.paused = true
            try configure(settings)
        }
        try AnalysisLifecycle(directory: directory).clear()
        try resetProgress()
    }

    func resetProgress() throws {
        if unlink(report.path) != 0 && errno != ENOENT { throw fault("无法清除上次分析进度") }
    }

    func progress() throws -> SemanticProgress {
        var value = try JSONDecoder().decode(SemanticProgress.self, from: Data(contentsOf: report))
        if !value.finished, lock.withLock({ process?.isRunning == false }) {
            value.state = "进程已中断，请重试"
        }
        return value
    }

    func launch(_ source: [Shot], access: AnalysisAccess, priority: Set<String>, offline: Set<String>,
                flag: StopFlag = StopFlag()) throws -> Process {
        let generation = lock.withLock { epoch }
        guard let settings, !settings.paused else { throw fault("分析尚未启用或已暂停") }
        try access.checkRuntime(settings.runtime)
        let allowed = source.filter(access.allows)
        let shots = priority.isEmpty ? allowed :
            allowed.filter { priority.contains($0.id) } + allowed.filter { !priority.contains($0.id) }
        let unavailable = offline.isEmpty ? [] : offline.intersection(shots.lazy.map(\.id))
        let work = SemanticWork(id: UUID(), settings: settings, folders: access.folders, protection: access.token, shared: access.shared, shots: shots, offline: unavailable)
        let data = try JSONEncoder().encode(work)
        let task = Process()
        task.executableURL = Bundle.main.executableURL
        task.arguments = ["--semantic-worker", directory.path, work.id.uuidString]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.qualityOfService = .background
        try lock.withLock {
            try flag.checkpoint()
            guard epoch == generation else { throw fault("任务已取消") }
            try data.write(to: inventory, options: .atomic)
            try Data(work.id.uuidString.utf8).write(to: token, options: .atomic)
            try JSONEncoder().encode(SemanticProgress(total: shots.count)).write(to: report, options: .atomic)
            try task.run()
            process = task
        }
        return task
    }

    static func runWorker() -> Never {
        guard CommandLine.arguments.count == 4, let id = UUID(uuidString: CommandLine.arguments[3]) else { exit(1) }
        let service = SemanticService(directory: dir(CommandLine.arguments[2]))
        do { try service.run(id); exit(0) }
        catch { exit(1) }
    }

    private func run(_ id: UUID) throws {
        let expected = Data(id.uuidString.utf8)
        func authorized() -> Bool { (try? Data(contentsOf: token)) == expected }
        guard authorized() else { return }
        var progress = SemanticProgress()
        var last = Date.distantPast
        func publish(force: Bool = false) throws {
            if !force && -last.timeIntervalSinceNow < 0.5 { return }
            guard authorized() else { return }
            last = Date()
            try JSONEncoder().encode(progress).write(to: report, options: .atomic)
        }
        do {
            let work = try JSONDecoder().decode(SemanticWork.self, from: Data(contentsOf: inventory))
            guard work.id == id, !work.settings.paused else { return }
            progress.total = work.shots.count
            progress.profile = work.settings.profile
            progress.protection = work.protection
            progress.errors = [:]
            guard work.protection == nil || work.shared != nil else { return }
            let policy = AnalysisAccess(folders: work.folders, token: work.protection, shared: work.shared)
            try policy.checkRuntime(work.settings.runtime)
            let index = try SemanticIndex(directory: directory, profile: work.settings.profile)
            guard try index.policyToken() == work.protection else { return }
            let encoder = SemanticEncoder(runtime: work.settings.runtime, resources: resources, profile: work.settings.profile)
            var lastBatteryCheck = Date.distantPast
            for shot in work.shots {
                if !work.settings.allowBattery, -lastBatteryCheck.timeIntervalSinceNow > 5 {
                    while let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                          let power = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue(),
                          power as String == kIOPSBatteryPowerValue {
                        guard authorized() else { return }
                        progress.state = "电池供电，已暂停"
                        try publish()
                        Thread.sleep(forTimeInterval: 5)
                    }
                    lastBatteryCheck = Date()
                }
                guard authorized() else { return }
                progress.state = "正在分析"
                try publish()
                if let source = shot.frameVersion, try index.contains(source) {
                    progress.reused += 1
                    progress.completed += 1
                } else if work.offline.contains(shot.id) {
                    progress.offline += 1
                } else {
                    do {
                        try autoreleasepool {
                            try index.analyze(shot, access: policy, encoder: encoder, authorized: authorized)
                        }
                        progress.completed += 1
                    } catch {
                        progress.failed += 1
                        progress.errors?[shot.analysisFailureKey] = error.localizedDescription
                        progress.issue = shot.main + " · " + error.localizedDescription
                        if !encoder.available { throw error }
                    }
                }
            }
            progress.finished = true
            progress.state = "本轮完成"
            try publish(force: true)
        } catch {
            progress.state = "分析中断"
            progress.issue = error.localizedDescription
            progress.finished = true
            try publish(force: true)
            throw error
        }
    }
}
