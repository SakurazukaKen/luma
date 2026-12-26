#if LUMA2
import Foundation

// Foreground reads never wait for the disk sweep. Serialize the warmer
// and preview writers so both consume the same remaining byte budget.
enum PreviewBudget {
    static let covers = cacheBase.appendingPathComponent("PeopleCovers", isDirectory: true)
    private static let lock = NSLock()
    private static var bytes: Int64?

    static func used(_ url: URL) {
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    static func refresh() {
        DispatchQueue.global(qos: .utility).async { _ = canStore() }
    }

    static func canStore() -> Bool {
        lock.withLock { reserve(0) }
    }

    static func write(_ data: Data, to url: URL) throws {
        try lock.withLock {
            let size = Int64(data.count)
            guard reserve(size) else { throw fault("大预览缓存已暂停，请检查空间和缓存上限") }
            try data.write(to: url, options: .atomic)
            bytes? += size
        }
    }

    // The first half of a cover key identifies its exact source frame.
    // Clear only matching crops when an original becomes ineligible.
    static func removeCovers(frames: Set<String>? = nil) throws {
        guard frames?.isEmpty != true, fm.fileExists(atPath: covers.path) else { return }
        let prefixes = frames.map { Set($0.map(hashName)) }
        try lock.withLock {
            for url in try fm.contentsOfDirectory(at: covers, includingPropertiesForKeys: nil) where url.pathExtension == "jpg" {
                let key = url.deletingPathExtension().lastPathComponent
                guard key.utf8.count == 64, key.allSatisfy(\.isHexDigit),
                      prefixes?.contains(String(key.prefix(32))) != false else { continue }
                if unlink(url.path) != 0 && errno != ENOENT { throw fault("无法清除人物封面缓存") }
                bytes = nil
            }
        }
    }

    private static func available() -> Int64? {
        let free = try? cacheBase.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        return free.map(Int64.init)
    }

    private static func reserve(_ size: Int64) -> Bool {
        let settings = LibrarySettings()
        let limit = Int64(settings.previewGB * 1_000_000_000)
        let reserve = Int64(settings.minimumFreeGB) * 1_000_000_000
        guard size == 0 || limit > 0, let free = available() else { return false }
        if let bytes, bytes + size <= limit, free >= reserve + size { return limit > 0 }
        guard let entries = try? fm.contentsOfDirectory(at: cacheBase, includingPropertiesForKeys: nil) else { return false }
        let portraits = (try? fm.contentsOfDirectory(at: covers, includingPropertiesForKeys: nil)) ?? []
        var candidates = [(path: String, size: Int64, used: timespec)]()
        var total: Int64 = 0
        for (files, length) in [(entries, 32), (portraits, 64)] {
            for url in files where ["jpg", "camera"].contains(url.pathExtension) {
                let key = url.deletingPathExtension().lastPathComponent
                guard key.utf8.count == length, key.allSatisfy(\.isHexDigit) else { continue }
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { continue }
                total += info.st_size
                candidates.append((url.path, info.st_size, info.st_mtimespec))
            }
        }
        // Leave a little headroom so a full cache doesn't require a
        // directory scan and sort on every subsequent write.
        let target = total + size > limit ? max(0, limit - max(size, limit / 20)) : limit
        let required = max(total - target, reserve + size - free)
        if required > 0 {
            var freed: Int64 = 0
            candidates.sort {
                ($0.used.tv_sec, $0.used.tv_nsec) < ($1.used.tv_sec, $1.used.tv_nsec)
            }
            for item in candidates {
                if unlink(item.path) == 0 { freed += item.size }
                if freed >= required { break }
            }
            total -= freed
        }
        bytes = total
        return limit > 0 && total + size <= limit && (available() ?? 0) >= reserve + size
    }
}
#endif
