#if LUMA2
import SwiftUI

extension SourceDate {
    var cullingDay: String { String(date.dropFirst(2)).replacingOccurrences(of: "-", with: "") }
}

extension Shot {
    var cullingDay: String {
        if date.utf8.count == 6 || date == "其他" { return date }
        return SourceDate(date)?.cullingDay ?? date
    }
}

// The inherited source can be a working NAS. List only this level and keep
// directory metadata separate from the verified selection in Browser.library.
struct SourceFolder {
    static let pageSize = 32
    let root: String
    let relative: String
    let folders: [String]
    var photos: [Shot]
    // The full order is for navigation only. Only photos with current
    // file versions can enter the library, rating and transfer scopes.
    var order: SourceOrder?
    static func sourceDay(root: String, relative: String) -> String? {
        relative.split(separator: "/").lazy.compactMap { SourceDate(String($0)) }.first?.cullingDay
            ?? SourceDate((root as NSString).lastPathComponent)?.cullingDay
    }
    var cullingDay: String { Self.sourceDay(root: root, relative: relative) ?? "其他" }
    var isDayLevel: Bool {
        SourceDate(((relative.isEmpty ? root : relative) as NSString).lastPathComponent) != nil
    }
    var pages: Range<Int> { 0..<((photos.count + Self.pageSize - 1) / Self.pageSize) }
    func range(_ index: Int) -> Range<Int> {
        (index * Self.pageSize)..<min(photos.count, (index + 1) * Self.pageSize)
    }

    func refreshed(_ selection: Range<Int>, cached: [String: PhotoEvidence], flag: StopFlag) -> SourceFolder? {
        // The mount or transfer receipts may have changed while the picker was open.
        guard let current = try? SourceFolder(root: root, relative: relative, flag: flag, cached: cached),
              selection.upperBound <= current.photos.count, photos.count == current.photos.count,
              selection.allSatisfy({ photos[$0].files == current.photos[$0].files }) else { return nil }
        return current
    }

    init(root: String, relative: String, flag: StopFlag, cached: [String: PhotoEvidence] = [:],
         needsVersion: ((Shot) -> Bool)? = nil) throws {
        let path = relative.isEmpty ? root : root + "/" + relative
        guard !isRecyclePath(path), !relative.split(separator: "/").contains(where: { $0.hasPrefix(".") })
        else { throw fault("所选目录不可用") }
        let contents = try BrowseDirectory.read(path, flag: flag)
        lazy var smb = BrowseDirectory.smbVolume(path)
        self.root = root
        self.relative = relative
        folders = contents.folders
        let day = Self.sourceDay(root: root, relative: relative)
        photos = try assemble([[relative] + contents.files], root: root).map { original in
            try flag.checkpoint()
            var shot = original
            if let day { shot.date = day }
            // Date progress alone can count an unedited group by path. Do not
            // stat each remote original on volumes lacking bulk attributes.
            if needsVersion?(shot) == false { return shot }
            if contents.members[shot.main] == nil || (shot.paired && contents.members[shot.jpg!] == nil) {
                return shot.browsed(cached[shot.id])
            }
            return shot.browsed(cached[shot.id], onSMB: { _ in smb }) { contents.members[$0] }
        }
    }
}

// The folder picker can be several levels away from the loaded photos.
struct SourceSelection {
    var folder: SourceFolder
    let page: Int? // nil selects the entire level, never its children.
    var firstScreen = false
    var localPreview = false
    var range: Range<Int> { page.map(folder.range) ?? folder.photos.indices }
    var pageTitle: String {
        if firstScreen { return "已加载" }
        return page.map { "第 \($0 + 1) / \(folder.pages.count) 页" } ?? "本层全部"
    }
    var title: String {
        if page == nil { return "\(pageTitle) · \(folder.photos.count) 组" }
        return "\(pageTitle) · \(range.lowerBound + 1)–\(range.upperBound) / \(folder.photos.count) 组"
    }
    // Full dates also contain photos unique to the Mac. Only a page has a
    // directory-specific range to report alongside the combined photo count.
    var rangeDescription: String { page == nil ? pageTitle : title }
    static let scope = "搜索和批量操作仅限已加载范围"
}

extension Browser {
    // Folder listings only reuse already indexed evidence. A legacy upgrade
    // may still need the original transfer receipts, before the first rating.
    var sourceReceiptJobs: [TransferJob] {
        db.identities.migrated || db.stars.isEmpty ? [] : transfers.jobs
    }

    var currentSource: SourceSelection? { onMac || unified || day != nil ? nil : loadedSource }
    var readingSourceFolder: Bool { sourceFolder != nil && scanning != nil && sharedSync == nil }

