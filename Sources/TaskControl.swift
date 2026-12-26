#if LUMA2
import Foundation

enum TaskCommand: String {
    case pause, resume, retry, history, cancel, missing, rerun, rebuild, clear
}

// Keep each scope independent. UserDefaults is the application's isolated
// preference store, namespaced here by the library's own database.
final class TaskHolds {
    private let lock = NSLock()
    private let key: String
    private var history: Set<String>
    private var entries: Set<String>
    init(_ url: URL) {
        key = "taskHolds." + hashName(url.path)
        entries = Set(prefs.stringArray(forKey: key) ?? [])
        history = Set(prefs.stringArray(forKey: key + ".done") ?? [])
    }

    func flag(_ queue: TaskQueue) -> StopFlag {
        let flag = StopFlag()
        flag.pausedByTask = { self.holds(queue) }
        return flag
    }

    func hide(_ tasks: [GalleryTask]) {
        history.formUnion(tasks.filter { $0.state == .completed }.map { hashName($0.id) })
        prefs.set(Array(history), forKey: key + ".done")
    }

    func hidden(_ id: String) -> Bool {
        !history.isEmpty && history.contains(hashName(id))
    }

    func explicit(_ queue: TaskQueue?, id: String? = nil) -> Bool {
        lock.withLock { entries.contains(id ?? queue?.rawValue ?? "all") }
    }

    func holds(_ queue: TaskQueue, id: String? = nil) -> Bool {
        lock.withLock {
            entries.contains(queue.rawValue) || (id.map(entries.contains) ?? false) ||
                (entries.contains("all") && queue != .ratings && queue != .manual)
        }
    }

    var ratingHolds: Set<String> {
        lock.withLock {
            Set(entries.filter { $0.hasPrefix("rating:") }.map { String($0.dropFirst("rating:".count)) })
        }
    }

    func set(_ paused: Bool, queue: TaskQueue?, id: String?) {
        let scope = id ?? queue?.rawValue ?? "all"
        lock.withLock { if paused { entries.insert(scope) } else { entries.remove(scope) } }
        prefs.set(Array(entries), forKey: key)
    }
}

extension TransferJob {
    var taskQueue: TaskQueue {
        route == .card ? .card : route == .backup ? .upload : historical == true ? .historical : .download
    }

    func groupKey(_ photo: String) -> String { id.uuidString + ":" + photo }
}

extension Browser {
    func canStart(_ job: TransferJob) -> Bool {
        guard !effectiveExclusions.excludesAutomatic(job) else { return false }
        // A crash can land between the last group checkpoint and job commit.
        if job.route == .backup, job.requestedGroups?.isEmpty == true, !job.items.isEmpty,
           job.proofs.count == job.items.count { return !holds.holds(job.taskQueue) }
        return !holds.holds(job.taskQueue) && job.items.contains {
            job.requestedGroups?.contains($0.photo.id) != false &&
                !holds.holds(job.taskQueue, id: job.groupKey($0.photo.id))
        }
    }

    func retryFailed(_ tasks: [GalleryTask]) throws {
        let failed = Set(tasks.filter { $0.state == .failed }.map(\.id))
        let manager = transfers
        var automatic = false
        for var job in manager.jobs where manager.active != job.id {
            let groups = Set(job.items.map { $0.photo.id }.filter { failed.contains(job.groupKey($0)) })
            guard !groups.isEmpty else { continue }
            job.requestedGroups = groups
            job.retryCount = nil
            job.lastProblem = nil
            manager.retries[job.id] = nil
            if job.automatic == true {
                job.resumePending = true
                job.finished = false
                try job.save()
                if let digest = job.items.first?.photo.evidence?.digest {
                    manager.rated.requests[digest]?.ready = manager.clock()
                }
                manager.refresh()
                automatic = true
            } else {
                enqueue(job, present: false)
            }
        }
        if automatic { resumePairedLibrary() }
    }
}

extension TaskWorkspace {
    func paused(_ queue: TaskQueue?, item: GalleryTask? = nil) -> Bool {
        if let item, item.queue.category == .analysis { return item.independentPause }
        if let queue, queue.category == .analysis, let shared {
            return shared.paused.contains(queue.rawValue)
        }
        return browser?.holds.explicit(queue, id: item?.id) == true ||
            (queue == nil && shared?.paused.contains("all") == true)
    }

    func perform(_ action: TaskCommand, queue: TaskQueue? = nil, item: GalleryTask? = nil) {
        guard let browser, !sending else { return }
        feedback = ""
        let sharedScope = queue == nil || queue?.category == .analysis
        if action == .pause || action == .resume {
            if queue?.category != .analysis || item == nil {
                browser.holds.set(action == .pause, queue: queue, id: item?.id)
                update(force: true)
                if action == .resume {
                    browser.resumeTransfers()
                    browser.pollPairedLibrary()
                }
            }
        }
        if !sharedScope, let queue {
            let selected = item.map { [$0] } ?? overview.queues[queue] ?? []
            if action == .history { browser.holds.hide(selected) }
            if action == .retry {
                do { try browser.retryFailed(selected) }
                catch { feedback = "部分请求未保存 · " + error.localizedDescription }
            }
            update(force: true)
            return
        }
        guard let shared else {
            feedback = "仅应用于本机 · NAS 未确认，请连接后重试"
            return
        }
        var fields: [String: Any] = ["policy": shared.policy, "queue": queue?.rawValue ?? "all", "action": action.rawValue]
        if let item {
            guard let frame = item.frame, item.queue == queue else { return }
            fields["frames"] = [frame]
        }
        sendControl(fields, shared: shared, poll: action == .cancel || action == .clear)
    }

    func prefer(_ node: String?, for queue: TaskQueue) {
        guard let shared, shared.routing?.modules.contains(queue) == true else { return }
        sendControl(["action": "prefer", "queue": queue.rawValue, "node": node as Any? ?? NSNull(),
                     "policy": shared.policy], shared: shared)
    }

    func setPaused(_ paused: Bool, node: ComputeRouting.Node) {
        guard let shared else { return }
        sendControl(["action": paused ? "pause" : "resume", "queue": "node", "node": node.id,
                     "policy": shared.policy], shared: shared)
    }

    private func sendControl(_ request: [String: Any], shared: NASOverview.Snapshot, poll: Bool = false) {
        guard let browser, !sending else { return }
        let peer = browser.ratingPeer
        invalidateRead()
        sending = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { () throws -> Int in
                guard let device = try peer(), device.pairingID == shared.pairing else { throw DeviceFailure.identity }
                let reply = try device.call("jobs.control", request)
                try SharedResultFailure.requireOK(reply)
                guard try peer()?.pairingID == shared.pairing, let count = reply["changed"] as? Int else {
                    throw DeviceFailure.identity
                }
                return count
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.sending = false
                switch result {
                case .success(let count):
                    self.feedback = "NAS 已确认 · 更新 \(count) 项"
                    if poll { self.browser?.pollPairedLibrary() }
                case .failure(let error):
                    self.feedback = "NAS 未确认，请刷新后重试 · " + error.localizedDescription
                }
                self.refresh()
            }
        }
    }
}
#endif
