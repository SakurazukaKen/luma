import AVFoundation
import Foundation

// Transfer-only groups never enter the photo index, ratings or AI queues.
struct VideoArchive: Codable {
    static let formats: Set<String> = ["mp4", "mov", "m4v", "avi", "mkv", "mts", "m2ts", "mxf", "mpg"]
    static let companions: Set<String> = ["xml", "thm", "lrv", "srt"]
    static let dateIssue = "视频开录日期待核对"
    var timeZone: TimeZone?
    var fallbackDay: String?

    // Called on the transfer or path-planning worker. QuickTime's raw string
    // retains the camera offset that the normalized creationDate loses.
    func captureDay(of url: URL) -> String? {
        let ready = DispatchSemaphore(value: 0)
        var day: String?
        let read = Task.detached {
            defer { ready.signal() }
            let asset = AVURLAsset(url: url)
            let metadata = try? await asset.load(.metadata)
            let original = metadata?.first { $0.identifier == .quickTimeMetadataCreationDate }
                ?? metadata?.first { $0.commonKey == .commonKeyCreationDate }
            let start: Date?
            let zone = timeZone
            if let original, let raw = try? await original.load(.stringValue) {
                let date = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let parser = ISO8601DateFormatter()
                if date.contains(".") { parser.formatOptions.insert(.withFractionalSeconds) }
                start = parser.date(from: date)
                if !date.hasSuffix("Z"), !date.hasSuffix("+0000"), !date.hasSuffix("+00:00"),
                   let start, Self.plausible(start) {
                    day = canonicalDate(String(date.prefix(10)))
                    return
                }
            } else {
                let creation = try? await asset.load(.creationDate)
                start = try? await creation?.load(.dateValue)
            }
            guard let start, Self.plausible(start) else {
                day = fallbackDay.flatMap(canonicalDate)
                return
            }
            guard let zone else { return }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let d = calendar.dateComponents([.year, .month, .day], from: start)
            day = String(format: "%04d-%02d-%02d", d.year!, d.month!, d.day!)
        }
        guard ready.wait(timeout: .now() + 15) == .success else { read.cancel(); return nil }
        return day
    }

    private static func plausible(_ date: Date) -> Bool {
        // Reject uninitialized QuickTime/Unix epochs and future camera clocks.
        date.timeIntervalSince1970 > 0 && date.timeIntervalSinceNow < 86400
    }

    static func stem(_ name: String) -> String { (name as NSString).deletingPathExtension.lowercased() }

    // An extension-qualified companion can disambiguate two same-stem
    // originals. A bare stem must identify exactly one original in this folder.
    static func ownership(_ files: [String]) -> (members: [String: [String]], review: [String]) {
        var owners = [String: [String]]()
        var members = [String: [String]]()
        var review = [String]()
        for name in files where !name.hasPrefix(".") {
            let type = ext(name)
            if formats.contains(type) {
                members[name] = [name]
                owners[name.lowercased(), default: []].append(name)
            } else if !rawTypes.contains(type) && !otherTypes.contains(type) { continue }
            owners[stem(name), default: []].append(name)
        }
        for name in files.sorted() where !name.hasPrefix(".") && companions.contains(ext(name)) {
            guard let candidates = owners[stem(name)], candidates.count == 1,
                  let owner = candidates.first, members[owner] != nil else { review.append(name); continue }
            members[owner]?.append(name)
        }
        return (members, review)
    }

    func groups(_ rows: Snapshot, root: String) -> (items: [BatchInput], review: [String]) {
        var items = [BatchInput]()
        var review = [String]()
        for row in rows {
            guard let relative = row.first else { continue }
            let folder = relative.isEmpty ? root : root + "/" + relative
            let ownership = Self.ownership(Array(row.dropFirst()))
            review += ownership.review.map { folder + "/" + $0 }
            for (name, files) in ownership.members.sorted(by: { $0.key < $1.key }) {
                let shot = Shot(folder: folder, stem: (name as NSString).deletingPathExtension,
                                files: files, raw: nil, jpg: nil,
                                id: "video:" + folder + "/" + name, format: ext(name).uppercased(), date: "")
                items.append(BatchInput(photo: shot, rating: 0, video: self))
            }
        }
        return (items, review)
    }
}

