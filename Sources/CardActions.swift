#if LUMA2
import Foundation

extension CardReview {
    func importJob(selected: Set<String>, destination: String, volumes: TransferVolumes = TransferVolumes()) throws -> TransferJob {
        let source = volume.path + "/DCIM"
        try checkCard(source, cardID, volumes)
        let items = rows.compactMap { row -> BatchInput? in
            guard selected.contains(row.id), row.status.canImport else { return nil }
            var input = BatchInput(photo: row.shot, rating: 0, catalogDate: row.day)
            input.cardStamps = row.stamps
            return input
        }
        guard !items.isEmpty else { throw fault("没有可导入的照片") }
        return TransferJob(route: .card, source: source, destination: destination, items: items, cardID: cardID)
    }

    func videoJobs(selected: Set<String>, destination: String, options: VideoArchive,
                   volumes: TransferVolumes = TransferVolumes()) throws -> [TransferJob] {
        let dcim = volume.path + "/DCIM"
        try checkCard(dcim, cardID, volumes)
        let clip = volume.path + "/M4ROOT/CLIP"
        let groups = Dictionary(grouping: movies.filter { selected.contains($0.photo.id) }) {
            $0.photo.folder == clip ? clip : dcim
        }
        return groups.map { source, group in
            TransferJob(route: .card, source: source, destination: destination, items: group.map {
                var input = $0
                input.video = options
                return input
            }, cardID: cardID)
        }
    }

    private struct RemovalInterrupted: Error { let file: String }

    struct Cleared {
        var removed = 0
        var skipped = 0
        var issues = [String]()
    }

    // The reconnect worker only probes the configured share. The serial
    // card worker owns both the selection and every removal, even on retry.
    private final class Retry {
        let done = DispatchSemaphore(value: 0)
        let cancelled = StopFlag()
        var connected = false
        var attempts = 0

        init(_ network: Network, volumes: TransferVolumes, flag: StopFlag, delays: ArraySlice<Int>,
             waiting: @escaping (Int) -> Void) {
            DispatchQueue.global(qos: .utility).async { [self] in
                defer { done.signal() }
                let stopped = { [cancelled] in flag.value || cancelled.value }
                for delay in delays {
                    guard !stopped() else { return }
                    attempts += 1
                    waiting(delay)
                    for _ in 0..<(delay * 10) {
                        if stopped() { return }
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    guard !stopped() else { return }
                    if !network.available(volumes) {
                        let ready = DispatchSemaphore(value: 0)
                        Browser.mountConfiguredShare(network.root, cancelled: stopped) { _ in ready.signal() }
                        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                        while !stopped(), ContinuousClock.now < deadline,
                              ready.wait(timeout: .now() + 0.1) == .timedOut {}
                    }
                    if !stopped(), network.available(volumes) {
                        connected = true
                        return
                    }
                }
            }
        }
    }

    private struct Disconnected: Error {}

