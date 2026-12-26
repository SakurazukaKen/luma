#if LUMA2
import AppKit
import UniformTypeIdentifiers

// The original pick request doubles as the receipt-to-master mapping. Keep
// it after acknowledgment: the master may no longer exist at restore time.
struct BinCatalog {
    let catalog: URL
    let directory: URL
    let bridge: URL
    static let queue = DispatchQueue(label: "Luma2.recycle.catalog", qos: .utility)
    static var selected: URL? {
        if let path = prefs.string(forKey: "recycleCatalog"), path.hasPrefix("/"), ext(path) == "lrcat" {
            return file(path)
        }
        return Lightroom.selectedCatalog()
    }

    struct Master: Hashable {
        let entry: UUID
        let image: Int64
        let rating: Int
        let size: Int64
        let modified: Int
        let path: String

        var key: String { entry.uuidString + ":" + path }
        var line: String { "\(entry)\t\(image)\t\(rating)\t\(size)\t\(modified)\t\(path)" }

        static func parse(_ line: Substring) -> Self? {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 6, let id = UUID(uuidString: String(parts[0])), let image = Int64(parts[1]), image > 0,
                  let rating = Int(parts[2]), (0...5).contains(rating), let size = Int64(parts[3]), size > 0,
                  let modified = Int(parts[4]), parts[5].hasPrefix("/") else { return nil }
            return Master(entry: id, image: image, rating: rating, size: size, modified: modified, path: String(parts[5]))
        }
    }

    struct Batch {
        let url: URL
        let rows: [Master]
        var returning: Bool { url.pathExtension == "binrestore" }
        var reply: URL { url.appendingPathExtension("reply") }
    }

    private func batches() throws -> [Batch] {
        guard fm.fileExists(atPath: bridge.path) else { return [] }
        return try fm.contentsOfDirectory(at: bridge, includingPropertiesForKeys: nil).compactMap { url -> Batch? in
            guard ["binpick", "binrestore"].contains(url.pathExtension) else { return nil }
            let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
            guard lines.first == Substring(catalog.path) else { return nil }
            let rows = lines.dropFirst().compactMap(Master.parse)
            guard !rows.isEmpty, rows.count + 1 == lines.count else { throw fault("LrC 回收同步记录不完整") }
            return Batch(url: url, rows: rows)
        }
    }

    private func publish(_ rows: [Master], returning: Bool) throws -> Batch? {
        guard !rows.isEmpty else { return nil }
        try requireLiveLibrary()
        let invalid = CharacterSet(charactersIn: "\t\n\r")
        guard catalog.path.rangeOfCharacter(from: invalid) == nil,
              rows.allSatisfy({ $0.path.rangeOfCharacter(from: invalid) == nil }) else {
            throw fault("LrC 不支持路径中的换行或制表符")
        }
        try fm.createDirectory(at: bridge, withIntermediateDirectories: true)
        let url = bridge.appendingPathComponent(UUID().uuidString + (returning ? ".binrestore" : ".binpick"))
        let content = ([catalog.path] + rows.map(\.line)).joined(separator: "\n") + "\n"
        try Data(content.utf8).write(to: url, options: .atomic)
        return Batch(url: url, rows: rows)
    }

    // One read-only catalog scan per batch. No original reads, NAS lookup
    // or implicit import of files which were never in this catalog.
    func pick(_ entries: [BinEntry]) throws -> Batch? {
        guard !entries.isEmpty else { return nil }
        let groups = try LocalIndex.catalogInfo(catalog)
        var known = [String: Int64]()
        for job in try batches() where !job.returning {
            for item in job.rows { known[item.key] = item.image }
        }
        var rows = [Master](), seen = Set<Int64>()
        for entry in entries where entry.pathBatch == nil {
            guard (try? entry.requireManifest(in: directory)) != nil else { continue }
            for member in entry.previewMembers {
                let url = member.original, name = url.lastPathComponent
                let key = url.deletingLastPathComponent().path + "/" + url.deletingPathExtension().lastPathComponent.lowercased()
                guard let matches = groups[key]?.originals.filter({ $0.name == name }), matches.count == 1,
                      let master = matches.first, master.id > 0, !seen.contains(master.id),
                      known[entry.id.uuidString + ":" + url.path].map({ $0 == master.id }) ?? true,
                      (try? PinnedFile(member.location(entry.id)).check(member.stamp)) != nil else { continue }
                var info = stat()
                guard lstat(url.path, &info) != 0, errno == ENOENT else { continue }
                seen.insert(master.id)
                rows.append(Master(entry: entry.id, image: master.id, rating: master.rating,
                                   size: member.stamp.size, modified: member.stamp.seconds, path: url.path))
            }
        }
        return try publish(rows, returning: false)
    }

