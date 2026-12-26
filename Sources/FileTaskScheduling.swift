#if LUMA2
import Foundation

// A suspended archive still owns its confirmed groups. Only unrelated local
// card imports may borrow its slot. All state transitions run on main.
final class ArchiveReservation {
    let flag: StopFlag
    private let names: Set<String>
    private(set) var parked = false
    private var ready: DispatchSemaphore?
    var detail = ""
    var fraction = 0.0

    init(_ choices: [TransferReview.Release], flag: StopFlag) {
        self.flag = flag
        let stems = choices.flatMap { [$0.shot.stem.lowercased(), $0.retained.stem.lowercased()] }
        names = Set(stems + stems.compactMap { name in
            guard name.count > 11, name.suffix(11).first == "-", name.suffix(10).allSatisfy(\.isHexDigit)
            else { return nil }
            return String(name.dropLast(11))
        })
    }

    func permits(_ job: TransferJob) -> Bool {
        guard parked, ready == nil, job.route == .card else { return false }
        return job.items.allSatisfy { item in
            let stem = item.destinationStem.lowercased()
            // The planner may add a ten-digit digest suffix to a collision.
            return !names.contains(stem)
        }
    }

    func park(_ browser: Browser) {
        guard !parked else { return }
        parked = true
        browser.nextTask()
    }

    func requestSlot(_ browser: Browser, signal: DispatchSemaphore) {
        ready = signal
        returnSlot(browser)
    }

    func returnSlot(_ browser: Browser) {
        guard parked, browser.transfers.active == nil else { return }
        let manager = browser.transfers
        browser.copying = flag
        manager.details = detail
        manager.fraction = fraction
        manager.paused = flag.isPaused
        manager.status = manager.archiveWaiting ? "回收本机副本 · 等待 NAS 重连" : "回收本机副本"
        if let signal = ready {
            parked = false
            ready = nil
            signal.signal()
        }
    }
}

extension Browser {
    func nextRunnableTransfer() -> Int? {
        let manager = transfers
        guard manager.active == nil else { return nil }
        let slot = manager.archiveSlot
        if let slot {
            guard slot.parked, copying === slot.flag else { return nil }
        } else if manager.busy || copying != nil { return nil }
        var blocked = false
        for (index, task) in manager.waiting.enumerated() {
            guard slot?.permits(task) != false, canStart(task) else { continue }
            if task.route != .card, sharedCheckpoint != nil, task.source == root || task.destination == root,
               !online || sharedCheckpoint?.revoked == true || sharedSync != nil || pairedSync != nil || pairedRetry != nil {
                blocked = true
                continue
            }
            return index
        }
        if blocked { manager.status = online ? "等待共享保护记录" : "等待原片连接" }
        return nil
    }
}
#endif
