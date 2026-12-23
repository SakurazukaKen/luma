#if LUMA2
import Foundation

// Parse once when publishing an outline. Keep the complete relative path
// as the selection key even when several folders were shot on the same day.
struct SourceDate {
    let date: String
    let title: String
    var year: String { String(date.prefix(4)) }
    var heading: String { year + " 年 " + title }

    init?(_ name: String) {
        for length in [10, 8, 6] where name.count >= length {
            let prefix = String(name.prefix(length)).replacingOccurrences(of: "_", with: "-")
                .replacingOccurrences(of: ".", with: "-")
            guard let day = canonicalDate(prefix) else { continue }
            date = day
            let suffix = String(name.dropFirst(length)).trimmingCharacters(in: CharacterSet(charactersIn: " -_."))
            title = String(day.dropFirst(5).prefix(2)) + " 月 " + String(day.suffix(2)) + " 日"
                + (suffix.isEmpty ? "" : " · " + suffix)
            return
        }
        return nil
    }
}

extension SourceSelection {
    var heading: String {
        let path = folder.relative.split(separator: "/").map(String.init)
        guard let day = path.compactMap(SourceDate.init).first else { return path.last ?? "根目录" }
        return day.heading
    }
}

// Keep only names/counts for visited levels. The active page and the
// optional range picker can change independently of the source outline.
struct SourceSidebar {
    private var levels = [String: (folders: [String], count: Int)]()
    private(set) var sections = [String: [DateRow]]()
    private var localDates = Set<String>()

    mutating func record(_ folder: SourceFolder) {
        levels[folder.relative] = (folder.folders, folder.photos.count)
        rebuild()
    }

    mutating func includeLocal(_ dates: Set<String>) {
        guard dates != localDates else { return }
        localDates = dates
        rebuild()
    }

    private mutating func rebuild() {
        sections.removeAll(keepingCapacity: true)
        guard let root = levels[""] else { return }
        if root.count > 0 {
            sections["其他"] = [DateRow(path: "", title: "根目录", count: root.count, folder: true, datePath: "")]
        }
        var entries = root.folders.map { (name: $0, day: SourceDate($0), folder: true) }
        if !localDates.isEmpty {
            var additional = localDates
            for entry in entries { if let day = entry.day { additional.remove(day.cullingDay) } }
            for (path, level) in levels where !path.isEmpty {
                for child in level.folders {
                    if let day = SourceDate(child) { additional.remove(day.cullingDay) }
                }
            }
            entries += additional.map { (name: $0, day: SourceDate($0), folder: false) }
        }
        entries.sort { left, right in
            if left.day?.date == right.day?.date { return left.name > right.name }
            return (left.day?.date ?? "") > (right.day?.date ?? "")
        }
        for entry in entries {
            let name = entry.name
            let byYear = name.count == 4 && (1900...2199).contains(Int(name) ?? 0)
            let year = entry.day?.year ?? (byYear ? name : "其他")
            if entry.folder {
                append(name, day: entry.day, to: year, depth: 0, parent: nil)
            } else {
                sections[year, default: []].append(DateRow(path: name, title: entry.day?.title ?? name, count: nil))
            }
        }
    }

    private mutating func append(_ path: String, day: SourceDate?, to year: String, depth: Int, parent: String?) {
        let level = levels[path]
        let datePath = parent ?? (day == nil ? nil : path)
        let title = day?.title ?? (path as NSString).lastPathComponent
        sections[year, default: []].append(DateRow(path: path, title: title, count: level?.count, depth: depth,
                                                   folder: true, datePath: datePath))
        if let key = day?.cullingDay, level?.count == 0, localDates.contains(key) {
            // With only nested sessions, selecting the folder opens the first
            // session. The other local shots must still be reachable.
            sections[year, default: []].append(DateRow(path: key, title: "本机照片", count: nil, depth: depth + 1))
        }
        for child in level?.folders ?? [] {
            append(path + "/" + child, day: SourceDate(child), to: year, depth: depth + 1, parent: datePath)
        }
    }

    // Read only the requested branch. Many days consist of session folders
    // with no files at the day level. Stop at the first usable session.
    mutating func firstPhotos(root: String, path: String, flag: StopFlag, cached: [String: PhotoEvidence],
                              excluding: Set<String> = []) throws -> SourceFolder? {
        var pending = [path]
        while let next = pending.popLast() {
            try flag.checkpoint()
            if excluding.excludingFolder(root + "/" + next) != nil { continue }
            let listing = try SourceFolder(root: root, relative: next, flag: flag, cached: cached)
            record(listing)
            if !listing.photos.isEmpty { return listing }
            if next.isEmpty { break }
            for child in listing.folders.reversed() { pending.append(next + "/" + child) }
        }
        return nil
    }

