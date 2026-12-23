#if LUMA2
import Combine
import Foundation
import IOKit.ps

extension MacWorkerCapability {
    var title: String {
        switch profile {
        case SemanticProfile.shared.remoteID: return "Large 256"
        case SemanticProfile.gemma560.remoteID: return "EmbeddingGemma 2 · 560"
        case Self.faceProfile: return "SCRFD + LVFace · CPU"
        default: return surface ? "SAM v4 + MHR" : "SAM v4"
        }
    }
}

// The application owns one optional worker. Only the event gate and the UI
// snapshot cross queues. Pairing, model discovery, pipes and TLS are serial.
final class MacWorkerController: ObservableObject {
    static let shared = MacWorkerController()

    struct Status: Equatable {
        var loading = true
        var running = false
        var node: String?
        var message = ""
        var models = ""
        var warning = ""
        var completed = 0
    }

    @Published private(set) var status = Status()
    let activity = MacWorkerActivity()
    private let queue = DispatchQueue(label: "Luma2.idleWorker", qos: .background)
    private var snapshot = Status()
    private var registration: MacWorkerRegistration { MacWorkerRegistration(store: prefs) }
    private var device: MacDevice?
    private var session: MacWorkerSession?
    private var engine: MacWorkerProcess?
    private var unavailable = Set<String>()
    private var timer, power: DispatchSourceTimer?
    private var next = DispatchTime.now()
    private var reported = ""
    private var resources: URL { Bundle.main.resourceURL! }

    private func publish(_ message: String) {
        snapshot.message = message
        snapshot.loading = false
        snapshot.running = timer != nil
        snapshot.node = device.map { "\($0.name) · \($0.host):\($0.port)" }
        let current = snapshot
        RunLoop.main.perform(inModes: [.default, .modalPanel]) { [weak self] in
            if self?.status != current { self?.status = current }
        }
    }

    // Skip pairing files and model inspection at startup without consent.
    func start() {
        queue.async { [self] in
            guard registration.pairing != nil, !registration.paused else { return }
            load(resume: true)
        }
    }

    func inspect() { queue.async { [self] in if timer == nil { load(resume: false) } } }

    private func load(resume: Bool) {
        do {
            let saved = try MacDevice.saved(role: .worker)
            if device != saved {
                session = nil
                snapshot = Status()
                device = saved
            }
            guard let device else { return publish("未配对计算节点") }
            if resume && registration.enabled(for: device.pairingID) { return run(device) }
            publish(device.pairingID == registration.pairing ? "已手动暂停" : "已有计算节点凭据，尚未开启自动接单")
        } catch { publish(error.localizedDescription) }
    }

    func pair(host: String, port: UInt16, code: String, name: String) {
        status.loading = true
        queue.async { [self] in
            do {
                guard try MacDevice.saved(role: .worker) == nil else { return load(resume: false) }
                let paired = try MacDevice.pair(host: host, port: port, code: code, name: name, role: .worker)
                try paired.save(role: .worker)
                device = paired
                registration.enable(paired.pairingID)
                run(paired)
            } catch { publish(error.localizedDescription) }
        }
    }

    func enable() {
        status.loading = true
        queue.async { [self] in
            do {
                guard let device, try MacDevice.saved(role: .worker) == device else { return load(resume: false) }
                registration.enable(device.pairingID)
                run(device)
            } catch { publish(error.localizedDescription) }
        }
    }

    func pause(forget: Bool = false) {
        // Signal before dispatch. A model may be blocked in a pipe read.
        activity.pause()
        status.loading = true
        status.message = "正在让出任务…"
        // A pending TLS request can take longer than the app's exit grace.
        // Persist the choice independently of that request.
        let change = DispatchWorkItem { [self] in registration.pause() }
        DispatchQueue.global(qos: .utility).async(execute: change)
        queue.async { [self] in
            change.wait()
            stop()
            if forget {
                do {
                    guard try MacDevice.saved(role: .worker) == device else { return load(resume: false) }
                    try MacDevice.forget(role: .worker)
                    registration.forget()
                    device = nil
                    session = nil
                    snapshot = Status()
                    publish("已移除本机节点凭据，请在 NAS 撤销原授权。")
                } catch { publish(error.localizedDescription) }
            } else { publish("已手动暂停") }
        }
    }

    func shutdown(_ done: @escaping () -> Void) {
        activity.pause()
        queue.async { [self] in
            let finishing = engine != nil
            stop(exiting: true)
            // A child ignoring SIGTERM is killed after 300 ms. Don't end
            // the parent process before its outstanding kill can run.
            DispatchQueue.main.asyncAfter(deadline: .now() + (finishing ? 0.4 : 0), execute: done)
        }
    }

