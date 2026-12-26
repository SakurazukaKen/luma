import SwiftUI

#if LUMA2
import NetFS

private let folderTab = "图库文件夹"
#else
private let folderTab = "照片来源"
#endif

// Mount controls only on first visit, then preserve pending input across switches.
struct SettingsPage: ViewModifier {
    let selected: Bool
    @State private var visited = false

    func body(content: Content) -> some View {
        if selected || visited {
            content
                .opacity(selected ? 1 : 0)
                .disabled(!selected)
                .allowsHitTesting(selected)
                .accessibilityHidden(!selected)
                .onAppear { visited = true }
        }
    }
}

private struct SettingsView: View {
    @State var draft: LibrarySettings
    @State var tab: Int
    let welcome: Bool
    let database: URL
    let sharedAI: [String]
    let pick: (String) -> URL?
    @State private var confirming = false

    @State private var folderError = ""

    private var canShowDevices: Bool {
        #if LUMA_PREVIEW
        database.deletingLastPathComponent().path == support.path
        #else
        true
        #endif
    }

    func choose(_ title: String, local: Bool) -> URL? {
        guard let url = pick(title) else { return nil }
        folderError = ""
        if url.path == "/" || url.path == home.path {
            folderError = "请选择具体的照片文件夹。"
            return nil
        }
        if local && (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) != true {
            folderError = "请选择本机磁盘上的文件夹。"
            return nil
        }
        return url
    }

