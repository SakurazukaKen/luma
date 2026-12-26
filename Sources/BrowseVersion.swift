#if LUMA2
import Foundation

// A local preview/rating key only. Never use it as a content digest or as
// evidence for a transfer, shared edit, analysis input or removal.
struct BrowseVersion: Codable, Equatable {
    struct Member: Codable, Equatable {
        let stamp: FileStamp
        let seconds: Int
        let nanos: Int

        init?(_ info: stat) {
            guard let stamp = try? FileStamp(info) else { return nil }
            self.stamp = stamp
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }

        init?(_ proof: PhotoEvidence) {
            guard let stamp = proof.stamp else { return nil }
            self.stamp = stamp
            seconds = proof.changeSeconds
            nanos = proof.changeNanos
        }

        func matches(_ proof: PhotoEvidence) -> Bool {
            stamp == proof.stamp && seconds == proof.changeSeconds && nanos == proof.changeNanos
        }

        // macOS smbfs may initially substitute mtime for ctime, then
        // expose the server's ctime on opening this member for reading.
        private var provisionalChangeTime: Bool { seconds == stamp.seconds && nanos == stamp.nanos }

        func sameSMBRead(as live: Self) -> Bool {
            self == live || (stamp == live.stamp && (provisionalChangeTime || live.provisionalChangeTime))
        }

        var token: String {
            "\(stamp.device):\(stamp.inode):\(stamp.size):\(stamp.seconds):\(stamp.nanos):\(stamp.birth):\(stamp.birthNanos):\(seconds):\(nanos)"
        }
    }

    let key: String
    private(set) var primary: Member
    private(set) var jpeg: Member?
    // A directory can rediscover a previously rated SMB file before its
    // actual change time is available. A hint can display the old rating
    // and reject a mismatch, never establish evidence for a new action.
    struct RatingHint: Equatable {
        let digest: String
        let jpeg: String?

        init(_ proof: PhotoEvidence, for shot: Shot) {
            digest = proof.digest
            jpeg = shot.paired ? shot.jpg.flatMap { proof.companions?[$0]?.digest } : nil
        }
    }
    fileprivate(set) var ratingHint: RatingHint?
    // Display only, for this in-memory shot after an SMB action. Never
    // persist the exception or apply it to evidence and journal matching.
    private var smbPreviewFrame: String?
    private enum CodingKeys: String, CodingKey { case key, primary, jpeg }

    init(_ shot: Shot, primary: Member, jpeg: Member?) {
        self.primary = primary
        self.jpeg = jpeg
        let names = [BrowseDirectory.pinnedPath(shot.folder), shot.main, shot.jpg ?? "", primary.token, jpeg?.token ?? ""]
        key = "local:" + hashName(names.joined(separator: "\0"))
    }

    fileprivate func sameSMBRead(as live: Self) -> Bool {
        guard primary.sameSMBRead(as: live.primary) else { return false }
        if let jpeg, let current = live.jpeg { return jpeg.sameSMBRead(as: current) }
        return jpeg == live.jpeg
    }

    private func sameFiles(as other: Self) -> Bool {
        primary.stamp == other.primary.stamp && jpeg?.stamp == other.jpeg?.stamp
    }

    func verifiedPreview(_ shot: Shot, live: Self) -> Bool {
        guard let smbPreviewFrame else { return false }
        return shot.frameVersion == smbPreviewFrame && sameFiles(as: live)
    }

    func matches(_ shot: Shot, onSMB: (String) -> Bool = BrowseDirectory.smbVolume) -> Bool {
        guard let live = shot.browsed(nil).browseVersion else { return false }
        if self == live { return true }
        return shot.sharedDigests == nil && shot.sharedRevision == nil &&
            (sameSMBRead(as: live) || verifiedPreview(shot, live: live)) && onSMB(shot.folder)
    }

    // Some smbfs mounts update ctime on every open. A discrepancy
    // between two real times needs both files read back, plus an
    // independent frame digest if the listing itself was not provisional.
    private func readBack(_ shot: Shot, flag: StopFlag?, priorFrame: String?,
                          read: (URL, StopFlag?) throws -> PhotoEvidence) -> Bool {
        func confirmed(_ name: String, _ proof: PhotoEvidence) -> Bool {
            guard let again = try? read(file(shot.path(name)), flag) else { return false }
            return again.stamp == proof.stamp && again.digest == proof.digest
        }
        guard let primary = shot.photoName, let proof = shot.evidence, confirmed(primary, proof) else { return false }
        if shot.paired {
            guard let jpg = shot.jpg, let pair = proof.companions?[jpg], confirmed(jpg, pair) else { return false }
        }
        guard let final = shot.browsed(nil).browseVersion else { return false }
        return priorFrame == nil ? sameSMBRead(as: final) : sameFiles(as: final)
    }

