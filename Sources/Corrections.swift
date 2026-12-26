import Foundation

// Keep the file proof intact for backup verification. A manual exception
// applies to just this copy and stops matching if the photo is replaced.
struct PhotoCopy: Codable, Hashable {
    let path: String
    let digest: String

    init(path: String, digest: String) {
        self.path = path
        self.digest = digest
    }

    init?(_ shot: Shot) {
        guard let evidence = shot.evidence else { return nil }
        path = shot.id
        digest = evidence.digest
    }
}

struct PhotoCorrection: Codable {
    enum Action: Codable {
        case split(String)
        case moved(from: String, file: String, to: String)
        case undo(String)
        case replaced(previous: String?, version: String)
        case reviewed(version: String, reason: String)
        case link(edit: String, source: String, path: String)
        case unlink(edit: String, source: String)
    }
    let date: Date
    let copy: PhotoCopy
    let action: Action
    var library: String?
}

struct PhotoCorrections {
    #if LUMA2
    var previousCopies = PreviousCopies()

    func previousIdentity(_ shot: Shot, historical: Bool = false) -> String? {
        guard let digest = previousCopies.digest(shot, historical: historical) else { return nil }
        return detached[PhotoCopy(path: shot.id, digest: digest)] ?? digest
    }

    // Keep the journal visible in both views writable through either copy.
    // Verifying the other copy does not promote a pending local rating.
    func ratingKey(_ shot: Shot, pending: [String: [String]]) -> String {
        let id = identity(shot)
        guard !previousCopies.isEmpty else { return id }
        let key = previousCopies.journal(id)
        if pending[key] != nil { return key }
        guard let browseID = shot.browseID, confirmed[browseID] == nil, id != browseID else { return id }
        return confirmed[key] ?? key
    }
    #endif
    // Keep live selections and undo entries valid across on-demand identification.
    var confirmed = [String: String]()
    private(set) var events = [PhotoCorrection]()
    private(set) var detached = [PhotoCopy: String]()
    private(set) var reviews = [PhotoCopy: PhotoCorrection.Action]()
    var legacyLibrary: String?
    private(set) var links = [String: (source: String, path: String)]()
    private(set) var previous = [PhotoCopy: String]()

    mutating func apply(_ event: PhotoCorrection) {
        events.append(event)
        switch event.action {
        case .moved(let path, let file, let target):
            let old = PhotoCopy(path: path, digest: event.copy.digest)
            previous[event.copy] = previous.removeValue(forKey: old)
            detached[event.copy] = detached.removeValue(forKey: old)
            reviews[event.copy] = reviews.removeValue(forKey: old)
            for (edit, link) in links where link.path == file { links[edit] = (link.source, target) }
        case .split(let key):
            previous[event.copy] = key
            detached[event.copy] = key
        case .replaced, .reviewed:
            reviews[event.copy] = event.action
        case .link(let edit, let source, let path):
            if event.library == nil { links[edit] = (source, path) }
        case .unlink(let edit, _):
            if event.library == nil { links[edit] = nil }
        case .undo:
            detached[event.copy] = nil
        }
    }

    func sharedDigest(_ shot: Shot) -> String? {
        guard let copy = PhotoCopy(shot), detached[copy] == nil else { return nil }
        return copy.digest
    }

    func annotationFrame(_ shot: Shot) -> String? {
        guard let frame = shot.annotationVersion else { return nil }
        return sharedDigest(shot) == nil ? identity(shot) + ":" + frame : frame
    }

    func identity(_ shot: Shot) -> String {
        #if LUMA2
        if let browseID = shot.browseID { return confirmed[browseID] ?? previousIdentity(shot) ?? browseID }
        #endif
        guard let copy = PhotoCopy(shot) else { return shot.id }
        return detached[copy] ?? copy.digest
    }
}

extension Browser {
    private func correct(_ shot: Shot, _ action: PhotoCorrection.Action) throws {
        guard scanning == nil, !macLoading, copying == nil, !catalogSync.running,
              let copy = PhotoCopy(shot),
              combined.photos.contains(where: { $0.id == shot.id && $0.cacheID == shot.cacheID })
        else { throw fault("图库正在更新或照片已变化，请重新核对") }
        let event = PhotoCorrection(date: Date(), copy: copy, action: action)
        switch action {
        case .split, .undo:
            try db.identities.record(event)
            history.removeAll { $0.shot.id == shot.id }
            if editOriginal?.photo.id == shot.id { editOriginal = nil }
        case .link(let edit, let source, _), .unlink(let edit, let source):
            let linked: Bool
            if case .link = action { linked = true } else { linked = false }
            let library = photoSetLibraryID
            let previous = try db.photoSetLink(library, edit: edit)
            var change = PhotoSetOperation(moved: [], offset: db.identities.clockOffset)
            if let previous { change.before.links = [edit: previous] }
            let value = PhotoSetLink(source: source, linked: linked)
            change.after.links = [edit: PhotoSetRevision(version: change.id, value: value)]
            var scoped = event
            scoped.library = library
            try db.identities.record(scoped) { insert in
                try db.commitPhotoSet(change, library: library, correction: insert)
            }
            scheduleRatingCheck()
            ((setPicker?.covers.tool ?? workspace?.tool) as? PhotoSetSession)?.reloadMembership()
            needsDisplay = true
            return
        default:
            try db.identities.record(event)
            needsDisplay = true
            return
        }
        recount()
        rebuild(current?.id, at: index)
    }

