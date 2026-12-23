#if LUMA2
import SwiftUI

enum PathScope: Hashable {
    case nas, mac, folder(URL), all

    static let smbNotice = "共享目录请在 NAS Web 的「任务 → 路径整理」中整理。Mac 只整理本地文件。"
}

// The scan can begin below an archive root. Never append a second year
// hierarchy under a selected day, or route an old import back to Pictures.
private struct PathRoots {
    let local: Set<String>
    let nas: String?
    let excluded: Set<String>
    let ai: Set<String>
    let target: String
    let catalog: [String: CatalogGroup]
    let cached: [String: PhotoEvidence]
    let shared: [String: Shot]

    init(_ browser: Browser) {
        let source = browser.singlePhoto || browser.root.isEmpty ? nil : browser.root
        nas = browser.hasNAS ? source : nil
        target = browser.target.path
        excluded = browser.effectiveExclusions
        ai = browser.localAIExcluded.union(browser.sharedAIExcluded)
        catalog = browser.mac.catalogData
        cached = browser.db.identities.cached
        shared = Dictionary(browser.library.lazy.filter { $0.sharedDigests != nil }.map { ($0.id, $0) },
                            uniquingKeysWith: { first, _ in first })
        var mac = Set(LibrarySettings().folders + retiredTargets + [target])
        if let source, nas == nil { mac.insert(source) }
        if let nas { mac.remove(nas) }
        local = mac
    }