    fileprivate func recording(_ proof: PhotoEvidence, for shot: Shot) -> Self? {
        guard let main = Member(proof) else { return nil }
        var read = self
        read.ratingHint = nil
        read.smbPreviewFrame = nil
        read.primary = main
        if shot.paired {
            guard let jpg = shot.jpg, let pair = proof.companions?[jpg], let member = Member(pair) else { return nil }
            read.jpeg = member
        }
        return read
    }

    // Keep the original local journal key, but let promotion compare each
    // freshly hashed member's exact metadata. Never relax cached proof reuse.
    func verified(_ shot: Shot, onSMB: (String) -> Bool, flag: StopFlag? = nil, priorFrame: String? = nil,
                  reread: (URL, StopFlag?) throws -> PhotoEvidence = { try PhotoEvidence.read($0, cached: nil, flag: $1) }) -> Self? {
        guard let proof = shot.evidence, var read = recording(proof, for: shot),
              ratingHint == nil || ratingHint == RatingHint(proof, for: shot),
              let live = shot.browsed(nil).browseVersion else { return nil }
        if self == live && self == read { return read }
        guard shot.sharedDigests == nil, shot.sharedRevision == nil,
              sameFiles(as: live), sameFiles(as: read),
              priorFrame == nil || priorFrame == shot.frameVersion else { return nil }
        // A fresh full read already matched the previous RAW and JPEG hashes.
        // If both members stayed stable throughout that read, a ctime change
        // before it began costs no second pass, on either APFS or SMB.
        if priorFrame != nil, read.primary == live.primary, read.jpeg == live.jpeg { return read }
        guard onSMB(shot.folder) else { return nil }
        let matchesListing = sameSMBRead(as: live) && sameSMBRead(as: read)
        if !matchesListing || !read.sameSMBRead(as: live) {
            guard matchesListing || priorFrame != nil,
                  readBack(shot, flag: flag, priorFrame: priorFrame, read: reread) else { return nil }
        }
        read.smbPreviewFrame = shot.frameVersion
        return read
    }
}

extension Shot {
    var browseID: String? { evidence == nil ? browseVersion?.key : nil }

    // Display only. Opening a file on smbfs can change ctime every time.
    // A name from SourceOrder can reuse the same disk preview as the listing.
    var usesPathPreview: Bool {
        evidence == nil && sharedDigests == nil && sharedRevision == nil && photoName != nil
    }

    var previewCacheID: String {
        guard usesPathPreview, let photoName else { return cacheID }
        return path(photoName) + "\0" + (jpg ?? "")
    }

    // Pin once per page where possible. Only inspect additional sidecars
    // when there is an existing whole-group proof worth reusing.
    func browsed(_ cached: PhotoEvidence?, directory: Int32? = nil) -> Shot {
        var copy = self
        copy.browseVersion = nil
        copy.evidence = nil
        copy.unidentified = true
        let fd = directory ?? open(BrowseDirectory.pinnedPath(folder), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return copy }
        defer { if directory == nil { close(fd) } }
        func member(_ name: String) -> BrowseVersion.Member? {
            var info = stat()
            guard !name.contains("/"), !name.hasPrefix("."), !name.utf8.contains(0),
                  fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            return BrowseVersion.Member(info)
        }
        return copy.browsed(cached, member: member)
    }

    func browsed(_ cached: PhotoEvidence?, onSMB: (String) -> Bool = BrowseDirectory.smbVolume,
                 member: (String) -> BrowseVersion.Member?) -> Shot {
        var copy = self
        copy.browseVersion = nil
        copy.evidence = nil
        copy.unidentified = true
        guard let photoName, let primary = member(photoName) else { return copy }
        let jpeg = paired ? jpg.flatMap(member) : nil
        guard !paired || jpeg != nil else { return copy }
        let version = BrowseVersion(self, primary: primary, jpeg: jpeg)
        copy.browseVersion = version
        copy.unidentified = false
        guard let cached, (cached.companions?.count ?? 0) == files.count - 1,
              let prior = version.recording(cached, for: self) else { return copy }
        if prior != version {
            if sharedDigests == nil, sharedRevision == nil, version.sameSMBRead(as: prior), onSMB(folder) {
                copy.browseVersion?.ratingHint = BrowseVersion.RatingHint(cached, for: self)
            }
            return copy
        }
        for name in files where name != photoName && name != jpg {
            guard let proof = cached.companions?[name], member(name)?.matches(proof) == true else { return copy }
        }
        copy.evidence = cached
        return copy
    }
}
#endif
