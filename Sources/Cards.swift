import AppKit

func volumeDevice(_ folder: URL) throws -> Int32 {
    var st = stat()
    guard lstat(folder.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { throw fault("目录不可用 · " + folder.path) }
    return st.st_dev
}

func cardIdentity(_ volume: URL) -> String? {
    guard let v = try? volume.resourceValues(forKeys: [.volumeIsRemovableKey, .volumeIsEjectableKey,
        .volumeIsLocalKey, .volumeUUIDStringKey, .volumeURLKey]),
        v.volumeIsLocal == true, v.volumeIsRemovable == true || v.volumeIsEjectable == true,
        volume.path == v.volume?.path, volume.path.hasPrefix("/Volumes/"),
        let dev = try? volumeDevice(volume), (try? volumeDevice(volume.appendingPathComponent("DCIM"))) == dev
    else { return nil }
    return v.volumeUUIDString ?? "mount-\(dev)"
}

// The filesystem tests substitute only removable-volume and mount discovery.
// Every copy, digest, manifest comparison and removal still uses real files.
struct TransferVolumes {
    var identifyCard: (URL) -> String? = cardIdentity
    var outsideCard: (Int32, URL) throws -> Bool = { device, path in
        var info = stat()
        guard lstat(path.path, &info) == 0 else { throw fault("卡外副本不可用") }
        return info.st_dev != device
    }
    var writableNAS: (String) throws -> URL = requireNAS
}

func checkCard(_ source: String, _ id: String?, _ volumes: TransferVolumes = TransferVolumes()) throws {
    let volume = dir(source).deletingLastPathComponent()
    guard source == volume.path + "/DCIM", let id, volumes.identifyCard(volume) == id else {
        throw fault("请连接原存储卡，再重试")
    }
}

extension Browser {
    func watchCards() {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(cardMounted(_:)),
            name: NSWorkspace.didMountNotification, object: nil)
        DispatchQueue.main.async { self.findCards(manual: false) }
    }
    @objc func cardMounted(_ note: Notification) {
        guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        DispatchQueue.main.async { self.offerCard(url) }
    }
    func findCards(manual: Bool) {
        let volumes = fm.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        let cards = volumes.filter { cardIdentity($0) != nil }
        if cards.isEmpty && manual { alert("未找到存储卡", "请插入带 DCIM 文件夹的可移动存储卡。") }
        for volume in cards { offerCard(volume) }
    }
    func offerCard(_ volume: URL) {
        guard let id = cardIdentity(volume) else { return }
        let source = volume.path + "/DCIM"
        let a = NSAlert()
        a.messageText = "从「\(volume.lastPathComponent)」导入照片？"
        a.informativeText = "将 DCIM 中的照片按拍摄日期存入 \(target.path)。导入后保留卡内文件，清卡需手动操作。"
        a.addButton(withTitle: "导入到 Mac")
        a.addButton(withTitle: "稍后")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let destination = target.path
        toast("正在扫描存储卡…")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try checkCard(source, id)
                let rows = try scan(source, progress: { _ in }, cancelled: { false })
                let items = assemble(rows, root: source).map { BatchInput(photo: $0, rating: 0) }
                guard !items.isEmpty else { throw fault("没有可导入的照片") }
                let task = TransferJob(route: .card, source: source, destination: destination, items: items, cardID: id)
                DispatchQueue.main.async { self.enqueue(task) }
            } catch { DispatchQueue.main.async { self.alert("无法读取存储卡", error.localizedDescription) } }
        }
    }
}
