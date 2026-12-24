import Foundation

extension BatchInput {
    var destinationStem: String { outputStem ?? photo.stem }

    func destinationName(_ source: String) -> String {
        guard let outputStem else { return source }
        if photo.isVideo { return outputStem + source.dropFirst(photo.stem.count) }
        return outputStem + "." + (source as NSString).pathExtension
    }

    // Resolve ownership before creating a pending marker or adding any member
    // to a partial group. The write and readback passes still recheck every file.
    func planned(in folder: URL, traffic: Traffic?) throws -> BatchInput {
        let primary = photo.main
        let target = folder.appendingPathComponent(primary, isDirectory: false)
        var st = stat()
        guard lstat(target.path, &st) == 0 else {
            guard errno == ENOENT else { throw fault("无法检查目标 · " + target.path) }
            // Two video formats with a shared stem need distinct markers,
            // even when the primary file names do not collide.
            if photo.isVideo, try fm.contentsOfDirectory(atPath: folder.path).contains(where: {
                VideoArchive.formats.contains(ext($0)) && VideoArchive.stem($0) == photo.stem.lowercased()
            }) {
                guard let traffic else { throw TransferDestination.NeedsComparison() }
                var result = self
                let digest = try streamHash(file(photo.path(primary)), traffic: traffic)
                result.outputStem = Self.disambiguate(photo.stem, digest: digest)
                return result
            }
            return self
        }
        let marker = folder.appendingPathComponent(TransferReceipt.name(photo.stem))
        let prior = try TransferReceipt.read(marker)
        // A known matching digest only rules out choosing a different stem.
        // It never allows us to skip either pass of this transfer.
        let expected = photo.sharedDigests?[primary] ?? photo.evidence?.digest
        if let expected, expected == prior?.sha256[primary]?.base64EncodedString() { return self }
        guard let traffic else { throw TransferDestination.NeedsComparison() }
        let source = try streamHash(file(photo.path(primary)), traffic: traffic)
        let existing = try streamHash(target, traffic: traffic)
        guard source != existing else { return self }
        guard prior?.complete != false, prior?.sha256[primary].map({ $0 == existing }) ?? true else {
            throw ImportConflict(message: "已有副本待核对 · " + target.path, kind: .review)
        }
        var result = self
        result.outputStem = Self.disambiguate(photo.stem, digest: source)
        return result
    }

    static func disambiguate(_ stem: String, digest: Data) -> String {
        stem + "-" + digest.prefix(5).map { String(format: "%02x", $0) }.joined()
    }
}

extension Proof {
    var destinationStem: String { destination.deletingPathExtension().lastPathComponent }
    var destinationID: String { destination.deletingLastPathComponent().path + "/" + destinationStem.lowercased() }
}

struct TransferDestination {
    let item: BatchInput
    let folder: URL
    var reuseOnly = false

    struct NeedsComparison: Error {}

    static func plan(_ item: BatchInput, base: URL, local: [Shot], checkFolder: ((URL) throws -> Void)? = nil,
                     traffic: Traffic? = nil) throws -> Self {
        let source = item.photo
        let standard = try StagedGroup.directory(item, base: base, checkFolder: checkFolder)
        let planned = try item.planned(in: standard, traffic: traffic)
        let result = Self(item: planned, folder: standard)
        guard !local.isEmpty else { return result }
        // Prefer repairing the canonical copy to having two partial groups.
        for name in source.files where fm.fileExists(atPath: standard.appendingPathComponent(planned.destinationName(name)).path) {
            return result
        }
        guard let traffic else { throw NeedsComparison() }
        let original = file(source.path(source.main))
        let digest = try streamHash(original, traffic: traffic)
        for candidate in local where candidate.folder != source.folder && !isRecyclePath(candidate.folder) {
            try traffic(0, 0)
            var match = item
            if candidate.stem != source.stem { match.outputStem = candidate.stem }
            let folder = dir(candidate.folder)
            guard Set(source.files.map(match.destinationName)).isSubset(of: Set(candidate.files)),
                  folder.standardizedFileURL.resolvingSymlinksInPath().path == folder.path,
                  (try? folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true,
                  (try? streamHash(file(candidate.path(candidate.main)), traffic: traffic)) == digest else { continue }
            return Self(item: match, folder: folder, reuseOnly: true)
        }
        return result
    }
}

extension Shot {
    var transferSize: Int64? {
        #if LUMA2
        if let size = browseVersion?.primary.stamp.size { return size }
        #endif
        return evidence?.stamp?.size ?? evidence?.sharedSize
    }
}