    var dates: [String] {
        sections.keys.filter { $0 != "其他" }.sorted(by: >).flatMap { year in
            (sections[year] ?? []).filter { $0.folder && $0.depth == 0 }.map(\.path)
        }
    }

    // Follow only the saved branch, verifying each component against the
    // current parent. A last selection is never permission to follow links.
    mutating func restore(_ path: String, root: String, flag: StopFlag,
                          cached: [String: PhotoEvidence]) throws -> SourceFolder? {
        var parent = ""
        var listing: SourceFolder?
        for child in path.split(separator: "/").map(String.init) {
            guard levels[parent]?.folders.contains(child) == true else { return nil }
            parent = parent.isEmpty ? child : parent + "/" + child
            let next = try SourceFolder(root: root, relative: parent, flag: flag, cached: cached)
            record(next)
            listing = next
        }
        return listing
    }

    func contains(_ path: String) -> Bool {
        sections.values.contains { $0.contains { $0.folder && $0.path == path } }
    }
}

extension Browser {
    var showsSourceSidebar: Bool {
        !singlePhoto && !onMac && !unified && sourceFolder?.root == root
    }

    func openInitialDate(resume: String? = nil) {
        guard showsSourceSidebar, let listing = sourceFolder else { return }
        if let resume, sourceSidebar.contains(resume) {
            selectSourceFolder(resume, restoring: true)
            return
        }
        if let last = prefs.string(forKey: lastKey), last.hasPrefix(root + "/") {
            let path = String(last.dropFirst(root.count + 1))
            let folder = (path as NSString).deletingLastPathComponent
            if folder.isEmpty, listing.photos.contains(where: { $0.id == last }), exclusion(root) == nil {
                do { try openSourcePage(nil, in: listing, fresh: true, resume: last) }
                catch { toast(error.localizedDescription) }
                return
            }
            if let first = folder.split(separator: "/").first, listing.folders.contains(String(first)),
               exclusion(root + "/" + folder) == nil {
                selectSourceFolder(folder, resume: last)
                return
            }
        }
        openLatestDate()
    }

    private func openLatestDate() {
        guard let listing = sourceFolder else { return }
        let dates = sourceSidebar.dates
        if let date = dates.first(where: { exclusion(root + "/" + $0) == nil }) {
            selectSourceFolder(date, automatic: true)
        } else if !listing.photos.isEmpty, exclusion(root) == nil {
            do { try openSourcePage(nil, in: listing, fresh: true) }
            catch { toast(error.localizedDescription) }
        } else if let session = listing.folders.first(where: { exclusion(root + "/" + $0) == nil }) {
            selectSourceFolder(session, automatic: true)
        }
    }

    func sourceUnavailable(_ message: String) {
        loadedSource?.folder.order = nil
        online = false
        status = "目录已变化或离线"
        if !onMac { rebuild(current?.id, at: index, preserveView: semanticQuery != nil || peopleFilter != nil) }
        toast(message)
    }

