#if LUMA2
import Foundation

// Keep the approved frame set fixed for a pass. A rescan is a reason to
// compare versions, not evidence that a user edited a photo.
final class SharedAnalysisScope {
    let photos: [Shot]
    let corrections: PhotoCorrections
    let exclusions: Set<String>
    private let root: String
    private let target: URL
    private let readOnly: Set<String>
    private let roots: Set<String>
    private var generation: UUID

    init(_ browser: Browser) {
        roots = Set(LibrarySettings().localRoots)
        photos = browser.mac.photos
        corrections = browser.db.identities.corrections
        exclusions = browser.localAIExcluded
        generation = browser.macGeneration
        root = browser.root
        target = browser.target
        readOnly = browser.mac.previousOnly
    }

    // Called on the browser queue. A changed set of approvals always wins.
    func matches(_ browser: Browser, root expected: String) -> Bool {
        guard root == expected, browser.root == root, browser.target == target,
              browser.localAIExcluded == exclusions, !browser.clearingAnalysis,
              browser.db.identities.corrections.events.count == corrections.events.count else { return false }
        if generation == browser.macGeneration { return true }
        guard roots == Set(LibrarySettings().localRoots) else { return false }
        // loadMac swaps in a complete snapshot on main. Until then, the
        // previous one is still current. Check the new array only once.
        if browser.macLoading { return true }
        let current = Dictionary(browser.mac.photos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for prior in photos {
            guard let live = current[prior.id], readOnly.contains(prior.id) == browser.mac.previousOnly.contains(prior.id),
                  prior.files == live.files, prior.inheritedAIExclusion == live.inheritedAIExclusion else { return false }
            if let frame = prior.frameVersion, frame == live.frameVersion { continue }
            guard prior.frameVersion == nil, live.frameVersion == nil,
                  prior.browseVersion == live.browseVersion else { return false }
        }
        generation = browser.macGeneration
        return true
    }
}

// Recycle manifests are installed by exclusive create or atomic rename.
// Rebuild the projection on directory changes, never once per face or page.
final class RecycleSnapshot {
    private struct Revision: Equatable {
        let device: Int32, inode: UInt64, seconds: Int, nanos: Int
        init?(_ folder: URL) {
            var info = stat()
            if lstat(folder.path, &info) != 0 {
                guard errno == ENOENT else { return nil }
                info = stat()
            } else if info.st_mode & S_IFMT != S_IFDIR { return nil }
            device = info.st_dev
            inode = info.st_ino
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }
    private let directory: URL
    private let folders: [URL]
    private var revision: [Revision]?
    private var cached: RecycledCopies?
    private(set) var reads = 0

    init(_ directory: URL) {
        self.directory = directory
        folders = ["Recycle", "Recycle/Restored", "Recycle/Deleted"].map { directory.appendingPathComponent($0) }
    }

    func current() throws -> RecycledCopies {
        let next = folders.compactMap(Revision.init)
        guard next.count == folders.count else { throw SharedResultFailure.inventory }
        if revision == next, let cached { return cached }
        let value = RecycledCopies(directory: directory)
        guard next == folders.compactMap(Revision.init) else { throw SharedResultFailure.inventory }
        reads += 1
        revision = next
        cached = value
        return value
    }
}

// One instance per exchange worker. Replace only the inventory cursor on
// outgoing requests. Never alter the server's independent page/receipt cursor.
final class ExchangeCheckpoint: LibraryDevice {
    let peer: LibraryDevice
    var serviceID: String { peer.serviceID }
    private let store: SharedLibrary
    private let initial: SharedSnapshot
    private let policy: SharedProtection
    private let recycle: RecycleSnapshot
    private var checkedRevision = 0
    private var cursor: String

    init(_ store: SharedLibrary, peer: LibraryDevice, snapshot: SharedSnapshot, policy: SharedProtection) {
        self.store = store
        self.peer = peer
        initial = snapshot
        self.policy = policy
        cursor = snapshot.state.cursor
        recycle = RecycleSnapshot(store.policyURL.deletingLastPathComponent())
    }

    @discardableResult
    func check() throws -> LibraryCheckpoint {
        guard let current = try store.checkpoint(), current.complete, current.protected == true,
              current.revoked != true, current.root == initial.state.root, current.ratingService == serviceID,
              current.excluded == initial.state.excluded,
              let live = try store.protection(), live.service == serviceID, live.root == current.root,
              !live.pending, live.revokedPairing == nil, live.quarantineToken == nil,
              let token = live.page?.token, token == policy.page?.token else { throw SharedResultFailure.inventory }
        if store.inventory == .shared {
            let records = try recycle.current()
            if checkedRevision != recycle.reads {
                guard !live.hasLocalChanges(directory: store.policyURL.deletingLastPathComponent(), recycled: records) else {
                    throw SharedResultFailure.inventory
                }
                checkedRevision = recycle.reads
            }
        }
        if current.cursor != cursor {
            // No directory enumeration or image reads. Ignore additions until
            // the next pass, never use a deleted, replaced or excluded frame.
            guard let fresh = try store.snapshot(root: current.root), fresh.state.cursor == current.cursor,
                  fresh.state.revoked != true else { throw SharedResultFailure.inventory }
            let byID = Dictionary(uniqueKeysWithValues: fresh.photos.map { ($0.id, $0) })
            for prior in initial.photos {
                guard let photo = byID[prior.id], photo.frameVersion == prior.frameVersion,
                      photo.sharedDigests == prior.sharedDigests, photo.sharedRevision == prior.sharedRevision,
                      photo.inheritedAIExclusion == prior.inheritedAIExclusion else { throw SharedResultFailure.inventory }
            }
            cursor = current.cursor
        }
        return current
    }

    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        var request = payload
        if request["inventory"] != nil { request["inventory"] = cursor }
        return try peer.call(operation, request)
    }
}
#endif