    func stopSourceNavigation() {
        guard readingSourceFolder else { return }
        scanning?.stop()
        scanning = nil
        job = ""
        needsDisplay = true
    }

    func browseLoadedSource(_ page: Int?) {
        guard let loaded = currentSource, loaded.page != nil, scanning == nil,
              page.map(loaded.folder.pages.contains) != false else { return }
        do { try openSourcePage(page, in: loaded.folder) }
        catch { toast(error.localizedDescription) }
    }

    func drawSourceFooter(_ source: SourceSelection, in frame: R) {
        let end = frame.maxX
        let buttonY = frame.minY + 3
        let name = (source.folder.relative as NSString).lastPathComponent
        let width = frame.width - (source.page == nil ? 130 : 262)
        let description = name.isEmpty ? source.rangeDescription : source.rangeDescription + " · " + name
        label(description, R(x: frame.minX, y: frame.minY + 1, width: width, height: 15),
              11, ink, .medium, mono: true)
        label(SourceSelection.scope, R(x: frame.minX, y: frame.minY + 16, width: width, height: 14), 10.5, sub)
        guard let page = source.page else {
            button(R(x: end - 123, y: buttonY, width: 123, height: 26), "folder", "选择范围…") {
                [unowned self] in showSourceFolders()
            }
            return
        }
        func turn(_ delta: Int, _ symbol: String, _ title: String, _ x: CGFloat) {
            let r = R(x: x, y: buttonY, width: 72, height: 26)
            if source.folder.pages.contains(page + delta) {
                button(r, symbol, title) { [unowned self] in browseLoadedSource(page + delta) }
            } else {
                icon(symbol, R(x: x + 4, y: buttonY, width: 26, height: 26), 13, dim)
                label(title, R(x: x + 32, y: buttonY, width: 40, height: 26), 12, dim, .medium)
            }
        }
        turn(-1, "chevron.left", "上一页", end - 257)
        turn(1, "chevron.right", "下一页", end - 182)
        button(R(x: end - 107, y: buttonY, width: 107, height: 26), "photo.stack", "浏览本层全部", true) {
            [unowned self] in browseLoadedSource(nil)
        }
    }

    func showSourceFolders() {
        guard let listing = sourceFolder, listing.root == root, scanning == nil else { return }
        openWorkspace("选择范围 · " + sourceTitle, SourceFolderView(listing: listing, title: sourceTitle,
            navigate: { [weak self] child in try self?.openSourceFolder(child) },
            select: { [weak self] page in try self?.openSourcePage(page) },
            open: { [weak self] in self?.source() }))
    }

    func openSourceFolder(_ child: String?) throws {
        guard let listing = sourceFolder, listing.root == root, scanning == nil, copying == nil,
              sharedSync == nil else { throw fault("请等待当前任务完成，或刷新图库") }
        let path: String
        if let child {
            guard listing.folders.contains(child) else { throw fault("请先刷新文件夹") }
            path = listing.relative.isEmpty ? child : listing.relative + "/" + child
        } else {
            path = (listing.relative as NSString).deletingLastPathComponent
        }
        selectingPhotos()
        closeWorkspace(forSelection: true)
        load(checkShared: false, folder: path, picker: true)
    }

