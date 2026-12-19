import SwiftUI

struct LibrarySettings {
    var source: String
    var destination: String
    var folders: [String]
    var name: String
    var address: String
    var exclusions: [String]

    init(_ store: UserDefaults = prefs) {
        source = store.string(forKey: "root") ?? ""
        destination = importRoot(store.string(forKey: "target")).path
        folders = store.stringArray(forKey: "extraRoots") ?? []
        name = store.string(forKey: "sourceName") ?? ""
        exclusions = store.stringArray(forKey: "excludedFolders") ?? []
        address = store.string(forKey: "smbAddress") ?? ""
    }

    var share: URL? {
        guard let parts = URLComponents(string: address), parts.scheme?.lowercased() == "smb",
            let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
            parts.query == nil, parts.fragment == nil, !host.contains("@"),
            !parts.path.split(separator: "/").isEmpty
        else { return nil }
        return parts.url
    }

    func save(_ store: UserDefaults = prefs) {
        store.set(exclusions, forKey: "excludedFolders")
        store.set(source, forKey: "root")
        store.set(destination, forKey: "target")
        store.set(folders, forKey: "extraRoots")
        store.set(name, forKey: "sourceName")
        store.set(address, forKey: "smbAddress")
    }

    static func reset(_ store: UserDefaults = prefs) {
        for key in ["root", "target", "extraRoots", "sourceName", "smbAddress", "excludedFolders"] {
            store.removeObject(forKey: key)
        }
    }
}

private struct SettingsView: View {
    @State var draft: LibrarySettings
    @State var tab: Int
    let welcome: Bool
    let pick: (String) -> URL?
    @State private var confirming = false

    @State private var folderError = ""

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
                    if !local && !draft.source.isEmpty && url.path != draft.source { draft.name = "" }
                    path.wrappedValue = url.path
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(welcome ? "欢迎使用 Luma" : "图库设置").font(.title2.bold())
            if welcome { Text("先选择本机或已挂载的照片文件夹。可以稍后再配置 NAS。") }
            TabView(selection: $tab) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("照片根目录").bold()
                    folder("选择照片来源", $draft.source)
                    TextField("来源显示名称（可选）", text: $draft.name)
                    Text("留空时显示文件夹名称。切换来源会保留已有评分和预览。")
                        .foregroundStyle(.secondary)
                    Spacer()
                }.padding().tabItem { Text("照片来源") }.tag(0)
                VStack(alignment: .leading, spacing: 8) {
                    Text("默认导入目录").bold()
                    folder("选择 Mac 接收目录", $draft.destination, local: true)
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
                }.padding().tabItem { Text("本地图库") }.tag(1)
                VStack(alignment: .leading, spacing: 14) {
                    Text("SMB 共享地址（可选）").bold()
                    TextField("smb://服务器/共享名", text: $draft.address)
                    Text("请勿输入账号或密码。连接时由访达处理认证，挂载后在「照片来源」选择目录。")
                    if !draft.address.isEmpty && draft.share == nil {
                        Text("请输入不含凭据的 SMB 共享地址。").foregroundStyle(.orange)
                    }
                    Button("在访达中连接…") {
                        if let url = draft.share { NSWorkspace.shared.open(url) }
                    }.disabled(draft.share == nil)
                    Spacer()
                }.padding().tabItem { Text("NAS 连接") }.tag(2)
                VStack(alignment: .leading, spacing: 12) {
                    Text("包含子目录。仍可浏览、评分及手动迁移当前照片。")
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
                }.padding().tabItem { Text("排除文件夹") }.tag(3)
            }
            if !folderError.isEmpty { Text(folderError).foregroundStyle(.orange) }
            HStack {
                if !welcome {
                    Button("恢复默认设置…") { confirming = true }
                        .alert("清除路径和连接设置？", isPresented: $confirming) {
                            Button("取消", role: .cancel) {}
                            Button("恢复默认设置", role: .destructive) {
                                NSApp.stopModal(withCode: .abort)
                            }
                        } message: {
                            Text("将重新打开设置引导。照片、评分、索引和缓存都会保留。")
                        }
                }
                Spacer()
                Button(welcome ? "稍后设置" : "取消") { NSApp.stopModal(withCode: .cancel) }
                    .keyboardShortcut(.cancelAction)
                Button(welcome ? "开始使用" : "保存") {
                    draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    draft.save()
                    NSApp.stopModal(withCode: .OK)
                }.keyboardShortcut(.defaultAction)
                    .disabled(draft.source.isEmpty || (!draft.address.isEmpty && draft.share == nil))
            }
        }.padding(22).frame(width: 550, height: 440)
    }
}

extension Browser {
    var sourceTitle: String {
        guard !root.isEmpty else { return "选择照片来源" }
        if let name = prefs.string(forKey: "sourceName"), !name.isEmpty { return name }
        return dir(root).lastPathComponent
    }

    func settings(tab: Int = 0) {
        guard copying == nil else {
            toast("传输完成后可修改设置")
            return
        }
        let panel = NSPanel(
            contentRect: R(x: 0, y: 0, width: 550, height: 440),
            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Luma 设置"
        panel.contentView = NSHostingView(
            rootView: SettingsView(
                draft: LibrarySettings(), tab: tab, welcome: root.isEmpty, pick: folderPanel))
        panel.center()
        let result = NSApp.runModal(for: panel)
        panel.orderOut(nil)
        if result == .abort {
            LibrarySettings.reset()
            applySettings()
            settings()
        } else if result == .OK {
            applySettings()
        }
    }

    func applySettings() {
        let settings = LibrarySettings()
        target = dir(settings.destination)
        if excluded != Set(settings.exclusions) {
            excluded = Set(settings.exclusions)
            recount()
            rebuild(current?.id, at: index)
        }
        if root != settings.source {
            scanning?.stop()
            scanning = nil
            cancelWarm()
            job = ""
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
            prefs.set(onMac, forKey: "onMac")
            pipe.source = onMac ? "" : root
            sideY = 0
            folded.removeAll()
            query = ""
            day = nil
            filter = .all
            rebuild()
            if !root.isEmpty { load() }
        }
        loadMac()
        needsDisplay = true
    }
}