    func read(_ scope: PathScope, options: VideoArchive, request: StopFlag, isSMB: (String) -> Bool) throws -> [PathSuggestion] {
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
        guard !roots.contains(where: isSMB) else { throw fault(PathScope.smbNotice) }
        var items = [PathSuggestion]()
        for root in roots.sorted() {
            try request.checkpoint()
            guard root.hasPrefix("/"), root != "/", !isRecyclePath(root) else { throw fault("无法安全扫描 · " + root) }
            if (retiredTargets.contains(root) || root == target), !fm.fileExists(atPath: root), scope != .folder(dir(root)) { continue }
            let owner = managed.filter { root == $0 || root.hasPrefix($0 + "/") }.max { $0.count < $1.count } ?? root
            let archive = retiredTargets.contains(owner) ? target : owner
            let rows = try scan(root, videos: true, excluding: managed.subtracting([root]), pinned: true, progress: { _ in }, cancelled: { request.value })
            guard !isSMB(archive), !rows.contains(where: { row in
                guard let relative = row.first, !relative.isEmpty else { return false }
                return isSMB(root + "/" + relative)
            }) else { throw fault(PathScope.smbNotice) }
            let videos = options.groups(rows, root: root)
            let photos = assemble(rows, root: root).map { shot -> BatchInput in
                var photo = shot
                if let remote = shared[shot.id] {
                    photo.sharedDigests = remote.sharedDigests
                    photo.sharedRevision = remote.sharedRevision
                    photo.inheritedAIExclusion = remote.inheritedAIExclusion
                }
                if let evidence = cached[shot.id], let name = shot.photoName,
                   let stamp = try? FileStamp.read(file(shot.path(name))), evidence.stamp == stamp {
                    photo.evidence = evidence
                }
                return BatchInput(photo: photo, rating: 0, catalogDate: catalog[shot.id]?.main(shot)?.date)
            }
            for group in photos + videos.items {
                try request.checkpoint()
                var item = PathSuggestion(group, archive: archive, options: options, request: request)
                item.network = owner == nas
                if owner != nas, let folder = item.destination, item.safe {
                    let rule = PathRules(ai: ai.excludingFolder(group.photo.folder) != nil,
                                         keep: excluded.excludingFolder(group.photo.folder) != nil)
                    let targetRule = PathRules(ai: ai.excludingFolder(folder.path) != nil,
                                               keep: excluded.excludingFolder(folder.path) != nil)
                    if rule != targetRule {
                        if rule.active && !targetRule.active {
                            let protected = folder.appendingPathComponent(rule.folder, isDirectory: true)
                            item.destination = protected
                            item.rules = rule
                            if group.photo.folder == protected.path { item.category = .standard }
                        } else { item.category = .conflict }
                    }
                }
                items.append(item)
            }
            items += videos.review.map { PathSuggestion(unassigned: file($0)) }
        }
        var conflicts = PathConflicts(request)
        try conflicts.resolve(&items)
        for i in items.indices where items[i].safe {
            try request.checkpoint()
            do {
                guard items[i].versions.count == items[i].files.count else { throw fault("无法核对源文件") }
                items[i].anchor = try PathAnchor(items[i].destination!)
            } catch { items[i].category = .conflict }
        }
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
    var network = false
    var id: String { files[0].path }
    let files: [URL]
    var destination: URL?
    var rules: PathRules?
    var resolvedDay: String?
    var checkedVideoReceipt: TransferReceipt?
    var versions = [BrowseVersion.Member]()
    var anchor: PathAnchor?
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
        versions = files.compactMap { url in
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_nlink == 1 else { return nil }
            return BrowseVersion.Member(info)
        }
        var dated = input
        if shot.isVideo {
            let marker = dir(shot.folder).appendingPathComponent(TransferReceipt.name(shot.stem), isDirectory: false)
            do {
                if let receipt = try TransferReceipt.read(marker), let date = receipt.videoDay.flatMap(canonicalDate) {
                    guard receipt.complete, Set(receipt.files) == Set(shot.files), let digest = receipt.sha256[shot.main]
                    else { throw fault("视频与归档回执不符") }
                    for url in files {
                        guard try streamHash(url, traffic: { _, _ in try request.checkpoint() }) == receipt.sha256[url.lastPathComponent]
                        else { throw fault("视频与归档回执不符") }
                    }
                    checkedVideoReceipt = receipt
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
        resolvedDay = day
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
    @Published var scope = PathScope.mac { didSet { if scope != oldValue { invalidate() } } }
    @Published var zone = "" { didSet { if zone != oldValue { invalidate() } } }
    @Published var fallback = "" { didSet { if fallback != oldValue { invalidate() } } }
    @Published var selectedBatch: UUID?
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
    private var catalog: PathCatalog?

    @Published private(set) var progress: PathProgress?
    @Published private(set) var history: [PathBatch]
    private let sameVolume: (dev_t, dev_t) -> Bool
    private let isSMB: (String) -> Bool
    init(_ browser: Browser, sameVolume: @escaping (dev_t, dev_t) -> Bool = (==),
         isSMB: @escaping (String) -> Bool = BrowseDirectory.smbVolume) {
        self.isSMB = isSMB
        self.sameVolume = sameVolume
        self.browser = browser
        history = PathBatch.history(in: browser.db.directory.appendingPathComponent("PathBatches"))
        progress = history.first.map { PathProgress($0) }
    }

    var nasWebURL: URL? {
        guard let browser, browser.sharedCheckpoint?.revoked != true,
              let peer = try? browser.ratingPeer(), let host = peer.smbHost, !host.isEmpty,
              browser.sharedCheckpoint?.ratingService.map({ $0 == peer.serviceID }) ?? true,
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") })
        else { return nil }
        return URL(string: "https://" + host + ":8443/")
    }

    func openNAS() {
        guard let url = nasWebURL else { notice = "请先配对 NAS，再打开 NAS Web。"; return }
        if !NSWorkspace.shared.open(url) { notice = "请在浏览器打开 " + url.absoluteString }
    }

    func resume(_ batch: PathBatch) {
        if let latest = history.first(where: { $0.id == batch.id }), latest.canResume { run(latest) }
    }

    func undo(_ batch: PathBatch) {
        if let latest = history.first(where: { $0.id == batch.id }), latest.canUndo { run(latest, undo: true) }
    }

    @Published private(set) var executing = false

    func execute() {
        let moves = items.filter { selected.contains($0.id) }.compactMap { PathMove($0, sameVolume: sameVolume) }
        guard !moves.isEmpty else { return }
        run(PathBatch(catalog: catalog, moves: moves))
    }

    private func run(_ batch: PathBatch, undo: Bool = false) {
        guard let browser, !running else { return }
        guard !browser.transfers.busy, browser.copying == nil else { notice = "请等待当前传输结束"; return }
        let folder = browser.db.directory.appendingPathComponent("PathBatches")
        let request = browser.holds.flag(.paths)
        flag = request
        selectedBatch = batch.id
        progress = PathProgress(batch, phase: undo ? "准备撤销" : "准备整理", undo: undo)
        executing = true
        running = true
        notice = ""
        browser.transfers.busy = true
        let resumeAnalysis = browser.semanticTask != nil
        browser.stopSemanticAnalysis()
        let gb = prefs.integer(forKey: "batchGB")
        let limit = Int64([8,16,32,64,128].contains(gb) ? gb : 32) * 1_000_000_000
        DispatchQueue.global(qos: .utility).async { [self] in
            let index = PathIndex(browser)
            var record = batch
            let result = Result { try record.run(in: folder, undo: undo, limit: limit, index: index, flag: request, isSMB: isSMB) { update in
                DispatchQueue.main.async { self.progress = update }
            } }
            let saved = PathBatch.history(in: folder)
            let issues = record.moves.compactMap(\.issue)
            DispatchQueue.main.async { [self] in
                index.finish()
                history = saved
                progress?.phase = request.value ? "已暂停" : (undo ? "撤销记录" : "整理记录")
                browser.needsDisplay = true
                browser.transfers.busy = false
                executing = false
                running = false
                invalidate()
                do {
                    try result.get()
                    notice = issues.count <= 8 ? issues.joined(separator: " · ") : "有 \(issues.count) 组未处理，请展开待核对查看原因。"
                } catch { notice = error.localizedDescription }
                if resumeAnalysis { browser.scheduleSemanticAnalysis() }
                browser.nextTask()
            }
        }
    }

    func cancel() {
        flag?.stop()
        if executing { return }
        flag = nil
        running = false
    }

    private func invalidate() {
        guard !running else { return }
        flag = nil
        items = []
        filter = nil
        notice = ""
    }

    func start(_ scope: PathScope, options: VideoArchive = VideoArchive()) {
        guard let browser, !running else { return }
        self.scope = scope
        zone = options.timeZone?.identifier ?? ""
        fallback = options.fallbackDay ?? ""
        let roots = PathRoots(browser)
        let isSMB = self.isSMB
        let selectedCatalog = Lightroom.selectedCatalog()
        let request = browser.holds.flag(.paths)
        invalidate()
        flag = request
        progress = nil
        running = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard (try? request.checkpoint()) != nil else { return }
            let catalog = PathCatalog(selectedCatalog)
            let result = Result { try roots.read(scope, options: options, request: request, isSMB: isSMB) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.flag === request else { return }
                self.flag = nil
                self.running = false
                self.progress = self.history.first.map { PathProgress($0) }
                self.catalog = catalog
                do { self.items = try result.get() }
                catch { self.notice = error.localizedDescription }
            }
        }
    }
}
#endif
