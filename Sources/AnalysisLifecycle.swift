import Foundation

struct FrameDigests {
    let primary: String
    let paired: String?

    init(primary: String, paired: String?) {
        self.primary = primary
        self.paired = paired
    }
    init(stored: String) {
        let components = stored.components(separatedBy: ".")
        primary = components[0]
        paired = components.count > 1 ? components[1] : nil
    }
    var stored: String { primary + (paired.map { "." + $0 } ?? "") }
}

// Reconstruct the exact frame from signed-off group members without opening
// any original, including when an entire volume is absent.
func recycledFrames(_ files: [BinMember]) -> [String: FrameDigests] {
    var result = [String: FrameDigests]()
    for (folder, group) in Dictionary(grouping: files, by: { $0.original.deletingLastPathComponent().path }) {
        let names = group.map { $0.original.lastPathComponent }
        for shot in assemble([[""] + names], root: folder) {
            func digest(_ name: String?) -> String? {
                group.first { $0.original.lastPathComponent == name }?.digest.base64EncodedString()
            }
            if let primary = digest(shot.photoName) {
                result[shot.id] = FrameDigests(primary: primary, paired: shot.paired ? digest(shot.jpg) : nil)
            }
        }
    }
    return result
}

// Match an old snapshot to an individual copy, never to every photo with the
// same digest. A newly verified replacement at the old path may be a new file.
struct RecycledCopies {
    private var hidden = [String: [(BinMember, String?)]]()
    private(set) var records: [BinEntry]

    init(directory: URL) {
        let bin = directory.appendingPathComponent("Recycle")
        let permanent = BinEntry.history(in: bin.appendingPathComponent("Deleted"))
        let purged = Set(permanent.map(\.id))
        records = permanent + BinEntry.history(in: bin).filter { !purged.contains($0.id) }
        for entry in records {
            let frames = recycledFrames(entry.members)
            for member in entry.members {
                let key = member.original.deletingLastPathComponent().path + "/" +
                    member.original.deletingPathExtension().lastPathComponent.lowercased()
                hidden[member.original.path, default: []].append((member, frames[key]?.stored))
            }
        }
    }

    func visible(_ photos: [Shot], replacements: [String: BinMember] = [:]) -> [Shot] {
        guard !hidden.isEmpty else { return photos }
        return photos.filter { shot in
            guard let name = shot.photoName, let records = hidden[shot.path(name)] else { return true }
            #if LUMA2
            // A local listing may lack evidence until the next identity scan.
            // A verified, different replacement must not inherit a deletion.
            if let receipt = replacements[shot.id], receipt.original.path == shot.path(name),
               shot.browseVersion?.primary.stamp == receipt.stamp,
               records.allSatisfy({ $0.0.stamp != receipt.stamp }) { return true }
            #endif
            guard let proof = shot.evidence else { return false }
            return !records.contains { record, frame in
                guard record.digest.base64EncodedString() == proof.digest else { return false }
                if let stamp = proof.stamp { return stamp == record.stamp }
                if let revision = shot.sharedRevision, let removed = record.sharedRevision,
                   revision > removed { return false }
                return shot.frameVersion == nil || frame == nil || shot.frameVersion == frame
            }
        }
    }
}

struct AnalysisLifecycle {
    let directory: URL
    var versions: URL { directory.appendingPathComponent("AnalysisVersions") }

    func clear() throws {
        #if LUMA2
        if directory.standardizedFileURL == support.standardizedFileURL { try PeoplePortraitCache.clearDisk() }
        #endif
        if SemanticIndex.exists(in: directory) {
            try SemanticIndex(directory: directory).clear()
        }
        guard fm.fileExists(atPath: versions.path) else { return }
        for name in try fm.contentsOfDirectory(atPath: versions.path) where
            name.hasSuffix(".json") && name.count == 37 && name.prefix(32).allSatisfy(\.isHexDigit) {
            if unlink(versions.appendingPathComponent(name).path) != 0 && errno != ENOENT {
                throw fault("无法清除分析画面摘要")
            }
        }
    }