    private func stop(exiting: Bool = false) {
        timer?.cancel()
        timer = nil
        power?.cancel()
        power = nil
        engine?.stop()
        engine = nil
        if let session, (try? MacDevice.saved(role: .worker)) == device {
            try? session.release(pressure: "manual")
            let reports = exiting ? [] : session.reports(installed())
            _ = try? device?.call("jobs.demand", ["capabilities": reports, "pressure": "manual"])
        }
    }

    private static func battery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return source as String == kIOPSBatteryPowerValue
    }

    private func run(_ node: MacDevice) {
        guard timer == nil else { return }
        if session == nil { session = MacWorkerSession(call: node.call) }
        session?.resetCompatibility()
        unavailable.removeAll()
        activity.onBattery(Self.battery())
        activity.resume()
        let monitor = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        monitor.setEventHandler { [activity] in activity.onBattery(Self.battery()) }
        monitor.schedule(deadline: .now() + 1, repeating: 1)
        power = monitor
        monitor.resume()
        next = .now()
        let clock = DispatchSource.makeTimerSource(queue: queue)
        clock.setEventHandler { [weak self] in autoreleasepool { self?.poll() } }
        clock.schedule(deadline: .now(), repeating: 1)
        timer = clock
        clock.resume()
        publish("已开启，等待空闲")
    }

    private func installed() -> [MacWorkerCapability] {
        let access = AnalysisAccess(folders: Set(prefs.stringArray(forKey: "aiExcludedFolders") ?? []))
        let found = MacWorkerModels.discover(resources: resources, access: access)
        let ready = found.filter { !unavailable.contains($0.profile) }
        snapshot.models = ready.map(\.title).joined(separator: "  /  ")
        let failed = found.filter { unavailable.contains($0.profile) }.map(\.title)
        snapshot.warning = failed.isEmpty ? "" : failed.joined(separator: "、") + " 启动失败。修复后暂停再开启。"
        return ready
    }

    private func poll() {
        guard timer != nil, let device, let session else { return }
        let ticket = activity.ticket
        let pressure = { [activity] in activity.pressure(since: ticket) }
        let busy = pressure()
        guard busy != "manual", .now() >= next || busy != reported else { return }
        reported = busy
        next = .now() + 15
        do {
            guard try MacDevice.saved(role: .worker) == device, registration.enabled(for: device.pairingID) else {
                self.session = nil
                stop()
                return load(resume: false)
            }
            let models = installed()
            if models.isEmpty {
                engine = nil
                _ = try? device.call("jobs.demand", ["capabilities": [], "pressure": "manual"])
                return publish("没有可用的本机模型")
            }
            let result = try session.poll(models, pressure: pressure, accepted: { [self] in
                snapshot.completed += 1
                publish("已完成，等待下一张")
            }) { [self] model in
                if engine?.capability != model || engine?.available != true {
                    engine = nil
                    publish("正在加载 " + model.title)
                    do {
                        engine = try MacWorkerModels.start(model, resources: resources, pressure: { !session.interruption(pressure()).isEmpty })
                    } catch {
                        if session.interruption(pressure()).isEmpty { unavailable.insert(model.profile) }
                        throw error
                    }
                }
                guard let engine else { throw MacWorkerProcess.Failure.engine }
                publish("正在计算 · " + model.title)
                return engine.encode
            }
            snapshot.warning += session.warning
            if result.state != "accepted" && !session.selecting { engine = nil }
            switch result.state {
            case "accepted":
                // Keep the idle heartbeat but let an active batch go straight
                // to the next demand, subject only to the NAS throttle.
                next = .now() + result.delay
                timer?.schedule(deadline: next, repeating: 1, leeway: .milliseconds(5))
                publish("已完成，等待下一张")
            case "waiting":
                next = .now() + (session.selecting ? 2 : 6)
                publish(session.selecting ? "等待选择网格人物" : "空闲待命")
            case "editing": publish("选片中，空闲 15 秒后继续")
            case "battery": publish("电池供电，接通电源后继续")
            case "manual": break
            case "paused": publish("NAS 暂停调度")
            case "volume": publish("等待 NAS 访问，请检查网络卷权限或连接")
            case "restricted": publish("共享来源访问受限，已让出任务")
            case "disabled": publish("NAS 尚未启用对应任务")
            case "incompatible": publish(DeviceFailure.incompatible.localizedDescription)
            default: publish("当前任务未提交，稍后重试")
            }
        } catch {
            engine = nil
            if !pressure().isEmpty { return }
            if let error = error as? DeviceFailure {
                if [.unauthorized, .identity, .forbidden, .incompatible].contains(error) {
                    self.session = nil
                    stop()
                    registration.pause()
                }
                publish(error.localizedDescription)
            } else {
                next = .now() + 2
                publish("本机引擎不可用，请检查离线模型和运行环境。")
            }
        }
    }
}
#endif