    func selectSourceFolder(_ path: String, preserving: Bool = false, resume: String? = nil, automatic: Bool = false, restoring: Bool = false) {
        guard showsSourceSidebar, resume != nil || sourceSidebar.contains(path), copying == nil, sharedSync == nil else { return }
        if !automatic && !restoring && !preserving && resume == nil { selectingPhotos() }
        scanning?.stop()
        cancelWarm()
        let flag = StopFlag(), base = root, cached = db.identities.cached
        let directory = db.directory, jobs = sourceReceiptJobs, depth = pipe.preload
        let excluded = automatic ? effectiveExclusions : []
        scanning = flag
        notice = ""
        job = "正在打开 · " + (path.isEmpty ? sourceTitle : path)
        needsDisplay = true
        // The Mac index already checked these copies. Publish only the
        // exact shoot linked by its receipts, never infer a NAS listing.
        if !preserving, !automatic, resume == nil, locationFilter == .all || locationFilter == .onMac,
           let date = path.split(separator: "/").lazy.compactMap({ SourceDate(String($0)) }).first,
           let local = macDays[date.cullingDay] {
            let previous = db.identities.corrections.previousCopies
            let first = Array(local.lazy.filter { previous.inSourceFolder($0, path) }.prefix(max(2, depth + 1)))
            if !first.isEmpty {
                let preview = SourceFolder(root: base, relative: path, first: first)
                showSource(SourceSelection(folder: preview, page: nil, firstScreen: true, localPreview: true),
                           visible: [], receipts: [:], preserving: false)
                pipe.update(list, index, direction, [], false, grid)
            }
        }
        if preserving {
            readSourceFolder(path, flag: flag, preserving: true, resume: resume, automatic: automatic)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            lazy var recycle = RecycledCopies(directory: directory)
            lazy var receipts = photoReceipts(jobs)
            var sentFirst = false
            func publish(_ folder: SourceFolder?, complete: Bool) {
                guard !flag.value else { return }
                var preview = folder.flatMap {
                    excluded.excludingFolder(base + "/" + $0.relative) == nil ? $0 : nil
                }
                let visible = preview.map { recycle.visible($0.photos) } ?? []
                if let order = preview?.order { preview?.order?.names = recycle.visible(order.names) }
                let namesOnly = preview?.photos.isEmpty == true && preview?.order?.names.isEmpty == false
                let continuing = sentFirst
                let records = visible.isEmpty ? [:] : receipts
                if namesOnly || !visible.isEmpty { sentFirst = true }
                let display = { [self, folder = preview] in
                    guard scanning === flag, !flag.value, showsSourceSidebar, root == base else { return }
                    guard let folder, namesOnly || !visible.isEmpty else {
                        if complete {
                            if continuing { discardPendingSourceNames() }
                            readSourceFolder(path, flag: flag, preserving: false, resume: resume, automatic: automatic)
                        }
                        return
                    }
                    let checked = Set(visible.map(\.id))
                    let selected = continuing ? library.filter { !checked.contains($0.id) } : []
                    let local = currentSource?.localPreview == true && currentSource?.folder.relative == folder.relative
                    showSource(SourceSelection(folder: folder, page: nil, firstScreen: true),
                               visible: visible + selected, receipts: records, preserving: continuing || local, resume: resume)
                    if complete {
                        pipe.afterInitialPreview(flag) { [weak self] in
                            self?.readSourceFolder(path, flag: flag, preserving: false, resume: resume, automatic: automatic)
                        }
                        // The next paint will reconcile the completed first screen.
                        // Sending an empty grid here cancels its in-flight JPEG reads.
                        if grid && continuing && window != nil && !media.isEmpty { return }
                    }
                    pipe.update(list, index, direction, [], zoom, grid)
                }
                // Start the local path lookup before making the first SMB call.
                if namesOnly { DispatchQueue.main.sync(execute: display) }
                else { DispatchQueue.main.async(execute: display) }
            }
            // The cold directory read can temporarily stall further stats
            // on SMB. Check one extra window of names ahead of decoding.
            let hint = SourceFolder.firstScreen(root: base, requested: path, directory: directory,
                                                limit: max(2, depth * 2 + 1), cached: cached, flag: flag,
                                                resume: resume, preceding: depth, previewNames: true) {
                publish($0, complete: false)
            }
            publish(hint, complete: true)
        }
    }

    private func readSourceFolder(_ path: String, flag: StopFlag, preserving: Bool, resume: String?, automatic: Bool) {
        guard scanning === flag, !flag.value, showsSourceSidebar else { return }
        let base = root, outline = sourceSidebar, cached = db.identities.cached, directory = db.directory
        let excluded = effectiveExclusions
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var updated = outline
            let result = Result {
                if resume != nil { return try updated.restore(path, root: base, flag: flag, cached: cached) }
                if automatic {
                    for date in [path] + outline.dates.filter({ $0 != path }) {
                        try flag.checkpoint()
                        if let found = try? updated.firstPhotos(root: base, path: date, flag: flag, cached: cached,
                                                               excluding: excluded) { return found }
                    }
                    return nil
                }
                return try updated.firstPhotos(root: base, path: path, flag: flag, cached: cached)
            }
            if !flag.value, let listing = try? result.get() {
                let requested = automatic ? String(listing.relative.split(separator: "/").first ?? "") : path
                listing.saveHint(directory: directory, requested: requested)
            }
            let sidebar = updated
            DispatchQueue.main.async { [self] in
                guard scanning === flag, !flag.value else { return }
                scanning = nil
                job = ""
                guard showsSourceSidebar, root == base else { return }
                sourceSidebar = sidebar
                if let resume, (try? result.get()?.photos.contains { $0.id == resume }) != true {
                    openLatestDate()
                    return
                }
                do {
                    guard let listing = try result.get() else {
                        discardPendingSourceNames()
                        if preserving { sourceUnavailable("此文件夹已没有可浏览的照片") }
                        else { toast("此文件夹没有可浏览的照片") }
                        return
                    }
                    let page = preserving ? currentSource?.page.map { min($0, listing.pages.count - 1) } : nil
                    let continuing = currentSource?.firstScreen == true && currentSource?.folder.relative == listing.relative
                    try openSourcePage(page, in: listing, fresh: true, preserving: preserving || continuing, resume: resume)
                } catch { sourceUnavailable(error.localizedDescription) }
            }
        }
    }
}
#endif
