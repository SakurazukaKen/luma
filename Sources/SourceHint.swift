#if LUMA2
import Foundation

// A name index can tell us which few files to ask the mounted volume about.
// It cannot grant access, establish identity, or prove directory membership.
private struct SourceHint {
    let relative: String
    let names: [String]
    let written: timespec

    static func valid(_ path: String) -> Bool {
        !path.utf8.contains(0) && !isRecyclePath(path) &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && !$0.hasPrefix(".")
            }
    }

    static func url(_ directory: URL, root: String, requested: String) -> URL {
        directory.appendingPathComponent("SourceHints", isDirectory: true)
            .appendingPathComponent(hashName(root + "\0" + requested) + ".json", isDirectory: false)
    }

    static func legacyURL(_ directory: URL, root: String) -> URL {
        directory.deletingLastPathComponent().appendingPathComponent("Luma", isDirectory: true)
            .appendingPathComponent(indexURL(root).lastPathComponent, isDirectory: false)
    }

    static func snapshot(_ url: URL) -> (Snapshot, timespec)? {
        let fd = open(BrowseDirectory.pinnedPath(url.path), O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_size < 64 * 1024 * 1024, let data = try? handle.read(upToCount: Int(info.st_size)),
              let rows = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
        return (rows, info.st_mtimespec)
    }

    static func validNames(_ row: [String]) -> Bool {
        row.count > 1 && row.dropFirst().allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("/") && !$0.utf8.contains(0)
        }
    }

    static func read(_ url: URL, requested: String) -> Self? {
        guard let (rows, written) = snapshot(url) else { return nil }
        for row in rows {
            guard let relative = row.first, relative == requested || relative.hasPrefix(requested + "/"),
                  valid(relative), validNames(row) else { continue }
            return Self(relative: relative, names: Array(row.dropFirst()), written: written)
        }
        return nil
    }
}

// A cached name can be navigated, but it cannot identify a photo. A jump
// outside the preload window uses exactly the same checks as the first shot.
struct SourceOrder {
    var names: [Shot]
    let written: timespec
    var unavailable = Set<String>()

    func contains(_ stamp: timespec) -> Bool {
        stamp.tv_sec < written.tv_sec || (stamp.tv_sec == written.tv_sec && stamp.tv_nsec <= written.tv_nsec)
    }

    func checked(_ shot: Shot, cached: PhotoEvidence?, directory: Int32? = nil) -> Shot? {
        let fd = directory ?? open(BrowseDirectory.pinnedPath(shot.folder), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        defer { if directory == nil { close(fd) } }
        var info = stat()
        if directory == nil {
            guard fstat(fd, &info) == 0, contains(info.st_mtimespec) else { return nil }
        }
        let marker = TransferReceipt.name(shot.stem)
        guard fstatat(fd, marker, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT else { return nil }
        // Opening an SMB member can change ctime without any change to
        // membership or contents. Keep that live ctime in the version, but
        // only use mtime to reject a newer file than the name snapshot.
        var members = [String: BrowseVersion.Member]()
        for name in shot.files {
            guard members[name] == nil, validMember(name, stem: shot.stem),
                  fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  contains(info.st_mtimespec), let member = BrowseVersion.Member(info) else { return nil }
            members[name] = member
        }
        let current = shot.browsed(cached) { members[$0] }
        return current.browseVersion != nil ? current : nil
    }
}

extension SourceFolder {
    init(root: String, relative: String, first: [Shot], order: SourceOrder? = nil) {
        self.root = root
        self.relative = relative
        self.folders = []
        self.photos = first
        self.order = order
    }

    // The other edition's full index is only a last-known count. Our own
    // hints may cover only one session and must never supply a denominator.
    static func previousIndex(root: String, directory: URL) -> [String: Snapshot] {
        guard let (rows, _) = SourceHint.snapshot(SourceHint.legacyURL(directory, root: root)) else { return [:] }
        var days = [String: Snapshot]()
        for row in rows {
            guard let relative = row.first, (relative.isEmpty || SourceHint.valid(relative)),
                  SourceHint.validNames(row) else { continue }
            days[SourceSelection.datePath(relative), default: []].append(row)
        }
        return days
    }

    func saveHint(directory: URL, requested: String) {
        guard !photos.isEmpty, SourceHint.valid(requested) else { return }
        // Resume can land well past the first page. Keep the names of this
        // level, but only probe the requested window on the source volume.
        let row = [relative] + photos.flatMap(\.files)
        guard let data = try? JSONEncoder().encode([row]) else { return }
        for key in Set([requested, relative]) {
            let url = SourceHint.url(directory, root: root, requested: key)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    static func firstScreen(root: String, requested: String, directory: URL, limit: Int,
                            cached: [String: PhotoEvidence], flag: StopFlag, resume: String? = nil,
                            preceding: Int = 0, previewNames: Bool = false, onPreview: ((Self) -> Void)? = nil) -> Self? {
        guard !flag.value, limit > 0, SourceHint.valid(requested), !isRecyclePath(root) else { return nil }
        let legacy = SourceHint.legacyURL(directory, root: root)
        let own = SourceHint.url(directory, root: root, requested: requested)
        guard let hint = SourceHint.read(own, requested: requested) ?? SourceHint.read(legacy, requested: requested),
              !flag.value else { return nil }
        var names = assemble([[hint.relative] + hint.names], root: root)
        names = BrowseOrder.preview(names, cached: cached)
        let day = Self.sourceDay(root: root, relative: hint.relative)
        for index in names.indices {
            if let day { names[index].date = day }
            names[index].unidentified = true
        }
        guard !names.isEmpty, !flag.value, Set(hint.names).count == hint.names.count else { return nil }
        var order = SourceOrder(names: names, written: hint.written)
        let start = resume.flatMap { id in names.firstIndex { $0.id == id } }
        if resume != nil && start == nil { return nil }
        // Even opening the directory can block on SMB. Publish only the
        // local navigation order, with no current versions or permissions.
        if previewNames {
            onPreview?(Self(root: root, relative: hint.relative, first: [], order: order))
            guard !flag.value else { return nil }
        }
        let path = root + "/" + hint.relative
        let fd = open(BrowseDirectory.pinnedPath(path), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, order.contains(info.st_mtimespec) else { return nil }
        var photos = [Shot]()
        var window = Array(names.dropFirst(start ?? 0).prefix(limit))
        if let start, preceding > 0 {
            window += names.prefix(start).suffix(preceding).reversed()
        }
        for shot in window {
            guard !flag.value else { return nil }
            // A pending transfer or changed group cannot stand in for a
            // requested photo, but it must not block unrelated neighbours.
            guard let current = order.checked(shot, cached: cached[shot.id], directory: fd) else {
                if shot.id == resume { return nil }
                order.unavailable.insert(shot.id)
                continue
            }
            photos.append(current)
            if (photos.count == 1 || photos.count == 3), window.count > photos.count {
                onPreview?(Self(root: root, relative: hint.relative, first: photos, order: order))
            }
        }
        guard !photos.isEmpty else { return nil }
        return Self(root: root, relative: hint.relative, first: photos, order: order)
    }
}
#endif
