import AppKit

func volumeDevice(_ folder: URL) throws -> Int32 {
    var st = stat()
    guard lstat(folder.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else { throw fault("目录不可用 · " + folder.path) }
    return st.st_dev
}

func cardIdentity(_ volume: URL) -> String? {
    try? checkedCardIdentity(volume)
}

func checkedCardIdentity(_ volume: URL) throws -> String {
    let v = try volume.resourceValues(forKeys: [.volumeIsRemovableKey, .volumeIsEjectableKey,
        .volumeIsLocalKey, .volumeIsInternalKey, .volumeUUIDStringKey, .volumeURLKey])
    guard v.volumeIsLocal == true, volume.path == v.volume?.path, volume.path.hasPrefix("/Volumes/"),
          v.volumeIsInternal == false || v.volumeIsRemovable == true || v.volumeIsEjectable == true
    else { throw fault("请选择本地外置卷的根目录") }
    let dev = try volumeDevice(volume)
    let dcim = volume.appendingPathComponent("DCIM", isDirectory: true)
    var info = stat()
    guard lstat(dcim.path, &info) == 0 else {
        if errno == ENOENT { throw fault("卷根目录没有 DCIM 文件夹") }
        throw fault("无法访问 DCIM · " + String(cString: strerror(errno)))
    }
    guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == dev else { throw fault("DCIM 必须是同一卷上的真实文件夹") }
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
    #if LUMA2
    var readback: BackupReadback?
    var mount: (String) -> OriginalMount? = OriginalMount.read
    var available: (URL) -> Int64? = RatedDownloads.available
    #endif
    var checkMount: () throws -> Void = {}
    var checkAutomaticFolder: ((URL) throws -> Void)?
    var reserveDownload: ((URL, Int64) throws -> Void)?
}

func checkCard(_ source: String, _ id: String?, _ volumes: TransferVolumes = TransferVolumes()) throws {
    let parent = dir(source).deletingLastPathComponent()
    let sony = source.hasSuffix("/M4ROOT/CLIP")
    let volume = sony ? parent.deletingLastPathComponent() : parent
    guard let id, volumes.identifyCard(volume) == id else {
        throw fault("请连接原存储卡，再重试")
    }
    if sony {
        let device = try volumeDevice(volume)
        guard try volumeDevice(parent) == device, try volumeDevice(dir(source)) == device else { throw fault("视频目录不在原卡上") }
    } else if source != volume.path + "/DCIM" {
        throw fault("请连接原存储卡，再重试")
    }
}

extension Browser {
    func retryTransfer(_ task: TransferJob) {
        var job = task
        let count = job.videosNeedingDates.count
        if count > 0 {
            let panel = NSAlert()
            panel.messageText = "核对 \(count) 段视频的归档日期"
            panel.informativeText = "仅应用于待核对的开录日期。留空沿用上一次选择，原始元数据不变。"
            let options = VideoArchiveOptions()
            panel.accessoryView = options
            panel.addButton(withTitle: "重试")
            panel.addButton(withTitle: "取消")
            guard panel.runModal() == .alertFirstButtonReturn else { return }
            do { job.assignVideoDates(try options.selection()) }
            catch { alert("归档日无效", error.localizedDescription); return }
        }
        enqueue(job)
    }

    #if LUMA2
    func watchCards() { cardPanel.watch() }
    func findCards(manual: Bool) { cardPanel.open() }
    #else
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
        a.messageText = "从「\(volume.lastPathComponent)」导入照片和视频？"
        a.informativeText = "将 DCIM 中的照片和视频按拍摄日期存入 \(target.path)。视频归入当天的 video 文件夹。清卡需手动操作，保留视频和伴随文件。"
        let options = VideoArchiveOptions()
        a.accessoryView = options
        a.addButton(withTitle: "导入到 Mac")
        a.addButton(withTitle: "稍后")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let video: VideoArchive
        do { video = try options.selection() }
        catch { alert("归档日无效", error.localizedDescription); return }
        let destination = target.path
        toast("正在扫描存储卡…")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let task = try TransferJob.cardImport(source: source, destination: destination, cardID: id, video: video)
                DispatchQueue.main.async { self.enqueue(task) }
            } catch { DispatchQueue.main.async { self.alert("无法读取存储卡", error.localizedDescription) } }
        }
    }
    #endif
}

// The two optional decisions apply only to this batch. Leaving them unset
// keeps an uncertain date in review without substituting this Mac's timezone.
final class VideoArchiveOptions: NSView {
    private let zone = NSPopUpButton(frame: R(x: 163, y: 33, width: 266, height: 28))
    private let fallback = NSTextField(frame: R(x: 165, y: 4, width: 261, height: 24))

    init() {
        super.init(frame: R(x: 0, y: 0, width: 432, height: 64))
        zone.addItem(withTitle: "未指定 · 待核对")
        zone.addItems(withTitles: ["UTC"] + TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" })
        fallback.placeholderString = "指定归档日 YYYY-MM-DD · 可选"
        for (label, field) in [("仅有 UTC 的视频时区", zone as NSView), ("视频时间缺失或异常", fallback)] {
            let title = NSTextField(labelWithString: label)
            title.frame = R(x: 3, y: field.frame.midY - 10, width: 160, height: 20)
            addSubview(title)
            addSubview(field)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func selection() throws -> VideoArchive {
        let date = fallback.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard date.isEmpty || canonicalDate(date) == date else { throw fault("请按 YYYY-MM-DD 填写有效日期，或留空待核对。") }
        return VideoArchive(timeZone: zone.titleOfSelectedItem.flatMap(TimeZone.init(identifier:)),
                            fallbackDay: date.isEmpty ? nil : date)
    }
}
