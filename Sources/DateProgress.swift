#if LUMA2
import Foundation

// Keep one membership per photo identity. A star edit and its undo only
// change the numerator, even when several copies of the photo are visible.
struct DateProgress {
    fileprivate private(set) var members = [String: Bool]()
    private(set) var rated = 0

    var label: String { "\(rated) / \(members.count)" }

    mutating func include(_ id: String, stars: Int) {
        guard members[id] == nil else { return }
        let hasStars = (1...5).contains(stars)
        members[id] = hasStars
        if hasStars { rated += 1 }
    }

    mutating func update(_ id: String, rated value: Bool) {
        guard let previous = members[id], previous != value else { return }
        members[id] = value
        rated += value ? 1 : -1
    }
}

extension UnifiedLibrary.Index {
    // Most dates have one NAS folder. Reuse their cached progress directly.
    // Sibling folders with the same calendar date can have separate shoots.
    func localProgress(at path: String, root: String, previous: PreviousCopies) -> DateProgress? {
        let name = ((path.isEmpty ? root : path) as NSString).lastPathComponent
        guard let day = SourceDate(name)?.cullingDay, let value = progress[day] else { return nil }
        guard let matches = previous.folderFilter(on: day, in: path, descendants: true) else { return value }
        var result = DateProgress()
        for (id, rated) in value.members where copies(id).contains(where: { $0.cullingDay == day && matches($0) }) {
            result.include(id, stars: rated ? 1 : 0)
        }
        return result
    }
}

extension SourceSelection {
    // A date may be a year folder's child and contain several nested shoots.
    // Its heading describes the whole day, not just the selected session.
    var datePath: String { Self.datePath(folder.relative) }

    static func datePath(_ path: String) -> String {
        var parts = [String]()
        for component in path.split(separator: "/") {
            parts.append(String(component))
            if SourceDate(String(component)) != nil { break }
        }
        return parts.joined(separator: "/")
    }
}

// This cache is independent of the photo selection. Never publish its
// directory listings to the browser, photo index, or transfer candidates.
final class FolderProgress {
    // Only accessed by the serial worker. Re-use one read of the local
    // index and recycling history across all requested rows.
    private final class Index {
        var days: [String: Snapshot]?
        var recycle: RecycledCopies?
        var editedFiles: Set<String>?
    }
    private var index = Index()
    private let queue = DispatchQueue(label: "luma.date-index", qos: .utility)
    private let inventory = DispatchQueue(label: "luma.date-folders", qos: .background)
    private var unavailable = Set<String>()
    private var missingIndex = Set<String>()
    private(set) var values = [String: DateProgress]()
    private var loading = [String: StopFlag]()
    private var edits = [String: Bool]()

    deinit { cancel() }

    func cancel() {
        for flag in loading.values { flag.stop() }
        loading.removeAll()
        edits.removeAll()
    }

    func keepVisible(_ paths: [String], selected: String?) {
        guard !loading.isEmpty else { return }
        for path in Array(loading.keys) where path != selected && !paths.contains(path) {
            loading.removeValue(forKey: path)?.stop()
        }
        if loading.isEmpty { edits.removeAll() }
    }

    func reset() {
        cancel()
        index = Index()
        unavailable.removeAll()
        missingIndex.removeAll()
        values.removeAll()
    }

    func refresh(_ path: String) {
        loading.removeValue(forKey: path)?.stop()
        unavailable.remove(path)
        // An unopened folder can have groups counted by path alone. Once
        // selected, rebuild from its actual versions so new edits reach
        // both the active session and its parent.
        values[path] = nil
    }

    func remember(_ value: DateProgress, for path: String) {
        loading.removeValue(forKey: path)?.stop()
        values[path] = value
    }

    func update(_ id: String, rated: Bool) {
        if !loading.isEmpty { edits[id] = rated }
        for path in Array(values.keys) { values[path]?.update(id, rated: rated) }
    }