    // The preview binds the selection, original member identities and
    // retained copies. Never look for a different duplicate after consent.
    func clear(selected: Set<String>, volumes: TransferVolumes = TransferVolumes(), flag: StopFlag = StopFlag(),
               delays: [Int] = [1, 2, 4, 8, 16, 30], waiting: @escaping (Int) -> Void = { _ in },
               progress: (Int, Int) -> Void = { _,_ in }) throws -> Cleared {
        try requireLiveLibrary()
        let source = volume.path + "/DCIM"
        guard !cardID.hasPrefix("mount-") else { throw fault("无法确认卡的永久标识，保留原片") }
        try checkCard(source, cardID, volumes)
        let device = try volumeDevice(dir(source))
        let selection = rows.filter { selected.contains($0.id) && $0.status.canClear }
        let listing = TransferDirectoryChecks()
        var result = Cleared()
        var last = Date.distantPast
        var retry: Retry?
        var attempt = 0
        var availableUntil = ContinuousClock.now
        var remoteDevice: Int32?
        var pending = [Row]()
        var work = selection
        defer { retry?.cancelled.stop() }
        func reconnect() {
            guard let network, retry == nil, attempt < delays.count else { return }
            retry = Retry(network, volumes: volumes, flag: flag, delays: delays.dropFirst(attempt), waiting: waiting)
        }
        func checkShare() throws {
            if remoteDevice != nil, ContinuousClock.now < availableUntil { return }
            guard let network, network.available(volumes), let mounted = try? volumeDevice(dir(network.root))
            else { throw Disconnected() }
            remoteDevice = mounted
            availableUntil = ContinuousClock.now.advanced(by: .seconds(1))
        }
        func process(_ row: Row) throws {
            if row.status == .nas && retry != nil { pending.append(row); return }
            let shot = row.shot
            do {
                try autoreleasepool {
                    if row.status == .nas {
                        try checkShare()
                        guard let network, row.members.allSatisfy({ $0.copy.path.hasPrefix(network.root + "/") })
                        else { throw fault("副本不属于原共享") }
                    }
                    guard shot.validTransferGroup, !shot.isVideo,
                          shot.folder == source || shot.folder.hasPrefix(source + "/"),
                          safeParentPath(dir(shot.folder).standardizedFileURL.path) == safeParentPath(shot.folder),
                          row.members.count == shot.files.count, Set(row.members.map(\.name)) == Set(shot.files),
                          try volumeDevice(dir(shot.folder)) == device else { throw fault("卡或副本不可用") }
                    try checkMembers(in: dir(shot.folder), stem: shot.stem, expected: shot.files, source: true,
                                     listing: listing.listing(shot.folder))
                    if let copy = row.members.first?.copy {
                        let folder = copy.deletingLastPathComponent()
                        guard row.members.allSatisfy({ $0.copy.deletingLastPathComponent() == folder }),
                              row.status != .mac || volumes.mount(folder.path) == .local else {
                            throw fault("未确认 Mac 本机副本")
                        }
                        let marker = folder.appendingPathComponent(
                            TransferReceipt.name(copy.deletingPathExtension().lastPathComponent))
                        guard try TransferReceipt.read(marker)?.complete != false else { throw fault("副本尚未完成") }
                    }
                    var pinned = [(PinnedFile, PinnedFile, Member, FileStamp)]()
                    for member in row.members {
                        if flag.value { throw fault("已停止") }
                        let original = try PinnedFile(file(shot.path(member.name)))
                        let copy = try PinnedFile(member.copy)
                        // A reconnect can assign a new st_dev. Only rebind
                        // the same paired path and re-sample both files.
                        var retained = member.retained
                        if row.status == .nas && retained.device != remoteDevice {
                            retained = try FileStamp.read(copy.url)
                            guard retained.device == remoteDevice, retained.size == member.retained.size else {
                                throw fault("重连后的 NAS 副本不符")
                            }
                        }
                        guard member.stamp.device == device, !isRecyclePath(copy.url.path),
                              try volumes.outsideCard(device, copy.url),
                              try fileSample(original.url, stamp: member.stamp) == member.sample,
                              try fileSample(copy.url, stamp: retained) == member.sample
                        else { throw fault("文件已变化") }
                        pinned.append((original, copy, member, retained))
                    }
                    guard !flag.value else { throw fault("已停止") }
                    try checkCard(source, cardID, volumes)
                    try checkMembers(in: dir(shot.folder), stem: shot.stem, expected: shot.files, source: true,
                                     listing: listing.listing(shot.folder))
                    for (original, copy, member, retained) in pinned {
                        try original.check(member.stamp)
                        try copy.check(retained)
                    }
                    if row.status == .nas {
                        try checkShare()
                        guard pinned.allSatisfy({ $0.3.device == remoteDevice }) else { throw Disconnected() }
                    }
                    guard !flag.value else { throw fault("已停止") }
                    // No cancellation between members. Report a filesystem
                    // failure explicitly, since unlink cannot be rolled back.
                    var changed = false
                    do {
                        for (original, copy, member, retained) in pinned {
                            try copy.check(retained)
                            try original.remove(member.stamp)
                            changed = true
                        }
                    } catch {
                        if changed { throw RemovalInterrupted(file: shot.main) }
                        throw error
                    }
                    listing.changed(shot.folder)
                    result.removed += 1
                }
            } catch let error as RemovalInterrupted {
                throw fault("已清理 \(result.removed) 组 · \(error.file) 可能只清理了部分文件，请检查原卡")
            } catch {
                if flag.value { return }
                try checkCard(source, cardID, volumes)
                if row.status == .nas, let network,
                   error is Disconnected || !network.available(volumes) ||
                   (try? volumeDevice(dir(network.root))) != remoteDevice {
                    pending.append(row)
                    reconnect()
                    return
                }
                result.skipped += 1
                if result.issues.count < 5 { result.issues.append(shot.main + " · " + error.localizedDescription) }
            }
            if Date().timeIntervalSince(last) > 0.15 {
                last = Date()
                progress(result.removed + result.skipped, selection.count)
            }
        }
        while !flag.value {
            for row in work {
                if flag.value { break }
                try process(row)
            }
            guard !flag.value, !pending.isEmpty else { break }
            // All retries run concurrently with the remaining local work.
            // Only the pending NAS rows are eligible for a second pass.
            var reconnected = false
            while !flag.value, let probe = retry {
                if probe.done.wait(timeout: .now() + 0.1) == .timedOut { continue }
                retry = nil
                attempt += probe.attempts
                try checkCard(source, cardID, volumes)
                guard try volumeDevice(dir(source)) == device else { throw fault("存储卡已更换，请重新扫描") }
                if probe.connected {
                    reconnected = true
                    availableUntil = .now
                    break
                }
            }
            if flag.value { break }
            if !reconnected {
                result.skipped += pending.count
                result.issues.append("NAS 未重连，卡上保留 \(pending.count) 组")
                break
            }
            work = pending
            pending = []
        }
        return result
    }
}

#endif
