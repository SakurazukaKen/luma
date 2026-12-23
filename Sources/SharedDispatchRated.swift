#if LUMA2
import Foundation
import Combine

// The owner can inspect the NAS independently of the library open in the
// browser. Keep this snapshot separate from the selected revisions.
struct NASRatedQueue: Decodable {
    enum Module: String, Decodable, CaseIterable { case pose, gemma, face }

    struct Worker: Decodable, Identifiable {
        let id, name: String
        let online, compatible: Bool
        let pressure: String?
        let active: Int
    }

    struct Progress: Decodable {
        let module: Module
        let enabled: Bool
        let total, completed, active, waiting, failed, held: Int
        let outputs: Int?
        let originals, originalsVerified: Int?
        let workers: [Worker]

        var valid: Bool {
            var remaining = total
            for value in [completed, active, waiting, failed, held] {
                guard value >= 0, value <= remaining else { return false }
                remaining -= value
            }
            guard remaining == 0, Set(workers.map(\.id)).count == workers.count else { return false }
            if let originals {
                guard originals > 0, originals <= waiting,
                      let originalsVerified, originalsVerified >= 0, originalsVerified <= Int.max - originals else { return false }
            }
            var leases = active
            for worker in workers {
                guard UUID(uuidString: worker.id)?.uuidString.lowercased() == worker.id,
                      worker.active >= 0, worker.active <= leases else { return false }
                leases -= worker.active
            }
            // A lease can outlive the worker's registration.
            return true
        }
    }

    let rated: Int
    let selectionWait: Int?
    let paused: Bool
    let backfillPaused: Bool?
    let policy: String
    private(set) var modules: [Progress]

    fileprivate var owner: String?

    static func read(_ device: MacRatingDevice, toggling prior: Self? = nil, backfill: Bool = false) throws -> Self {
        var payload: [String: Any] = [:]
        if let prior {
            guard prior.owner == device.pairingID else { throw DeviceFailure.identity }
            if backfill {
                guard let paused = prior.backfillPaused else { throw SharedResultFailure.incompatible }
                payload = ["policy": prior.policy, "backfillPaused": !paused]
            } else {
                payload = ["policy": prior.policy, "paused": !prior.paused]
            }
        }
        let response = try device.call("jobs.rated", payload)
        if prior != nil, response["state"] as? String == "stale" { throw SharedResultFailure.changed }
        try SharedResultFailure.requireOK(response)
        let data = try JSONSerialization.data(withJSONObject: response)
        let order = Module.allCases
        guard var queue = try? JSONDecoder().decode(Self.self, from: data),
              queue.rated >= 0, queue.policy.count <= 128,
              !queue.policy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              queue.modules.count == order.count, Set(queue.modules.map(\.module)) == Set(order),
              queue.modules.allSatisfy(\.valid) else { throw SharedResultFailure.incompatible }
        queue.modules = order.compactMap { module in queue.modules.first { $0.module == module } }
        if let prior {
            if backfill {
                guard let paused = queue.backfillPaused, paused != prior.backfillPaused,
                      queue.paused == prior.paused else { throw SharedResultFailure.incompatible }
            } else if queue.paused == prior.paused { throw SharedResultFailure.incompatible }
        }
        queue.owner = device.pairingID
        return queue
    }
}

final class NASRatedSession: ObservableObject {
    private let paired: () throws -> MacRatingDevice?
    private let io = DispatchQueue(label: "Luma.NASRated", qos: .utility)
    private var visible = false
    private var active: StopFlag?
    private var timer: DispatchWorkItem?
    @Published private(set) var busy = false
    @Published private(set) var changing = false
    @Published private(set) var updated: Date?
    @Published private(set) var report: NASRatedQueue?
    @Published private(set) var message = ""
    @Published private(set) var needsPairing = false
    private enum Access: Error { case unpaired }

    init(paired: @escaping () throws -> MacRatingDevice?) { self.paired = paired }

    func setVisible(_ visible: Bool) {
        guard self.visible != visible else { return }
        self.visible = visible
        if visible { refresh(); return }
        timer?.cancel()
        active?.stop()
        active = nil
        report = nil
        busy = false
        changing = false
        message = ""
        updated = nil
        needsPairing = false
    }

    func toggle(_ shown: NASRatedQueue, backfill: Bool = false) {
        guard shown.policy == report?.policy, shown.owner == report?.owner,
              shown.paused == report?.paused, shown.backfillPaused == report?.backfillPaused else { return }
        load(toggling: shown, backfill: backfill)
    }

    func refresh() { load() }

    private func fail(_ error: Error, writing: Bool) {
        switch error {
        case Access.unpaired:
            needsPairing = true
            message = "请配对这台 Mac，查看和管理 NAS 分析任务。"
        case DeviceFailure.unauthorized, DeviceFailure.forbidden, DeviceFailure.identity, DeviceFailure.credential:
            needsPairing = true
            message = error.localizedDescription
        case SharedResultFailure.disabled:
            message = "自动任务未启用。请在 NAS 核对 AI 排除并批准分析模块。"
        case SharedResultFailure.offline, DeviceFailure.connection:
            message = "NAS 暂不可用，将自动重试。"
            schedule(after: 15)
        default: message = error.localizedDescription
        }
        if writing { message = "操作未确认，请刷新核对。" + message }
    }

    private func schedule(after delay: Double) {
        let next = DispatchWorkItem { [weak self] in self?.load(poll: true) }
        timer = next
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: next)
    }

    private func load(toggling prior: NASRatedQueue? = nil, backfill: Bool = false, poll: Bool = false) {
        guard visible, !busy else { return }
        timer?.cancel()
        active?.stop()
        let flag = StopFlag()
        active = flag
        if !poll {
            busy = true
            changing = prior != nil
            message = ""
        }
        let paired = paired
        io.async { [weak self] in
            guard !flag.value else { return }
            let result = Result { () -> (NASRatedQueue, Bool) in
                guard let device = try paired() else { throw Access.unpaired }
                try flag.checkpoint()
                let owner = device.pairingID
                func verifyOwner() throws {
                    try flag.checkpoint()
                    guard try paired()?.pairingID == owner, !flag.value else { throw DeviceFailure.identity }
                }
                let queue: NASRatedQueue
                var stale = false
                do {
                    queue = try NASRatedQueue.read(device, toggling: prior, backfill: backfill)
                } catch SharedResultFailure.changed where prior != nil {
                    // Another owner changed policy. Read the outcome without resubmitting.
                    try verifyOwner()
                    queue = try NASRatedQueue.read(device)
                    stale = true
                }
                try verifyOwner()
                return (queue, stale)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active === flag else { return }
                self.active = nil
                self.busy = false
                self.changing = false
                self.needsPairing = false
                switch result {
                case .success(let (queue, stale)):
                    self.report = queue
                    self.updated = Date()
                    let delay: Double = queue.modules.contains { $0.active > 0 } ? 5 : 15
                    self.schedule(after: queue.selectionWait.map { min(5, max(1, Double($0))) } ?? delay)
                    self.message = stale ? "队列状态已变化，本次未修改。已刷新进度。" : ""
                case .failure(let error):
                    self.report = nil
                    self.updated = nil
                    self.fail(error, writing: prior != nil)
                }
            }
        }
    }
}
#endif