    func read(_ path: String, root: String, directory: URL, current: SourceFolder?, ratings: RatingSnapshot,
              local copies: UnifiedLibrary.Index, pending: [String: [String]], allowSource: Bool, changed: @escaping () -> Void) {
        guard values[path] == nil, loading[path] == nil, !unavailable.contains(path),
              allowSource || !missingIndex.contains(path) else { return }
        let local = copies.localProgress(at: path, root: root, previous: ratings.corrections.previousCopies) ?? DateProgress()
        let flag = StopFlag(), index = index, inventory = inventory
        loading[path] = flag
        let publish: ([String: DateProgress]?) -> Void = { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.loading[path] === flag, !flag.value else { return }
                self.loading[path] = nil
                if let result {
                    // Scoring can continue while another session is enumerated.
                    for (key, var value) in result {
                        for (id, rated) in self.edits { value.update(id, rated: rated) }
                        self.values[key] = value
                    }
                } else if allowSource { self.unavailable.insert(path) }
                else { self.missingIndex.insert(path) }
                if self.loading.isEmpty { self.edits.removeAll() }
                changed()
            }
        }
        queue.async {
            guard !flag.value else { return }
            if index.recycle == nil { index.recycle = RecycledCopies(directory: directory) }
            guard let recycle = index.recycle else { return }
            let selected = current.map { SourceSelection.datePath($0.relative) == path } == true
            if !selected || !allowSource {
                if index.days == nil { index.days = SourceFolder.previousIndex(root: root, directory: directory) }
                if let rows = index.days?[path] {
                    publish(try? Self.previous(rows, path: path, root: root, local: local, ratings: ratings,
                                               recycle: recycle, flag: flag))
                    return
                }
            }
            guard allowSource else { publish(nil); return }
            if index.editedFiles == nil {
                index.editedFiles = Set(pending.values.flatMap { files in
                    files.dropFirst().map { BrowseDirectory.pinnedPath(files[0] + "/" + $0) }
                })
            }
            let edited = index.editedFiles ?? []
            // One slow SMB listing must not delay other rows already indexed locally.
            inventory.async {
                publish(try? Self.count(path, root: root, current: current, local: local, ratings: ratings,
                                        edited: edited, recycle: recycle, flag: flag))
            }
        }
    }

    private static func previous(_ rows: Snapshot, path: String, root: String, local: DateProgress, ratings: RatingSnapshot,
                                 recycle: RecycledCopies, flag: StopFlag) throws -> [String: DateProgress] {
        var value = local
        for row in rows {
            try flag.checkpoint()
            for shot in recycle.visible(assemble([row], root: root)) {
                try flag.checkpoint()
                let known = ratings.previousProgress(for: shot)
                value.include(known?.identity ?? shot.id, stars: known?.rated == true ? 1 : 0)
            }
        }
        return [path: value]
    }

    private static func count(_ path: String, root: String, current: SourceFolder?, local: DateProgress, ratings: RatingSnapshot,
                              edited: Set<String>, recycle: RecycledCopies, flag: StopFlag) throws -> [String: DateProgress] {
        var result = [String: DateProgress]()
        var pending = [(path, [String]())]
        while let (next, parents) = pending.popLast() {
            try flag.checkpoint()
            let folder: SourceFolder
            if let current, current.relative == next { folder = current }
            else {
                folder = try SourceFolder(root: root, relative: next, flag: flag, cached: ratings.cached) { shot in
                    edited.contains(BrowseDirectory.pinnedPath(shot.path(shot.main))) || ratings.cached[shot.id] != nil ||
                        ratings.previousProgress(for: shot) != nil
                }
            }
            let branch = parents + [next]
            result[next] = next == path ? local : DateProgress()
            for shot in recycle.visible(folder.photos) {
                try flag.checkpoint()
                let id = ratings.corrections.identity(shot), stars = ratings.rating(shot).stars
                for key in branch { result[key]?.include(id, stars: stars) }
            }
            // The root row denotes files at the root, never the entire share.
            if !next.isEmpty { pending += folder.folders.map { (next + "/" + $0, branch) } }
        }
        return result
    }
}

extension Browser {
    private func progressForDay(_ key: String) -> DateProgress? {
        if sharedCheckpoint?.complete == false { return nil }
        if showsSourceSidebar || onMac { return combined.local.progress[key] }
        if let source = loadedSource, source.folder.cullingDay == key {
            return folderProgress.values[source.datePath]
        }
        return combined.source.progress[key] ?? combined.local.progress[key]
    }

    var currentDateProgress: DateProgress? {
        if let day { return progressForDay(day) }
        guard let source = currentSource else { return nil }
        return folderProgress.values[source.datePath]
    }

    func dateProgress(for row: DateRow) -> DateProgress? {
        row.folder ? folderProgress.values[row.path] : progressForDay(row.path)
    }

    func requestDateProgress(_ visible: [String]) {
        guard showsSourceSidebar else { return }
        folderProgress.keepVisible(visible, selected: loadedSource?.datePath)
        let allowSource = online && scanning == nil && loadedSource?.firstScreen != true
        let current = allowSource ? loadedSource?.folder : nil
        let ratings = RatingSnapshot(db)
        for path in visible where folderProgress.values[path] == nil {
            folderProgress.read(path, root: root, directory: db.directory, current: current,
                                ratings: ratings, local: combined.local, pending: db.identities.pendingLocal,
                                allowSource: allowSource) { [weak self] in self?.needsDisplay = true }
        }
    }

    func updateDateRating(_ id: String, rated: Bool) {
        folderProgress.update(id, rated: rated)
        var dates = Set(combined.copies(id).map(\.cullingDay))
        if let loadedSource { dates.insert(loadedSource.folder.cullingDay) }
        for date in dates {
            combined.source.progress[date]?.update(id, rated: rated)
            combined.local.progress[date]?.update(id, rated: rated)
        }
    }

    func updateDateProgress(reusingLocal: Bool) {
        if !reusingLocal { folderProgress.reset() }
        guard let sourceFolder, sourceFolder.root == root else { return }
        sourceSidebar.includeLocal(Set(combined.local.progress.keys))
        guard let source = loadedSource, !source.firstScreen else { return }
        let path = source.datePath
        if path == source.folder.relative, source.page == nil, path.isEmpty || source.folder.folders.isEmpty {
            let date = source.folder.cullingDay
            let progress = combined.source.progress[date] ?? combined.local.localProgress(
                at: path, root: root, previous: db.identities.corrections.previousCopies) ?? DateProgress()
            folderProgress.remember(progress, for: path)
        } else {
            folderProgress.refresh(path)
            requestDateProgress([path])
        }
    }
}
#endif
