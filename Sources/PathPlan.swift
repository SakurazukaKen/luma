#if LUMA2
import SwiftUI

enum PathScope: Hashable {
    case nas, mac, folder(URL), all
}

// The scan can begin below an archive root. Never append a second year
// hierarchy under a selected day, or route an old import back to Pictures.
private struct PathRoots {
    let local: Set<String>
    let nas: String?
    let target: String
    let catalog: [String: CatalogGroup]
    let cached: [String: PhotoEvidence]

    init(_ browser: Browser) {
        let source = browser.singlePhoto || browser.root.isEmpty ? nil : browser.root
        nas = browser.hasNAS ? source : nil
        target = browser.target.path
        catalog = browser.mac.catalogData
        cached = browser.db.identities.cached
        var mac = Set(LibrarySettings().folders + retiredTargets + [target])
        if let source, nas == nil { mac.insert(source) }
        if let nas { mac.remove(nas) }
        local = mac
    }

    func read(_ scope: PathScope, options: VideoArchive, request: StopFlag) throws -> [PathSuggestion] {
        let remote = Set([nas].compactMap { $0 })
        let managed = local.union(remote)
        let roots: Set<String>
        switch scope {
        case .nas:
            guard !remote.isEmpty else { throw fault("请选择并连接 NAS 图库") }
            roots = remote
        case .mac: roots = local
        case .all: roots = managed
        case .folder(let url): roots = [url.path]
        }
        var items = [PathSuggestion]()
        for root in roots.sorted() {
            try request.checkpoint()
            guard root.hasPrefix("/"), root != "/", !isRecyclePath(root) else { throw fault("无法安全扫描 · " + root) }
            if (retiredTargets.contains(root) || root == target), !fm.fileExists(atPath: root), scope != .folder(dir(root)) { continue }
            let owner = managed.filter { root == $0 || root.hasPrefix($0 + "/") }.max { $0.count < $1.count } ?? root
            let archive = retiredTargets.contains(owner) ? target : owner
            let rows = try scan(root, videos: true, excluding: managed.subtracting([root]), pinned: true, progress: { _ in }, cancelled: { request.value })
            let videos = options.groups(rows, root: root)
            let photos = assemble(rows, root: root).map { shot -> BatchInput in
                var photo = shot
                if let evidence = cached[shot.id], let name = shot.photoName,
                   let stamp = try? FileStamp.read(file(shot.path(name))), evidence.stamp == stamp {
                    photo.evidence = evidence
                }
                return BatchInput(photo: photo, rating: 0, catalogDate: catalog[shot.id]?.main(shot)?.date)
            }
            for group in photos + videos.items {
                try request.checkpoint()
                items.append(PathSuggestion(group, archive: archive, options: options, request: request))
            }
            items += videos.review.map { PathSuggestion(unassigned: file($0)) }
        }
        var conflicts = PathConflicts(request)
        try conflicts.resolve(&items)
        return items
    }
}

struct PathSuggestion: Identifiable {
    enum Category: String, CaseIterable {
        case standard = "已规范", date = "日期不符", layout = "层级异常", missing = "缺少时间"
        case duplicate = "重复副本", conflict = "文件冲突"
        case scattered = "散放视频", ambiguous = "伴随文件归属不明"
    }
    var group: BatchInput?
    var id: String { files[0].path }
    let files: [URL]
    let destination: URL?
    var category: Category
    var safe: Bool { [.layout, .date, .scattered].contains(category) }
    var targets: [URL] {
        guard let destination, let group else { return [] }
        return group.photo.files.map { destination.appendingPathComponent(group.destinationName($0), isDirectory: false) }
    }

    init(unassigned: URL) {
        group = nil
        files = [unassigned]
        destination = nil
        category = .ambiguous
    }

    init(_ input: BatchInput, archive: String, options: VideoArchive, request: StopFlag) {
        let shot = input.photo
        files = shot.files.map { file(shot.path($0)) }
        var dated = input
        if shot.isVideo {
            let marker = dir(shot.folder).appendingPathComponent(TransferReceipt.name(shot.stem), isDirectory: false)
            do {
                if let receipt = try TransferReceipt.read(marker), let date = receipt.videoDay.flatMap(canonicalDate) {
                    guard receipt.complete, let digest = receipt.sha256[shot.main],
                          try streamHash(file(shot.path(shot.main)), traffic: { _, _ in try request.checkpoint() }) == digest
                    else { throw fault("视频与归档回执不符") }
                    var verified = shot
                    verified.sharedDigests = [shot.main: digest.base64EncodedString()]
                    dated = BatchInput(photo: verified, rating: 0, catalogDate: date, video: options)
                }
            } catch {
                group = input
                destination = nil
                category = .conflict
                return
            }
        }
        group = dated
        let fallback = shot.isVideo ? nil : options.fallbackDay.flatMap(canonicalDate)
        guard let day = (try? captureDay(dated)) ?? fallback else {
            destination = nil
            category = .missing
            return
        }
        destination = dir(archive + "/" + day.prefix(4) + "/" + day + (shot.isVideo ? "/video" : ""))
        if shot.folder == destination?.path { category = .standard }
        else if shot.isVideo && dir(shot.folder).lastPathComponent != "video" { category = .scattered }
        else {
            let folder = shot.isVideo ? dir(shot.folder).deletingLastPathComponent() : dir(shot.folder)
            let year = folder.deletingLastPathComponent()
            let date = folder.lastPathComponent
            category = year.deletingLastPathComponent().path == archive && year.lastPathComponent.count == 4 &&
                canonicalDate(date) == date ? .date : .layout
        }
    }
}

final class PathPreview: ObservableObject {
    private weak var browser: Browser?
    @Published private(set) var running = false
    @Published private(set) var notice = ""
    @Published private(set) var items = [PathSuggestion]()
    @Published private(set) var selected = Set<String>()
    @Published var filter: PathSuggestion.Category? { didSet { selected.removeAll() } }
    var visible: [PathSuggestion] { filter.map { category in items.filter { $0.category == category } } ?? items }
    func clearSelection() { selected.removeAll() }
    func selectSafe() { selected = Set(visible.filter(\.safe).map(\.id)) }
    func set(_ item: PathSuggestion, selected value: Bool) {
        guard item.safe else { return }
        if value { selected.insert(item.id) } else { selected.remove(item.id) }
    }

    private var flag: StopFlag?

    init(_ browser: Browser) { self.browser = browser }

    func cancel() {
        flag?.stop()
        flag = nil
        running = false
    }

    func invalidate() {
        cancel()
        items = []
        filter = nil
        notice = ""
    }

    func start(_ scope: PathScope, options: VideoArchive = VideoArchive()) {
        guard let browser, !running else { return }
        let roots = PathRoots(browser)
        let request = StopFlag()
        invalidate()
        flag = request
        running = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Result { try roots.read(scope, options: options, request: request) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.flag === request else { return }
                self.flag = nil
                self.running = false
                do { self.items = try result.get() }
                catch { self.notice = error.localizedDescription }
            }
        }
    }
}
#endif