    // A restoration is committed only after the whole group has been verified.
    // Reconcile on restart too, including a crash before the bridge write.
    func reconcile(retry: Bool = false) throws -> [Batch] {
        var jobs = try batches()
        guard !jobs.isEmpty else { return [] }
        let restored = directory.appendingPathComponent("Restored")
        let ids = Set(((try? fm.contentsOfDirectory(atPath: restored.path)) ?? []).filter { $0.hasSuffix(".json") })
        var issued = Set(jobs.filter(\.returning).flatMap(\.rows).map(\.key))
        var pending = [Master]()
        for job in jobs where !job.returning {
            for row in job.rows where ids.contains(row.entry.uuidString + ".json") && !issued.contains(row.key) {
                let path = restored.appendingPathComponent(row.entry.uuidString + ".json")
                let record = try JSONDecoder().decode(BinEntry.self, from: Data(contentsOf: path))
                guard record.id == row.entry, record.pathBatch == nil,
                      let member = record.members.first(where: { $0.original.path == row.path }),
                      member.stamp.size == row.size, member.stamp.seconds == row.modified,
                      (try? PinnedFile(member.original).check(member.stamp)) != nil else { continue }
                issued.insert(row.key)
                pending.append(row)
            }
        }
        if let job = try publish(pending, returning: true) { jobs.append(job) }
        if retry {
            for job in jobs where job.returning {
                guard let reply = try? String(contentsOf: job.reply, encoding: .utf8), reply.hasPrefix("ERROR") else { continue }
                try fm.removeItem(at: job.reply)
            }
        }
        return jobs
    }
}

extension Manager {
    func chooseBinCatalog() {
        let picker = NSOpenPanel()
        picker.title = "指定回收和恢复同步的 Lightroom Classic 目录"
        picker.message = "只同步该目录里已登记的照片。回收后由你在 LrC 确认移除，恢复时自动重新导入。不更改评分同步设置。"
        picker.allowedContentTypes = [UTType(filenameExtension: "lrcat") ?? .data]
        picker.directoryURL = BinCatalog.selected?.deletingLastPathComponent()
        picker.prompt = "指定目录"
        guard picker.runModal() == .OK, let url = picker.url, ext(url.path) == "lrcat" else { return }
        prefs.set(url.path, forKey: "recycleCatalog")
        binCatalogStatus = "已指定 " + url.lastPathComponent + " · 可选择已回收的照片补同步"
        syncBin()
    }

    func syncBin(_ entries: [BinEntry] = [], retry: Bool = false) {
        guard let catalog = BinCatalog.selected else { return }
        let base = browser.db.directory
        let sync = BinCatalog(catalog: catalog, directory: base.appendingPathComponent("Recycle"),
                              bridge: base.appendingPathComponent("Bridge"))
        let request = UUID()
        binRequest = request
        binChecking = true
        BinCatalog.queue.async { [weak self] in
            let result = Result { () -> (BinCatalog.Batch?, [BinCatalog.Batch]) in
                let pick = try sync.pick(entries)
                let jobs = try sync.reconcile(retry: retry)
                let monitored = jobs.filter { job in
                    if pick?.url == job.url || !fm.fileExists(atPath: job.reply.path) { return true }
                    return job.returning && (try? String(contentsOf: job.reply, encoding: .utf8))?.hasPrefix("ERROR") == true
                }
                return (pick, monitored)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.binRequest == request else { return }
                self.binChecking = false
                guard BinCatalog.selected == catalog else { return }
                switch result {
                case .failure(let error): self.binCatalogStatus = "LrC 待重试 · " + error.localizedDescription
                case .success(let (pick, monitored)):
                    if !entries.isEmpty && pick == nil {
                        self.binCatalogStatus = "所选范围没有匹配的 LrC 主照片"
                    }
                    if !monitored.isEmpty { self.pollBin(monitored, request, catalog) }
                }
            }
        }
    }

    private func pollBin(_ jobs: [BinCatalog.Batch], _ request: UUID, _ catalog: URL) {
        guard binRequest == request, BinCatalog.selected == catalog else { return }
        var picking = 0, restoring = 0, reports = [String]()
        for job in jobs {
            if let reply = try? String(contentsOf: job.reply, encoding: .utf8) {
                reports.append(String(reply.drop(while: { $0 != "\t" }).dropFirst()))
            } else if job.returning { restoring += job.rows.count }
            else { picking += job.rows.count }
        }
        if picking + restoring == 0 {
            var seen = Set<String>()
            binCatalogStatus = reports.filter { seen.insert($0).inserted }.joined(separator: " · ")
            return
        }
        binCatalogStatus = "等待 LrC 打开指定目录 · 待选中 \(picking) 张 · 待恢复 \(restoring) 张"
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.pollBin(jobs, request, catalog) }
    }
}
#endif
