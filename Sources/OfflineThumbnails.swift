#if LUMA2
import AppKit

// The frame identifies a display tile across folders and re-pairings. Never
// key these by filename, or use a thumbnail as an original or AI input.
final class OfflineThumbnails {
    static let directory = support.appendingPathComponent("Thumbnails", isDirectory: true)
    static func file(_ frame: String) -> URL {
        directory.appendingPathComponent(hashName(frame) + ".jpg", isDirectory: false)
    }

    private var cursor: String?
    private var active: StopFlag?
    private(set) var progress = ""
    var running: Bool { active != nil }

    func cancel() {
        active?.stop()
        active = nil
        progress = ""
        cursor = nil
    }

    // Separate from the permission poll so a long initial fill never delays
    // ratings, a new inventory, or revocation. Atomic files are the resume point.
    func resume(_ client: Browser, snapshot: SharedSnapshot, token: String, peer: MacRatingDevice) {
        let state = snapshot.state
        guard state.root == client.root, cursor != state.cursor else { return }
        cancel()
        cursor = state.cursor
        let flag = client.holds.flag(.thumbnail)
        active = flag
        progress = "核对离线缩略图"
        let database = client.db.url, pairing = client.ratingPeer
        let folder = client.folderPath.isEmpty ? client.current?.folder : client.priorityFolder(under: client.root)
        let selected = client.current?.frameVersion
        DispatchQueue.global(qos: .background).async { [weak self, weak client] in
            var finished = false, revoked = false, issue = ""
            defer {
                DispatchQueue.main.async {
                    guard let self, self.active === flag else { return }
                    self.active = nil
                    self.progress = issue
                    if !finished { self.cursor = nil }
                    if revoked { client?.resumePairedLibrary() }
                    client?.needsDisplay = true
                }
            }
            do {
                let store = try SharedLibrary(database)
                try fm.createDirectory(at: Self.directory, withIntermediateDirectories: true)
                let visible = RecycledCopies(directory: database.deletingLastPathComponent()).visible(snapshot.photos)
                var seen = Set<String>()
                var targets = [[Shot](), [Shot](), [Shot]()]
                for shot in visible {
                    try flag.checkpoint()
                    guard let frame = shot.frameVersion, shot.sharedRevision != nil, seen.insert(frame).inserted else { continue }
                    let preferred = folder.map { shot.folder == $0 || shot.folder.hasPrefix($0 + "/") } ?? false
                    targets[frame == selected ? 0 : preferred ? 1 : 2].append(shot)
                }
                var count = 0
                let total = seen.count
                var missing = [Int: String]()
                func verify() throws {
                    try flag.checkpoint()
                    guard try pairing()?.pairingID == peer.pairingID,
                          try store.checkpoint()?.cursor == state.cursor,
                          let policy = try store.protection(), !policy.pending, policy.page?.token == token,
                          policy.revokedPairing == nil else { throw CancellationError() }
                }
                func fetch() throws {
                    try verify()
                    let reply = try peer.call("library.thumbnails", [
                        "token": token, "inventory": state.cursor, "revisions": missing.keys.sorted()
                    ])
                    try verify()
                    guard reply["state"] as? String == "ok", let tiles = reply["tiles"] as? [String: String]
                    else { throw SharedResultFailure.changed }
                    var saved = Set<String>()
                    for (revision, frame) in missing {
                        guard let encoded = tiles[String(revision)], let jpeg = Data(base64Encoded: encoded),
                              let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                              CGImageSourceGetType(source) as String? == "public.jpeg",
                              decode(source, 480) != nil else { continue }
                        try jpeg.write(to: Self.file(frame), options: .atomic)
                        saved.insert(frame)
                    }
                    count += saved.count
                    let frames = saved
                    let message = "离线缩略图 \(count) / \(total)"
                    DispatchQueue.main.async {
                        guard self?.active === flag else { return }
                        self?.progress = message
                        client?.pipe.receivedThumbnails(frames)
                    }
                    missing.removeAll(keepingCapacity: true)
                }
                for shot in targets.joined() {
                    try flag.checkpoint()
                    guard let frame = shot.frameVersion, let revision = shot.sharedRevision else { continue }
                    if fm.fileExists(atPath: Self.file(frame).path) { count += 1; continue }
                    missing[revision] = frame
                    if missing.count == 8 { try fetch() }
                }
                if !missing.isEmpty { try fetch() }
                finished = count == total
                if !finished { issue = "离线缩略图 \(count) / \(total) · 待重试" }
            } catch DeviceFailure.unauthorized { revoked = true }
            catch is CancellationError { return }
            catch { issue = "离线缩略图待重试 · " + error.localizedDescription }
        }
    }
}
#endif