    func folder(_ title: String, _ path: Binding<String>, local: Bool = false) -> some View {
        HStack {
            Text(path.wrappedValue.isEmpty ? "尚未选择" : path.wrappedValue)
                .lineLimit(1).truncationMode(.middle).help(path.wrappedValue)
            Spacer()
            Button("选择…") {
                if let url = choose(title, local: local) {
                    if local && retiredImportRoot(url) { folderError = retiredImportNotice; return }
                    if !local && !draft.source.isEmpty && url.path != draft.source { draft.name = "" }
                    path.wrappedValue = url.path
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(welcome ? "欢迎使用 " + applicationName : "图库设置").font(.title2.bold())
            if welcome { Text("先选择本机或已挂载的照片文件夹。可以稍后再配置 NAS。") }
            Picker("设置项目", selection: $tab) {
                Text(folderTab).tag(0)
                #if !LUMA_PREVIEW
                Text("本地图库").tag(1)
                Text("NAS 连接").tag(2)
                Text("排除文件夹").tag(3)
                #endif
                Text("AI 排除").tag(5)
                if canShowDevices { Text("设备").tag(4) }
            }.pickerStyle(.segmented).labelsHidden()
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 14) {
                    #if LUMA2
                    Text(draft.singlePhoto ? "当前单张照片 · 可切换至文件夹" : "照片根目录").bold()
                    #else
                    Text("照片根目录").bold()
                    #endif
                    folder("选择" + folderTab, $draft.source)
                    #if LUMA_PREVIEW
                    Button("返回内置示例") { draft.source = LibrarySettings.demo }
                    Text("试用版只读浏览原片。评分与标注独立保存。再次启动时回到内置示例。")
                    #elseif LUMA2
                    if draft.singlePhoto {
                        Text("单张浏览保留原有图库。已选过文件夹时，可按 ⌘1 返回文件夹。")
                            .foregroundStyle(.secondary)
                    } else {
                        TextField("文件夹显示名称（可选）", text: $draft.name)
                        Text("留空时显示文件夹名称。更换文件夹会保留已有评分和预览。")
                            .foregroundStyle(.secondary)
                    }
                    #else
                    TextField("来源显示名称（可选）", text: $draft.name)
                    Text("留空时显示文件夹名称。切换来源会保留已有评分和预览。")
                        .foregroundStyle(.secondary)
                    #endif
                    Spacer()
                }.padding().modifier(SettingsPage(selected: tab == 0))
                #if !LUMA_PREVIEW
                VStack(alignment: .leading, spacing: 8) {
                    Text("默认导入目录").bold()
                    folder("选择 Mac 接收目录", $draft.destination, local: true)
                    #if LUMA2
                    Toggle("自动接收已评分原片", isOn: $draft.receiveRated)
                    HStack {
                        Text("本机剩余空间低于")
                        TextField("GB", value: $draft.minimumFreeGB, format: .number)
                            .frame(width: 72).multilineTextAlignment(.trailing)
                        Text("GB 时暂停自动接收和大预览缓存")
                    }
                    HStack {
                        Text("大预览缓存上限")
                        TextField("GB", value: $draft.previewGB, format: .number)
                            .frame(width: 72).multilineTextAlignment(.trailing)
                        Text("GB · 设为 0 关闭，小缩略图始终保留")
                    }
                    Text("仅影响这台 Mac。选择接收目录或接收原片后，目录会加入本机图库。")
                        .font(.caption).foregroundStyle(.secondary)
                    #endif
                    Text("额外扫描的本地文件夹").bold()
                    List(draft.folders, id: \.self) { path in
                        HStack {
                            Text(path).lineLimit(1).truncationMode(.middle).help(path)
                            Spacer()
                            Button("移除") { draft.folders.removeAll { $0 == path } }
                                .buttonStyle(.borderless)
                        }
                    }
                    Button("添加文件夹…") {
                        if let url = choose("添加本地扫描目录", local: true), !draft.folders.contains(url.path) {
                            draft.folders.append(url.path)
                        }
                    }
                }.padding().modifier(SettingsPage(selected: tab == 1))
                VStack(alignment: .leading, spacing: 14) {
                    Text("SMB 共享地址（可选）").bold()
                    TextField("smb://服务器/共享名", text: $draft.address)
                    Text("请勿输入账号或密码。连接时由访达处理认证，挂载后在「\(folderTab)」选择目录。")
                    if !draft.address.isEmpty && draft.share == nil {
                        Text("请输入不含凭据的 SMB 共享地址。").foregroundStyle(.orange)
                    }
                    Button("在访达中连接…") {
                        if let url = draft.share { NSWorkspace.shared.open(url) }
                    }.disabled(draft.share == nil)
                    Spacer()
                }.padding().modifier(SettingsPage(selected: tab == 2))
                VStack(alignment: .leading, spacing: 12) {
                    #if LUMA2
                    Text("包含子目录。跳过自动和搜索批量传输，保留所有本机副本。仍可手动迁移文件夹、备份和同步评分。")
                    #else
                    Text("包含子目录。仍参与 NAS 备份和补同步，批量回收时保留 Mac 副本。")
                    #endif
                    List(draft.exclusions, id: \.self) { path in
                        HStack {
                            Text(path).lineLimit(1).truncationMode(.middle).help(path)
                            Spacer()
                            Button("取消排除") { draft.exclusions.removeAll { $0 == path } }
                                .buttonStyle(.borderless)
                        }
                    }
                    Button("添加文件夹…") {
                        if let url = choose("选择要排除的文件夹", local: false),
                            !draft.exclusions.contains(url.path) { draft.exclusions.append(url.path) }
                    }
                }.padding().modifier(SettingsPage(selected: tab == 3))
                #endif
                VStack(alignment: .leading, spacing: 10) {
                    #if LUMA2
                    Text("配对图库的同名日期目录和子目录在本机与 NAS 一起排除。浏览、评分和备份照常。")
                    #else
                    Text("按副本所在目录及子目录排除 AI。浏览、评分和备份照常。")
                    #endif
                    List {
                        ForEach(draft.aiExclusions, id: \.self) { path in
                            HStack {
                                Text(path).lineLimit(1).truncationMode(.middle).help(path)
                                Spacer()
                                Button("移除") { draft.aiExclusions.removeAll { $0 == path } }
                                    .buttonStyle(.borderless)
                            }
                        }
                        ForEach(sharedAI, id: \.self) { path in
                            Text("共享 · " + path).lineLimit(1).truncationMode(.middle).help(path)
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Button("添加文件夹…") {
                            if let folder = pick("选择 AI 排除文件夹") {
                                let path = folder.resolvingSymlinksInPath().path
                                if !draft.aiExclusions.contains(path) { draft.aiExclusions.append(path) }
                            }
                        }
                        Button("从已排除文件夹复制") { draft.includeExistingExclusions() }
                            .disabled(draft.exclusions.allSatisfy(draft.aiExclusions.contains))
                    }
                    #if LUMA2
                    Text("右键侧栏文件夹可取消共享排除或发起分析。独立本机目录仅影响本机。")
                        .font(.caption).foregroundStyle(.secondary)
                    #else
                    Text("复制后独立管理。恢复默认设置会保留 AI 排除。共享规则由 Server 管理。")
                        .font(.caption).foregroundStyle(.secondary)
                    #endif
                }.padding().modifier(SettingsPage(selected: tab == 5))
                if canShowDevices {
                    DeviceSettings(database: database).modifier(SettingsPage(selected: tab == 4))
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            if !folderError.isEmpty { Text(folderError).foregroundStyle(.orange) }
            HStack {
                #if !LUMA_PREVIEW
                if !welcome {
                    Button("恢复默认设置…") { confirming = true }
                        .alert("清除路径和 SMB 设置？", isPresented: $confirming) {
                            Button("取消", role: .cancel) {}
                            Button("恢复默认设置", role: .destructive) {
                                NSApp.stopModal(withCode: .abort)
                            }
                        } message: {
                            Text("照片、评分、索引和缓存都会保留。")
                        }
                }
                #endif
                Spacer()
                Button(welcome ? "稍后设置" : "取消") { NSApp.stopModal(withCode: .cancel) }
                    .keyboardShortcut(.cancelAction)
                Button(welcome ? "开始使用" : "保存") {
                    draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    #if LUMA2
                    draft.previewGB = min(100_000, max(0, draft.previewGB))
                    draft.minimumFreeGB = min(100_000, max(1, draft.minimumFreeGB))
                    #endif
                    draft.save()
                    #if LUMA2
                    PreviewBudget.refresh()
                    #endif
                    NSApp.stopModal(withCode: .OK)
                }.keyboardShortcut(.defaultAction)
                    #if LUMA2
                    .disabled(!draft.address.isEmpty && draft.share == nil)
                    #else
                    .disabled((draft.source.isEmpty && tab != 5) || (!draft.address.isEmpty && draft.share == nil))
                    #endif
            }
        }.padding(22).frame(minWidth: 550, minHeight: 440)
    }
}

extension Browser {
    var awaitsConnection: Bool {
        #if LUMA2
        !root.isEmpty && !singlePhoto && !onMac && !online && scanning == nil && !searching &&
            !macLoading && scopePhotos.isEmpty && LibrarySettings().share != nil
        #else
        false
        #endif
    }

    var welcomesSelection: Bool {
        #if LUMA2
        root.isEmpty && mac.photos.isEmpty && !macLoading && scanning == nil && !searching
        #else
        false
        #endif
    }

    #if !LUMA_PREVIEW
    func startLibrary() {
        transfers.refresh()
        #if LUMA2
        #if !LUMA_TESTING
        watchCards()
        #endif
        if singlePhoto {
            pipe.source = root
            load(checkShared: false)
            return
        }
        transfers.syncBin()
        let hasLocal = !LibrarySettings().localRoots.isEmpty || Lightroom.selectedCatalog() != nil
        if root.isEmpty && !hasLocal {
            status = "等待选择"
            needsDisplay = true
            return
        }
        #else
        let hasLocal = true
        watchCards()
        #endif
        #if LUMA2
        // A previous physical transfer view must not hide the date outline.
        onMac = root.isEmpty
        if onMac { day = prefs.string(forKey: "macDay") }
        #else
        onMac = root.isEmpty || (hasLocal && prefs.bool(forKey: "onMac"))
        let startUnified = prefs.object(forKey: "unified") as? Bool != false
        if !root.isEmpty && startUnified {
            showUnifiedLibrary()
        } else if onMac { day = prefs.string(forKey: "macDay") }
        #endif
        // Even with no selected local root, an inherited source can have
        // matching historical copies. The worker checks that scope off-main.
        loadMac { [weak self] in
            if hasLocal, let self { catalogSync.run(self) }
            #if LUMA2
            self?.resumeTransfers()
            #endif
        }
        pipe.source = onMac ? "" : root
        if root.isEmpty {
            status = "未设置来源"
            #if !LUMA2
            DispatchQueue.main.async { self.settings() }
            #endif
        } else {
            load()
            #if LUMA2
            mountStartupShare()
            #endif
        }
    }
    #endif

    #if LUMA2
    // Both startup and in-flight recovery use only the configured share and
    // saved system credentials. Never mount over a folder, link or other disk.
    static func mountConfiguredShare(_ path: String, cancelled: @escaping () -> Bool,
                                     completion: @escaping (Bool) -> Void) {
        let settings = LibrarySettings()
        guard settings.source == path, let share = settings.share,
              let name = share.path.split(separator: "/").first else { completion(false); return }
        let volume = "/Volumes/" + name
        guard path == volume || path.hasPrefix(volume + "/"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { completion(false); return }
        DispatchQueue.global(qos: .utility).async {
            var info = stat()
            guard lstat(volume, &info) != 0, errno == ENOENT, !cancelled() else { completion(false); return }
            let options = NSMutableDictionary()
            options[kNAUIOptionKey] = kNAUIOptionNoUI
            var request: AsyncRequestID?
            let result = NetFSMountURLAsync(share as CFURL, nil, nil, nil, options, nil, &request, .global(qos: .utility)) {
                status, _, points in
                completion(status == 0 && (points as? [String])?.contains(volume) == true &&
                           BrowseDirectory.smbVolume(path) && access(path, R_OK) == 0 && LibrarySettings().share == share)
            }
            if result != 0 { completion(false) }
        }
    }

    private func mountStartupShare() {
        let path = root, generation = macGeneration
        guard LibrarySettings().browseByFolder, let opening = scanning else { return }
        Self.mountConfiguredShare(path, cancelled: { opening.value }) { [weak self] connected in
            guard connected else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, root == path, macGeneration == generation, !singlePhoto,
                      !online, !onMac, !opening.value, scanning == nil || scanning === opening,
                      copying == nil, !transfers.busy, sharedSync == nil, resultSync == nil else { return }
                if sharedCheckpoint != nil { sharedSourceConnected() }
                else { load(afterMount: true) }
            }
        }
    }
    #endif

    var sourceTitle: String {
        guard !root.isEmpty else { return "选择" + folderTab }
        #if LUMA_PREVIEW
        if root == LibrarySettings.demo { return "内置示例" }
        #else
        if singlePhoto { return file(root).lastPathComponent }
        if let name = prefs.string(forKey: "sourceName"), !name.isEmpty { return name }
        #endif
        return dir(root).lastPathComponent
    }

    #if LUMA_PREVIEW
    func openDemo() {
        guard sharedSync == nil else { toast("请等待共享图库同步完成"); return }
        var draft = LibrarySettings()
        draft.source = LibrarySettings.demo
        draft.save()
        if root == LibrarySettings.demo {
            setDay(nil)
            if usesSharedIndex {
                usesSharedIndex = false
                sharedCheckpoint = nil
                load(true, checkShared: false)
            }
        } else {
            applySettings()
        }
    }
    #endif

    func settings(tab: Int = 0) {
        #if LUMA_PREVIEW
        guard sharedSync == nil else { toast("请等待共享图库同步完成"); return }
        if tab == 4 && root != LibrarySettings.demo { toast("请先返回内置示例再配对"); return }
        #endif
        guard copying == nil else {
            toast("传输完成后可修改设置")
            return
        }
        let panel = NSPanel(
            contentRect: R(x: 0, y: 0, width: 580, height: 510),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        panel.title = applicationName + " 设置"
        #if LUMA2
        let welcome = false
        #else
        let welcome = root.isEmpty
        #endif
        var sharedFolders = sharedAIExcluded.sorted()
        #if LUMA2
        if let rules = folderRules, let state = sharedCheckpoint {
            sharedFolders = state.aiExcluded + rules.pending.sorted().map { $0 + " · 待同步" }
        }
        #endif
        panel.contentView = NSHostingView(
            rootView: SettingsView(
                draft: LibrarySettings(), tab: tab, welcome: welcome, database: db.url,
                sharedAI: sharedFolders, pick: folderPanel))
        panel.center()
        let result = NSApp.runModal(for: panel)
        panel.orderOut(nil)
        if result == .abort {
            LibrarySettings.reset()
            applySettings()
            #if !LUMA2
            settings()
            #endif
        } else if result == .OK {
            #if LUMA2
            mergeAddedAIRules()
            #endif
            applySettings()
        }
    }

    func applySettings(opening: Bool = false) {
        let settings = LibrarySettings()
        #if LUMA_PREVIEW
        // Keep private journals, profiles, references and albums out of the
        // demo database. In-flight work keeps its original browser and db.
        if settings.ratingsURL != db.url {
            do {
                guard let replacePreview else { throw fault("无法切换试用图库") }
                let next = try Browser(Ratings(settings.ratingsURL))
                scanning?.stop()
                scanning = nil
                cancelWarm()
                pendingSearch?.stop()
                ratingExchange?.stop()
                ratingWakeup?.cancel()
                stopSemanticAnalysis()
                replacePreview(next)
            } catch {
                var previous = settings
                previous.source = root
                previous.save()
                alert("无法切换试用图库", error.localizedDescription)
            }
            return
        }
        #endif
        target = dir(settings.destination)
        stopSemanticAnalysis()
        #if LUMA2
        // A manual comparison can be the only local analysis, even with a
        // single file open. No semantic worker or inventory scan is needed.
        let revoked = Set(settings.aiExclusions).subtracting(localAIExcluded)
        if !revoked.isEmpty {
            let directory = db.directory
            semantic.queue.async { [weak self] in
                do { try SAMPhotoCache.remove(in: directory, folders: revoked) }
                catch { DispatchQueue.main.async { self?.toast(error.localizedDescription) } }
            }
        }
        #endif
        localAIExcluded = Set(settings.aiExclusions)
        var folderToResume: String?
        #if LUMA2
        let changeSource = opening || root != settings.source || singlePhoto != settings.singlePhoto
        if !singlePhoto && settings.singlePhoto {
            previousSourceFolder = (loadedSource?.folder ?? sourceFolder).map { ($0.root, $0.relative, sourceSidebar) }
        } else if !settings.singlePhoto {
            if opening && previousSourceFolder?.root == settings.source { folderToResume = previousSourceFolder?.relative }
        }
        singlePhoto = settings.singlePhoto
        if changeSource {
            folderPath = ""
            previousFolderPath = ""
            openingPosition = nil
            catalogSync.cancel()
            sourceFolder = nil
            if !singlePhoto {
                if folderToResume != nil, let previousSourceFolder { sourceSidebar = previousSourceFolder.sidebar }
                previousSourceFolder = nil
            }
            ratingExchange?.stop()
            ratingWakeup?.cancel()
            analysisExpiry?.invalidate()
            // A late result from the old source must never restore its scope.
            macGeneration = UUID()
            macLoading = false
            db.identities.installPreviousCopies(PreviousCopies())
            mac.knownSourceIdentities.removeAll()
            if singlePhoto {
                mac = LocalIndex()
                macDays = [:]
                macDates = []
                db.present = []
                db.catalogStars = [:]
                countCopied = 0
                grid = false
                zoom = false
            } else if !mac.previousOnly.isEmpty {
                mac.photos = mac.managedPhotos
                mac.previousOnly.removeAll()
                macDays = Dictionary(grouping: mac.photos, by: \.date)
                macDates = macDays.keys.sorted(by: >)
                db.present = Set(mac.photos.map(\.id))
                countCopied = mac.photos.count
            }
        } else if !singlePhoto { scheduleSemanticAnalysis() }
        #else
        let changeSource = root != settings.source
        scheduleSemanticAnalysis()
        #endif
        if semanticQuery != nil { rebuild(current?.id) }
        applyExclusions(Set(settings.exclusions))
        if changeSource {
            scanning?.stop()
            scanning = nil
            cancelWarm()
            job = ""
            sharedCheckpoint = nil
            scannedSource = nil
            root = settings.source
            firstOpen = true
            history = []
            library = []
            dates = []
            byDate = [:]
            eligibleCount = 0
            countRated = 0
            online = false
            status = root.isEmpty ? "未设置来源" : "连接中"
            onMac = root.isEmpty
            #if LUMA2
            unified = false
            #else
            unified = !root.isEmpty && !singlePhoto && !opening
            #endif
            prefs.set(unified, forKey: "unified")
            recount()
            prefs.set(onMac, forKey: "onMac")
            pipe.source = onMac ? "" : root
            sideY = 0
            folded.removeAll()
            query = ""
            day = nil
            filter = .all
            locationFilter = .all
            rebuild()
            if !root.isEmpty { load(checkShared: !opening, folder: folderToResume) }
        }
        if !singlePhoto && !opening { loadMac() }
        #if LUMA2
        if !singlePhoto && opening && settings.previousTarget() != nil { loadMac(catalog: nil) }
        #endif
        needsDisplay = true
    }
}