    func openSourcePage(_ page: Int?, in folder: SourceFolder? = nil, fresh: Bool = false,
                        preserving: Bool = false, resume: String? = nil) throws {
        guard let listing = folder ?? sourceFolder, listing.root == root, !listing.photos.isEmpty,
              page.map(listing.pages.contains) != false,
              scanning == nil, copying == nil, sharedSync == nil else { throw fault("请选择可用的照片范围") }
        if !preserving && !fresh && resume == nil { selectingPhotos() }
        if !preserving { closeWorkspace(forSelection: true) }
        cancelWarm()
        let requested = SourceSelection(folder: listing, page: page)
        let selection = requested.range
        let cached = db.identities.cached, jobs = sourceReceiptJobs
        let flag = StopFlag()
        scanning = flag
        notice = ""
        job = "正在打开 · " + requested.title
        needsDisplay = true
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            guard let currentFolder = fresh ? listing : listing.refreshed(selection, cached: cached, flag: flag) else {
                DispatchQueue.main.async { [self] in
                    guard scanning === flag, !flag.value else { return }
                    scanning = nil
                    job = ""
                    sourceUnavailable("请检查文件夹，按 ⌘R 刷新后再选择")
                }
                return
            }
            let source = SourceSelection(folder: currentFolder, page: page)
            let photos = Array(currentFolder.photos[selection])
            guard !flag.value else { return }
            let visible = RecycledCopies(directory: db.directory).visible(photos)
            let receipts = photoReceipts(jobs)
            DispatchQueue.main.async { [self] in
                guard scanning === flag, !flag.value else { return }
                scanning = nil
                job = ""
                showSource(source, visible: visible, receipts: receipts, preserving: preserving, resume: resume)
            }
        }
    }

    func discardPendingSourceNames() {
        guard currentSource?.folder.order != nil else { return }
        loadedSource?.folder.order = nil
        rebuild(current?.id, at: index, preserveView: true)
    }

    func checkSelectedSourceName() {
        guard let name = current, name.unidentified == true, let flag = scanning,
              let order = currentSource?.folder.order else { return }
        let cached = db.identities.cached[name.id]
        // Coalesce successive key presses before starting any filesystem work.
        DispatchQueue.main.async { [weak self] in
            guard let self, scanning === flag, current?.cacheID == name.cacheID else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                guard !flag.value, let shot = order.checked(name, cached: cached) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, scanning === flag, !flag.value, current?.cacheID == name.cacheID,
                          let source = currentSource, source.firstScreen else { return }
                    showSource(source, visible: library + [shot], receipts: [:], preserving: true)
                    pipe.update(list, index, direction, [], zoom, grid, info: showInfo)
                }
            }
        }
    }

    // Apply the name index after filtering and merging checked copies.
    // Never count a name as an offline copy, a rating or a migration candidate.
    func includeSourceOrder(_ results: inout SearchScope.Results, keep: String?) {
        guard let source = currentSource, source.firstScreen, let order = source.folder.order,
              filter == .all, locationFilter == .all, query.isEmpty, searchOrder == nil else { return }
        let checked = Dictionary(uniqueKeysWithValues: results.photos.map { (db.identity($0), $0) })
        var byPath = Dictionary(uniqueKeysWithValues: library.map { ($0.id, db.identity($0)) })
        let corrections = db.identities.corrections
        var seen = Set<String>()
        var ordered = order.names.compactMap { name -> Shot? in
            // A receipt can position a checked Mac copy. Only a current
            // source version may claim this slot for the NAS file itself.
            if let id = byPath[name.id] {
                return seen.insert(id).inserted ? checked[id] : nil
            }
            guard let id = corrections.previousIdentity(name, historical: true), let copy = checked[id],
                  corrections.previousCopies.inSourceFolder(copy, source.folder.relative) else {
                return order.unavailable.contains(name.id) ? nil : name
            }
            byPath[name.id] = id
            return seen.insert(id).inserted ? copy : nil
        }
        ordered += results.photos.filter { !seen.contains(db.identity($0)) }
        browseOrder?.reservePreview(ordered, corrections: corrections)
        results.photos = ordered
        if let keep {
            let target = byPath[keep].flatMap { checked[$0]?.id } ?? keep
            results.selected = results.photos.firstIndex { $0.id == target }
        }
    }

    func showSource(_ source: SourceSelection, visible: [Shot], receipts: [String: BinMember],
                    preserving: Bool, resume: String? = nil) {
        let visible = source.folder.order == nil ? visible : visible.sorted { $0.id < $1.id }
        do { try db.index(visible, receipts: receipts) }
        catch { toast(error.localizedDescription); return }
        folderPath = ""
        indexedFolders = nil
        onMac = false
        unified = false
        pipe.source = root
        let keep = preserving ? current?.id ?? resume : resume
        let sameFolder = preserving && currentSource?.folder.relative == source.folder.relative
        if !preserving && resume == nil {
            query = ""
            day = nil
            filter = .all
            history = []
        }
        if sameFolder { stopBackgroundAnalysis() } else { stopSemanticAnalysis() }
        if !source.firstScreen || !visible.isEmpty { online = true }
        library = visible
        byDate = Dictionary(grouping: visible, by: \.date)
        dates = byDate.keys.sorted(by: >)
        let pendingFrame = !source.firstScreen && currentSource?.firstScreen == true ? current?.cacheID : nil
        if sameFolder, !source.firstScreen, currentSource?.folder.order != nil {
            // Upgrade pending positions before an asynchronous merge prunes
            // obsolete versions. A user can keep scrolling during the merge.
            let resolved = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0) })
            for i in list.indices where list[i].unidentified == true {
                if let shot = resolved[list[i].id] { list[i] = shot }
            }
        } else if sameFolder, let pending = current, pending.unidentified == true,
                  let resolved = visible.first(where: { $0.id == pending.id }) {
            // The user may already have zoomed or moved while the version
            // was being checked. No previous rendition is being reused.
            list[index] = resolved
        }
        // Neither a first screen nor an entire day proves full-library membership.
        scannedSource = nil
        if !source.firstScreen { sourceFolder = source.folder }
        loadedSource = source
        status = source.title
        // Only a backup filter needs this result to decide which photos to show.
        if filter.usesBackupState { refreshBackupStates() }
        else { refreshBackupStates(source.firstScreen ? .firstScreen : .folder) }
        recount(reusingLocal: true)
        rebuild(keep, at: preserving ? index : 0, preserveView: sameFolder)
        if !source.firstScreen { reconcileCopies() }
        if let pendingFrame, pendingFrame != current?.cacheID, !searching {
            // The listing superseded a hint. Do not wait for a paint or an
            // obsolete decode to deliver the newly selected version.
            pipe.update(list, index, direction, [], zoom, grid, info: showInfo)
        }
        if source.firstScreen {
            job = "正在更新文件夹 · 可继续选片"
        } else if semantic.settings != nil { scheduleSemanticAnalysis() }
        needsDisplay = true
    }
}

