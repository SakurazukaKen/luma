#if LUMA2
import Foundation

// Inspect each target directory once. A selected subtree may not include
// its destination, so also account for groups outside the scan itself.
struct PathConflicts {
    private let request: StopFlag
    private var hashes = [URL: Data]()
    private var originals = [Int64: [URL]]()
    private var reserved = [String: [URL]]()
    private var markers = Set<String>()

    init(_ request: StopFlag) { self.request = request }

    mutating func resolve(_ items: inout [PathSuggestion]) throws {
        let moving = items.indices.filter { items[$0].safe }
        for (folder, indices) in Dictionary(grouping: moving, by: { items[$0].destination! }) {
            try request.checkpoint()
            do { try inspect(folder) }
            catch {
                for index in indices { items[index].category = .conflict }
                continue
            }
            for index in indices {
                try request.checkpoint()
                do { try reserve(&items[index]) }
                catch { items[index].category = .conflict }
            }
        }
        try request.checkpoint()
    }

    private mutating func inspect(_ folder: URL) throws {
        originals.removeAll()
        reserved.removeAll()
        markers.removeAll()
        hashes.removeAll()
        let fd = open(safeParentPath(folder.path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return }
            throw fault("无法检查归档目录")
        }
        defer { close(fd) }
        for name in try fm.contentsOfDirectory(atPath: folder.path) {
            try request.checkpoint()
            if name.hasPrefix(".luma-transfer-") { markers.insert(name) }
            if name.hasPrefix(".") { continue }
            let type = ext(name)
            let primary = otherTypes.contains(type) || rawTypes.contains(type) || VideoArchive.formats.contains(type)
            guard primary || type == "acr" || type == "xmp" || VideoArchive.companions.contains(type) else { continue }
            let url = folder.appendingPathComponent(name, isDirectory: false)
            let stem = VideoArchive.stem(name)
            reserved[stem, default: []].append(url)
            if VideoArchive.companions.contains(type), VideoArchive.formats.contains(ext(stem)) {
                reserved[VideoArchive.stem(stem), default: []].append(url)
            }
            if primary, let stamp = try? FileStamp.read(url) { originals[stamp.size, default: []].append(url) }
        }
    }

    private mutating func digest(_ url: URL) throws -> Data {
        if let known = hashes[url] { return known }
        let hash = try streamHash(url, traffic: { _, _ in try request.checkpoint() })
        hashes[url] = hash
        return hash
    }

    private mutating func reserve(_ item: inout PathSuggestion) throws {
        guard var group = item.group, group.photo.validTransferGroup else { throw fault("分组待核对") }
        let photo = group.photo
        let original = file(photo.path(photo.transferName!))
        if let receipt = item.checkedVideoReceipt { hashes[original] = receipt.sha256[photo.main] }
        let size = try FileStamp.read(original).size
        let key = photo.stem.lowercased()
        let occupied = reserved[key] ?? []
        for existing in originals[size] ?? [] {
            if try digest(original) == digest(existing) {
                item.category = .duplicate
                return
            }
        }
        if !occupied.isEmpty {
            // A lone sidecar, another format or a changed group cannot
            // establish that these are two different originals.
            guard let existing = occupied.first(where: { ext($0.lastPathComponent) == ext(original.lastPathComponent) }),
                  (try? FileStamp.read(existing)) != nil else { throw fault("目标归属待核对") }
            group.outputStem = BatchInput.disambiguate(photo.stem, digest: try digest(original))
        }
        let proposed = group.destinationStem.lowercased()
        guard reserved[proposed] == nil, !markers.contains(TransferReceipt.name(proposed)) else {
            throw fault("归档位置已占用")
        }
        item.group = group
        reserved[proposed] = item.files
        originals[size, default: []].append(original)
    }
}
#endif
