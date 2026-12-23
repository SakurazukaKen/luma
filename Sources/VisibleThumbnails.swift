#if LUMA2
import AppKit

// A visible name may get a live version for a thumbnail. It stays out of the
// selection, rating and transfer scopes until the regular source checks run.
final class VisibleThumbnails {
    private let queue = DispatchQueue(label: "luma.visible.names", qos: .userInitiated)
    private var waiting = Set<String>()
    private var start: DispatchWorkItem?
    private var reads = [String: StopFlag]()
    private var versions = [String: Shot]()

    func cancel() {
        start?.cancel()
        start = nil
        waiting.removeAll()
        for read in reads.values { read.stop() }
        reads.removeAll()
        versions.removeAll()
    }

    func version(_ name: Shot) -> Shot {
        name.unidentified == true ? versions[name.id] ?? name : name
    }

    func update(_ view: Browser, visible: [Int]) -> [Int: Shot] {
        guard let flag = view.scanning, !flag.value, let source = view.currentSource, source.firstScreen,
              let order = source.folder.order, !visible.isEmpty else {
            if !reads.isEmpty || start != nil { cancel() }
            return [:]
        }
        var tiles = [Int: Shot]()
        var missing = [Shot]()
        var wanted = Set<String>()
        for i in visible where view.list[i].unidentified == true {
            let name = view.list[i]
            if let shot = versions[name.id] {
                tiles[i] = shot
            } else {
                // Selection has its own high-priority check. A local path hit
                // needs no remote check at all just to draw a thumbnail.
                guard i != view.index, !name.usesPathPreview || view.pipe.needsThumbnailVersion(name) else { continue }
                if reads[name.id] == nil { missing.append(name) }
            }
            wanted.insert(name.id)
        }
        for (id, read) in reads where !wanted.contains(id) {
            read.stop()
            reads[id] = nil
            versions[id] = nil
        }
        let ids = Set(missing.map(\.id))
        guard waiting != ids else { return tiles }
        start?.cancel()
        start = nil
        waiting = ids
        guard !missing.isEmpty else { return tiles }
        // Coalesce trackpad motion and neighbouring disk misses.
        let next = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, view.scanning === flag, !flag.value else { return }
            waiting.removeAll()
            start = nil
            let pending = missing.filter { view.pipe.thumbnail($0) == nil && view.current?.id != $0.id }
            check(pending, in: order, view: view, flag: flag)
        }
        start = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035, execute: next)
        return tiles
    }

    private func check(_ names: [Shot], in order: SourceOrder, view: Browser, flag: StopFlag) {
        guard let folder = names.first?.folder else { return }
        let requests = Dictionary(uniqueKeysWithValues: names.map { name in
            let stop = StopFlag()
            reads[name.id] = stop
            return (name.id, (stop: stop, cached: view.db.identities.cached[name.id]))
        })
        queue.async { [weak self, weak view] in
            guard !flag.value else { return }
            let batch = order.names.filter { $0.folder == folder && requests[$0.id]?.stop.value == false }
            guard !batch.isEmpty else { return }
            // Pin and validate the directory once, as for the first screen.
            let fd = open(BrowseDirectory.pinnedPath(folder), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, order.contains(info.st_mtimespec) else { return }
            let lanes = min(4, batch.count)
            DispatchQueue.concurrentPerform(iterations: lanes) { lane in
                for i in stride(from: lane, to: batch.count, by: lanes) {
                    let name = batch[i]
                    guard !flag.value else { return }
                    guard let (stop, cached) = requests[name.id], !stop.value,
                          let shot = order.checked(name, cached: cached, directory: fd) else { continue }
                    DispatchQueue.main.async { [weak self, weak view] in
                        guard let self, let view, view.scanning === flag, !flag.value, !stop.value else { return }
                        versions[name.id] = shot
                        view.needsDisplay = true
                    }
                }
            }
        }
    }
}

extension Browser {
    func visibleThumbnail(_ shot: Shot) -> NSImage? {
        pipe.thumbnail(visibleThumbnails.version(shot))
    }
}
#endif