private struct SourceFolderView: View {
    let listing: SourceFolder
    let title: String
    let navigate: (String?) throws -> Void
    let select: (Int?) throws -> Void
    let open: () -> Void
    @State private var search = ""
    @State private var message = ""

    private func run(_ action: () throws -> Void) {
        do { try action() } catch { message = error.localizedDescription }
    }

    private var matchingFolders: [String] {
        search.isEmpty ? listing.folders : listing.folders.filter { $0.localizedCaseInsensitiveContains(search) }
    }

    private var matchingPages: [Int] {
        listing.pages.filter { page in
            search.isEmpty || listing.photos[listing.range(page)].contains { $0.main.localizedCaseInsensitiveContains(search) }
        }
    }

    var body: some View {
        let folders = matchingFolders
        let pages = matchingPages
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                if !listing.relative.isEmpty {
                    Button { run { try navigate(nil) } } label: { Label("上一级", systemImage: "chevron.left") }
                }
                Text(listing.relative.isEmpty ? title : listing.relative)
                    .font(.title2.bold()).lineLimit(1).truncationMode(.head)
                Spacer()
                TextField("查找本层文件夹或照片", text: $search).frame(width: 240)
                Button("打开其他照片或文件夹…", action: open)
            }
            HStack {
                Text("\(listing.folders.count) 个文件夹 · \(listing.photos.count) 组照片 · \(listing.pages.count) 页").font(.headline)
                Text("仅选本层照片，不包含子文件夹。").foregroundStyle(.secondary)
                Spacer()
                if !listing.photos.isEmpty {
                    Button { run { try select(nil) } } label: {
                        Label("浏览本层全部", systemImage: "photo.stack").fontWeight(.medium)
                            .padding(.horizontal, 12).padding(.vertical, 7).foregroundStyle(Color(nsColor: bg))
                            .background(Color(nsColor: accent), in: RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(.plain)
                }
            }
            Text(SourceSelection.scope + "。选片时用 ⌥← / ⌥→ 翻页，⌥A 浏览本层全部，点底栏「选择范围」返回这里。")
                .font(.callout).foregroundStyle(.secondary)
            if !message.isEmpty { Text(message).foregroundStyle(.orange) }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if folders.isEmpty && pages.isEmpty {
                        Text(search.isEmpty ? "当前文件夹没有可浏览的照片或子文件夹。" : "本层没有匹配的文件夹或照片。")
                            .foregroundStyle(.secondary)
                    }
                    if !folders.isEmpty {
                        Text("文件夹").font(.headline)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 12)], spacing: 10) {
                            ForEach(folders, id: \.self) { child in
                                Button { run { try navigate(child) } } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "folder.fill").foregroundStyle(Color(nsColor: accent))
                                        Text(child).lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.caption)
                                    }.padding(14).contentShape(Rectangle())
                                        .background(Color(nsColor: over), in: RoundedRectangle(cornerRadius: 8))
                                }.buttonStyle(.plain).help(child)
                            }
                        }
                    }
                    if !pages.isEmpty {
                        Text("本层照片").font(.headline)
                        ForEach(pages, id: \.self) { page in
                            let range = listing.range(page)
                            Button { run { try select(page) } } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "photo.stack").foregroundStyle(Color(nsColor: accent))
                                    Text("第 \(page + 1) 页").monospacedDigit()
                                    Text("\(range.lowerBound + 1)–\(range.upperBound)").monospacedDigit().frame(width: 100, alignment: .leading)
                                    Text(listing.photos[range.lowerBound].main).lineLimit(1)
                                    if range.count > 1 {
                                        Text("至").foregroundStyle(.secondary)
                                        Text(listing.photos[range.upperBound - 1].main).lineLimit(1)
                                    }
                                    Spacer()
                                    Text("浏览 \(range.count) 组").foregroundStyle(Color(nsColor: accent))
                                }.padding(14).contentShape(Rectangle())
                                    .background(Color(nsColor: over), in: RoundedRectangle(cornerRadius: 8))
                            }.buttonStyle(.plain)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(30).environment(\.colorScheme, .dark)
    }
}
#endif
