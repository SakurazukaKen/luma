#if LUMA2
import Foundation

// A read-only preview. A match describes the actual members compared, not
// a job ID, a Lightroom entry, or a promise that a mount will still exist.
struct CardReview {
    enum Status: String {
        case fresh = "待导入", mac = "Mac 已有", nas = "NAS 已有"
        case offline = "NAS 待核验", partial = "副本不完整", review = "待核对"
        var canClear: Bool { self == .mac || self == .nas }
        var canImport: Bool { self == .fresh || self == .offline }
    }
    struct Member {
        let name: String
        let stamp: FileStamp
        let copy: URL
        let retained: FileStamp
        let sample: Data
    }
    struct Row: Identifiable {
        let shot: Shot
        let day: String?
        let size: Int64
        let stamps: [String: FileStamp]
        var status: Status = .fresh
        var members = [Member]()
        var id: String { shot.id }
    }
    struct Network {
        let root: String
        let service: String
        func available(_ volumes: TransferVolumes) -> Bool {
            guard let mount = volumes.mount(root), case .smb = mount else { return false }
            return OriginalMount.matches(mount, service: service, path: root)
        }
    }
    let volume: URL
    let cardID: String
    let rows: [Row]
    let movies: [BatchInput]
    let network: Network?
    let warnings: [String]

    static func scan(_ volume: URL, roots: [String], remote: [Shot] = [], network: Network? = nil,
                     volumes: TransferVolumes = TransferVolumes(), flag: StopFlag = StopFlag(),
                     progress: (String) -> Void = { _ in }) throws -> Self {
        guard let id = volumes.identifyCard(volume) else { throw fault("请重新连接原存储卡") }
        let source = volume.appendingPathComponent("DCIM", isDirectory: true)
        let device = try volumeDevice(source)
        let rows = try cardListing(source.path, videos: true, flag: flag)
        let photos = assemble(rows, root: source.path)
        var videos = VideoArchive().groups(rows, root: source.path)
        let clip = volume.appendingPathComponent("M4ROOT/CLIP", isDirectory: true)
        if (try? volumeDevice(clip.deletingLastPathComponent())) == device, (try? volumeDevice(clip)) == device {
            let names = try photoFolderContents(clip.path, pinned: true, videos: true, cancelled: { flag.value }).files
            let clips = VideoArchive().groups([[""] + names], root: clip.path)
            videos.items += clips.items
            videos.review += clips.review
        }
        guard !photos.isEmpty || !videos.items.isEmpty else { throw fault("卡上没有可导入的照片或视频") }
        progress("找到 \(photos.count) 组照片 · 正在查找已有副本")
        var index = CardCandidates()
        var warnings = [String]()
        if !videos.review.isEmpty { warnings.append("\(videos.review.count) 个视频伴随文件归属待核对，保留原位") }
        for root in Set(roots) where !root.isEmpty && !isRecyclePath(root) {
            try flag.checkpoint()
            do {
                guard try volumes.outsideCard(device, dir(root)),
                      try dir(root).resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else { continue }
                let local = try cardListing(root, videos: false, flag: flag)
                for shot in assemble(local, root: root) { index.add(shot, remote: false) }
            } catch { warnings.append("未能检查 " + root) }
        }
        for shot in remote { index.add(shot, remote: true) }
        let online = network.flatMap { $0.available(volumes) ? $0 : nil }
        var result = [Row]()
        var last = Date.distantPast
        for shot in photos {
            try flag.checkpoint()
            if Date().timeIntervalSince(last) > 0.15 {
                last = Date()
                progress("正在查重 · \(result.count) / \(photos.count) 组")
            }
            let row = autoreleasepool { () -> Row in
                do {
                    let stamps = try cardStamps(shot)
                    guard shot.validTransferGroup, stamps.values.allSatisfy({ $0.device == device }) else { throw fault("原卡文件不符") }
                    let date = cardCapture(shot)
                    var entry = Row(shot: shot, day: date.flatMap { canonicalDate(String($0.prefix(10))) },
                                    size: stamps.values.reduce(0) { $0 + $1.size }, stamps: stamps)
                    index.match(&entry, captured: date, online: online, volumes: volumes)
                    return entry
                } catch { return Row(shot: shot, day: nil, size: 0, stamps: [:], status: .review) }
            }
            result.append(row)
        }
        try flag.checkpoint()
        try checkCard(source.path, id, volumes)
        return Self(volume: volume, cardID: id, rows: result, movies: videos.items, network: online, warnings: warnings)
    }
}

private func cardListing(_ path: String, videos: Bool, flag: StopFlag) throws -> Snapshot {
    try scan(path, videos: videos, pinned: true, progress: { _ in }, cancelled: { flag.value })
}

private func cardStamps(_ shot: Shot) throws -> [String: FileStamp] {
    var result = [String: FileStamp]()
    for name in shot.files { result[name] = try FileStamp.read(file(shot.path(name))) }
    return result
}