    @discardableResult
    func reconcile(_ photos: [Shot], access: AnalysisAccess, protection: SharedProtection? = nil, scanned: Set<String> = [], at now: Date = Date()) throws
        -> (visible: [Shot], nextExpiry: Date?) {
        let index = try SemanticIndex(directory: directory)
        for profile in SemanticProfile.allCases where profile.supportsMirror {
            let reader = profile == index.profile ? index : try SemanticIndex(directory: directory, profile: profile)
            if let mirror = try reader.mirrorState(), mirror.policy != access.token || mirror.folders != access.folders {
                try reader.dropMirror()
            }
        }
        let trash = RecycledCopies(directory: directory)
        let visible = trash.visible(photos).filter(access.visible)
        let origins = try index.origins(visible)
        var known = origins.known
        // Retention follows the last copy of the original, including versions
        // with a different paired JPEG. Exclusion follows each exact frame.
        func original(_ source: String) -> String { FrameDigests(stored: source).primary }
        var held = Set<String>(), dates = [String: Date]()
        var excluded = Set<String>(), allowed = Set<String>()
        var removed = [String: Set<String>]()
        func recordRemoval(_ id: String, _ frame: FrameDigests, _ date: Date?) {
            removed[id, default: []].insert(frame.stored)
            if let date { dates[frame.primary] = max(dates[frame.primary] ?? date, date) }
            else { held.insert(frame.primary) }
            if access.exclusion((id as NSString).deletingLastPathComponent) != nil {
                excluded.insert(frame.stored)
            }
        }
        for entry in trash.records {
            // A retained backup remains a known copy even when its mount is gone.
            known.merge(recycledFrames(entry.retained).mapValues(\.stored)) { old, _ in old }
            for (id, frame) in recycledFrames(entry.members) { recordRemoval(id, frame, entry.purgedAt) }
        }
        if let protection, let page = protection.page {
            for record in page.deletions {
                recordRemoval(protection.root + "/" + record.location, FrameDigests(stored: record.frame),
                              record.purgedAt.map(Date.init(timeIntervalSince1970:)))
            }
        }
        for shot in visible where removed[shot.id] != nil {
            if let frame = shot.frameVersion { removed[shot.id]?.remove(frame) }
        }
        var missing = Set<String>(), lost = Set<String>(), excludedCopies = Set<String>()
        let listed = scanned.isEmpty ? [] : Set(photos.map(\.id))
        for (id, source) in known {
            if source.isEmpty || removed[id]?.contains(source) == true { continue }
            if !listed.contains(id), scanned.excludingFolder(id) != nil {
                missing.insert(id)
                lost.insert(source)
                continue
            }
            if !dates.isEmpty { held.insert(original(source)) }
            if !origins.restricted.contains(id), access.exclusion((id as NSString).deletingLastPathComponent) == nil {
                allowed.insert(source)
            }
            else {
                excluded.insert(source)
                excludedCopies.insert(id)
            }
        }
        var expired = Set<String>(), nextExpiry: Date?
        for frames in removed.values {
            for frame in frames {
                let key = original(frame)
                guard !held.contains(key), let date = dates[key] else { continue }
                let deadline = date.addingTimeInterval(30 * 86400)
                if now >= deadline { expired.insert(frame) }
                else { nextExpiry = min(nextExpiry ?? deadline, deadline) }
            }
        }
        let superseded = Set(origins.replaced.values.joined())
        let replaced = superseded.union(lost).filter { !held.contains(original($0)) && dates[original($0)] == nil }
        let clear = expired.union(excluded).union(replaced).subtracting(allowed)
        try index.remove(frames: clear, missing: missing)
        #if LUMA2
        // Face and Gemma descriptors expire on the last permitted copy's deletion,
        // including while the original remains recoverable in the bin.
        let withdrawn = Set(removed.values.joined()).subtracting(allowed).subtracting(clear)
        if directory.standardizedFileURL == support.standardizedFileURL, !clear.isEmpty || !withdrawn.isEmpty {
            try PeoplePortraitCache.clearDisk(frames: clear.union(withdrawn))
        }
        if !withdrawn.isEmpty {
            try index.remove(.face, sources: withdrawn.intersection(index.faceSources(flag: StopFlag())))
            try index.remove(.semantic, sources: withdrawn.intersection(index.gemmaSources(flag: StopFlag())))
        }
        // Manual read-only copies need not appear in origin. The last indexed
        // copy of a shared frame cannot revoke another copy's local mesh.
        try SAMPhotoCache.remove(in: directory, copies: missing.union(excludedCopies), replaced: origins.replaced)
        #endif
        if fm.fileExists(atPath: versions.path) {
            // Legacy previews may have no origin. When exclusions are active
            // only keep hashes attributable to a still-permitted source.
            let retained = Set(known.compactMap { id, source -> String? in
                if missing.contains(id) || excludedCopies.contains(id) || clear.contains(source) || access.exclusion((id as NSString).deletingLastPathComponent) != nil { return nil }
                return hashName(id) + ".json"
            })
            for name in try fm.contentsOfDirectory(atPath: versions.path)
                where name.hasSuffix(".json") && name.count == 37 && name.prefix(32).allSatisfy(\.isHexDigit)
                    && !retained.contains(name) {
                let url = versions.appendingPathComponent(name)
                if unlink(url.path) != 0 && errno != ENOENT { throw fault("无法清除分析画面摘要") }
            }
        }
        return (visible, nextExpiry)
    }
}