extension Shot {
    var isVideo: Bool { files.first.map { VideoArchive.formats.contains(ext($0)) } == true }
    var transferName: String? { isVideo ? files.first : photoName }

    func validTransferMember(_ name: String, stem: String) -> Bool {
        guard isVideo else { return validMember(name, stem: stem) }
        return !name.hasPrefix(".") && !name.contains("/") && !name.utf8.contains(0) &&
            ((VideoArchive.stem(name) == stem.lowercased() && VideoArchive.formats.contains(ext(name))) ||
             (VideoArchive.companions.contains(ext(name)) &&
              [stem.lowercased(), stem.lowercased() + "." + ext(main)].contains(VideoArchive.stem(name))))
    }

    var validTransferGroup: Bool {
        guard !files.isEmpty, !isRecyclePath(folder), transferName != nil,
              files.allSatisfy({ validTransferMember($0, stem: stem) }) else { return false }
        if isVideo {
            return id == "video:" + path(main) && raw == nil && jpg == nil &&
                files.dropFirst().allSatisfy { VideoArchive.companions.contains(ext($0)) }
        }
        return id == folder + "/" + stem.lowercased() && [raw, jpg].compactMap { $0 }.allSatisfy(files.contains)
    }
}

extension TransferJob {
    var videosNeedingDates: [Int] {
        items.indices.filter { items[$0].photo.isVideo && failures[items[$0].photo.id]?.hasPrefix(VideoArchive.dateIssue) == true }
    }

    mutating func assignVideoDates(_ options: VideoArchive) {
        for index in videosNeedingDates {
            if let zone = options.timeZone { items[index].video?.timeZone = zone }
            if let day = options.fallbackDay { items[index].video?.fallbackDay = day }
        }
    }

    static func fullBackup(source: String, destination: String, photos: [BatchInput], catalog: URL? = nil,
                           video: VideoArchive = VideoArchive()) throws -> Self {
        let rows = try scan(source, videos: true, progress: { _ in }, cancelled: { false })
        var videos = video.groups(rows, root: source)
        for i in videos.items.indices {
            let shot = videos.items[i].photo
            let marker = dir(shot.folder).appendingPathComponent(TransferReceipt.name(shot.stem))
            guard let prior = try TransferReceipt.read(marker), prior.complete,
                  let day = prior.videoDay.flatMap(canonicalDate), let digest = prior.sha256[shot.main] else { continue }
            // A matching name alone cannot carry a user decision to another
            // movie. StagedGroup validates this digest during the write pass.
            var verified = shot
            verified.sharedDigests = [shot.main: digest.base64EncodedString()]
            videos.items[i] = BatchInput(photo: verified, rating: 0, catalogDate: day, video: video)
        }
        guard !photos.isEmpty || !videos.items.isEmpty else {
            throw fault(videos.review.isEmpty ? "范围内没有照片或视频" : "伴随文件归属待核对\n" + videos.review.joined(separator: "\n"))
        }
        return Self(route: .backup, source: source, destination: destination, items: photos + videos.items,
                    catalog: catalog, reviewFiles: videos.review)
    }

    static func cardImport(source: String, destination: String, cardID: String,
                           video: VideoArchive = VideoArchive(), volumes: TransferVolumes = TransferVolumes()) throws -> Self {
        try checkCard(source, cardID, volumes)
        let rows = try scan(source, videos: true, progress: { _ in }, cancelled: { false })
        let videos = video.groups(rows, root: source)
        let items = assemble(rows, root: source).map { BatchInput(photo: $0, rating: 0) } + videos.items
        guard !items.isEmpty else {
            throw fault(videos.review.isEmpty ? "没有可导入的照片或视频" : "伴随文件归属待核对\n" + videos.review.joined(separator: "\n"))
        }
        return Self(route: .card, source: source, destination: destination, items: items, cardID: cardID, reviewFiles: videos.review)
    }
}