// Sony ARW stores DateTimeOriginal in a TIFF ExifIFD near the start. Bound
// every offset to the short read and fall back to ImageIO for other layouts.
private func sonyCapture(_ url: URL) -> String? {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var bytes = [UInt8](repeating: 0, count: 8192)
    let count = read(fd, &bytes, 8192)
    guard count >= 8, bytes.prefix(4).elementsEqual([73,73,42,0]) else { return nil }
    func word(_ pos: Int) -> Int { Int(bytes[pos]) + (Int(bytes[pos+1]) << 8) }
    func offset(_ pos: Int) -> Int { word(pos) + (word(pos+2) << 16) }
    func field(_ start: Int, _ tag: Int, _ type: Int, _ length: Int) -> Int? {
        guard start + 2 <= count else { return nil }
        let end = start + 2 + word(start) * 12
        guard end <= count else { return nil }
        for pos in stride(from: start + 2, to: end, by: 12) where word(pos) == tag {
            guard word(pos+2) == type, offset(pos+4) == length else { return nil }
            return offset(pos+8)
        }
        return nil
    }
    guard let exif = field(offset(4), 0x8769, 4, 1), let date = field(exif, 0x9003, 2, 20),
          date + 20 <= count, bytes[date+19] == 0 else { return nil }
    let value = String(decoding: bytes[date..<(date+19)], as: UTF8.self)
    return canonicalDate(String(value.prefix(10))) != nil ? value : nil
}

private func cardCapture(_ photo: Shot) -> String? {
    for name in [photo.main, photo.paired ? photo.jpg : nil].compactMap({ $0 }) {
        let url = file(photo.path(name))
        if ext(name) == "arw", let value = sonyCapture(url) { return value }
        if let capture = Capture.read(url), capture.day != nil { return capture.captured }
    }
    return nil
}

private struct CardCandidates {
    struct Candidate {
        let shot: Shot
        let jpgSize: Int64?
    }
    var local = [Int64: [Candidate]]()
    var shared = [Int64: [Shot]]()
    mutating func add(_ shot: Shot, remote: Bool) {
        guard !isRecyclePath(shot.folder), shot.validTransferGroup else { return }
        if remote {
            if let size = shot.evidence?.sharedSize { shared[size, default: []].append(shot) }
        } else if let size = try? FileStamp.read(file(shot.path(shot.main))).size {
            let jpgSize = shot.jpg.flatMap { try? FileStamp.read(file(shot.path($0))).size }
            local[size, default: []].append(Candidate(shot: shot, jpgSize: jpgSize))
        }
    }

    func match(_ entry: inout CardReview.Row, captured: String?, online: CardReview.Network?, volumes: TransferVolumes) {
        let shot = entry.shot
        guard let main = entry.stamps[shot.main] else { entry.status = .review; return }
        var samples = [String: Data]()
        func compare(_ other: Shot, stamps: [String: FileStamp]) throws -> [CardReview.Member]? {
            let names = Dictionary(grouping: other.files, by: ext)
            var members = [CardReview.Member]()
            for name in [shot.main] + shot.files.filter({ $0 != shot.main }) {
                guard let possible = names[ext(name)], possible.count == 1, let match = possible.first,
                      let stamp = stamps[name] else { return name == shot.main ? nil : [] }
                let copy = file(other.path(match))
                let retained = try FileStamp.read(copy)
                guard retained.size == stamp.size, try volumes.outsideCard(main.device, copy) else {
                    return name == shot.main ? nil : []
                }
                let digest = try samples[name] ?? fileSample(file(shot.path(name)), stamp: stamp)
                samples[name] = digest
                guard try fileSample(copy, stamp: retained) == digest else { return name == shot.main ? nil : [] }
                members.append(.init(name: name, stamp: stamp, copy: copy, retained: retained, sample: digest))
            }
            guard Set(members.map { $0.copy.path }).count == shot.files.count else { return [] }
            let receipt = dir(other.folder).appendingPathComponent(TransferReceipt.name(other.stem))
            guard try TransferReceipt.read(receipt)?.complete != false else { return [] }
            return members
        }
        let jpg = shot.jpg.flatMap { entry.stamps[$0]?.size }
        for candidate in local[main.size] ?? [] {
            let other = candidate.shot
            guard ext(other.main) == ext(shot.main),
                  other.stem.lowercased() == shot.stem.lowercased() || candidate.jpgSize == nil || jpg == nil || candidate.jpgSize == jpg
            else { continue }
            do {
                guard let members = try compare(other, stamps: entry.stamps) else { continue }
                if members.isEmpty { entry.status = .partial; continue }
                entry.status = .mac
                entry.members = members
                return
            } catch { entry.status = .review }
        }
        let time = captured.map { String($0.filter(\.isNumber).prefix(14)) }
        for other in shared[main.size] ?? [] {
            guard ext(other.main) == ext(shot.main) else { continue }
            let sameName = other.stem.lowercased() == shot.stem.lowercased()
            if let time, let otherTime = other.capture?.captured {
                guard String(otherTime.filter(\.isNumber).prefix(14)) == time else { continue }
            } else {
                guard sameName, entry.day == nil || other.indexedCaptureDay == nil || entry.day == other.indexedCaptureDay else { continue }
            }
            guard let online, other.folder == online.root || other.folder.hasPrefix(online.root + "/") else {
                if entry.status == .fresh { entry.status = shot.paired && other.jpg == nil ? .partial : .offline }
                continue
            }
            do {
                guard let members = try compare(other, stamps: entry.stamps) else { continue }
                if members.isEmpty { entry.status = .partial; continue }
                entry.status = .nas
                entry.members = members
                return
            } catch { if entry.status == .fresh { entry.status = .offline } }
        }
    }
}
#endif