    func splitCopy(_ shot: Shot) throws {
        guard let copy = PhotoCopy(shot), copies(of: shot).count > 1 else { throw fault("没有可拆分的副本") }
        let key = db.identities.corrections.previous[copy] ?? "split:" + UUID().uuidString
        try correct(shot, .split(key))
    }

    func undoSplit(_ shot: Shot) throws {
        guard let copy = PhotoCopy(shot), let key = db.identities.corrections.detached[copy] else {
            throw fault("找不到对应的拆分记录")
        }
        let links = try editSources()
        guard links[key] == nil, !links.values.contains(key) else {
            throw fault("请先解除此独立身份的成片关联，再撤销拆分")
        }
        try correct(shot, .undo(key))
    }
}

extension Shot {
    func pairChange(since old: PhotoEvidence?) -> PhotoCorrection? {
        guard raw != nil, let copy = PhotoCopy(self), let version = frameVersion,
              let old, old.digest == copy.digest else { return nil }
        let previous = old.companions?.first { ["jpg", "jpeg"].contains(ext($0.key)) }?.value.digest
        // Earlier libraries stored a stamp but usually no JPG digest.
        // Upgrading a stable pair is not itself a replacement.
        if previous == nil, let stamp = old.capture?.companion, let jpg,
           stamp == evidence?.companions?[jpg]?.stamp { return nil }
        guard previous != pairedDigest || (previous == nil && old.capture?.companion != nil) else { return nil }
        return PhotoCorrection(date: Date(), copy: copy, action: .replaced(previous: previous, version: version))
    }
}

extension Browser {
    func reviewReason(_ shot: Shot) -> String? {
        guard let copy = PhotoCopy(shot), shot.raw != nil else { return nil }
        guard let version = shot.frameVersion else { return "配对 JPG 暂无法核验" }
        switch db.identities.corrections.reviews[copy] {
        case .reviewed(let confirmed, _) where confirmed == version: return nil
        case .replaced, .reviewed: return shot.evidence?.discrepancy ?? "配对 JPG 已变化"
        default:
            if let conflict = shot.evidence?.discrepancy { return conflict }
            if let jpg = shot.pairedDigest, copies(of: shot).contains(where: {
                $0.pairedDigest.map { $0 != jpg } == true
            }) { return "同一 RAW 的其他位置配有不同的 JPG" }
            if shot.sharedDigests != nil, shot.pairChange(since: db.identities.cached[shot.id]) != nil {
                return "共享索引的配对 JPG 已变化"
            }
            return nil
        }
    }

    func confirmPair(_ shot: Shot) throws {
        guard let reason = reviewReason(shot), let version = shot.frameVersion else {
            throw fault("请先刷新并核验照片组")
        }
        try correct(shot, .reviewed(version: version, reason: reason))
    }
}

extension PhotoCorrections {
    func allowsLegacyLinks(in library: String) -> Bool {
        legacyLibrary == library || (legacyLibrary == "local" && library.hasPrefix("local:"))
    }

    func sources(in library: String, links records: [String: PhotoSetRevision<PhotoSetLink>]) -> [String: String] {
        var result = allowsLegacyLinks(in: library) ? links.mapValues(\.source) : [:]
        for (edit, record) in records { result[edit] = record.value?.linked == true ? record.value?.source : nil }
        return result
    }
}

extension Browser {
    func editSources() throws -> [String: String] {
        let library = photoSetLibraryID
        return try db.identities.corrections.sources(in: library, links: db.photoSetLinks(library))
    }

    func editSourceID(_ shot: Shot) throws -> String? {
        let library = photoSetLibraryID, key = db.identity(shot)
        if let record = try db.photoSetLink(library, edit: key) {
            return record.value?.linked == true ? record.value?.source : nil
        }
        let corrections = db.identities.corrections
        return corrections.allowsLegacyLinks(in: library) ? corrections.links[key]?.source : nil
    }

    func editSource(_ shot: Shot) -> Shot? {
        guard let source = try? editSourceID(shot) else { return nil }
        return visibleSetMembers(combined.copies(source)).first
    }

    func linkEdit(_ shot: Shot, to original: Shot) throws {
        let edit = db.identity(shot), source = db.identity(original)
        guard original.evidence != nil,
              combined.photos.contains(where: { $0.id == original.id && $0.cacheID == original.cacheID })
        else { throw fault("请重新选取原片") }
        var ancestor: String? = source
        let links = try editSources()
        var visited: Set<String> = [edit]
        while let key = ancestor {
            guard visited.insert(key).inserted else { throw fault("成片和原片需有独立身份，不能循环关联") }
            ancestor = links[key]
        }
        try correct(shot, .link(edit: edit, source: source, path: original.path(original.main)))
    }

    func unlinkEdit(_ shot: Shot) throws {
        let edit = db.identity(shot)
        guard let source = try editSourceID(shot) else { throw fault("没有关联的原片") }
        try correct(shot, .unlink(edit: edit, source: source))
    }
}

#if LUMA2
extension PhotoIdentities {
    func moveCorrections(from original: Shot, to shot: Shot) throws {
        guard let copy = PhotoCopy(shot) else { return }
        let path = original.id, file = original.path(original.main)
        let old = PhotoCopy(path: path, digest: copy.digest)
        guard corrections.previous[old] != nil || corrections.reviews[old] != nil ||
            corrections.links.values.contains(where: { $0.path == file }) else { return }
        try record(PhotoCorrection(date: Date(), copy: copy, action: .moved(from: path, file: file, to: shot.path(shot.main))))
    }
}
#endif
