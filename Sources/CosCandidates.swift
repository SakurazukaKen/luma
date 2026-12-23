import Accelerate
import CryptoKit
import Foundation
import ImageIO

// Only a local, explicit grant can introduce an input path. In particular,
// imported JSON, the catalog's preview bytes and shared entries cannot.
struct CosReference: Codable, Identifiable {
    enum Kind: String, Codable, CaseIterable { case art = "立绘", photo = "真人" }
    let id: UUID
    let entry: String
    let kind: Kind
    let source: String
    let url: URL
    let digest: Data?
    var subject: ConfirmedSubject?

    struct ConfirmedSubject: Codable {
        let shot: Shot
        let id: UUID
        let version: UUID
        let person: Occurrence
    }

    func image(_ access: AnalysisAccess, size: Int = 2560) throws -> CGImage {
        if let subject {
            let stamps = try access.poseStamps(subject.shot)
            let crop = try access.cosCrop(subject.shot, subject.person)
            guard try access.stamps(subject.shot) == stamps else { throw fault("参考画面已变化") }
            return crop
        }
        let data = try access.reference(url)
        guard Data(SHA256.hash(data: data)) == digest,
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let image = decode(src, size) else { throw fault("参考图已变化或无法解码") }
        return image
    }
}

extension CosLibrary {
    fileprivate var grants: URL { file.deletingPathExtension().appendingPathExtension("references.json") }

    private var focusFile: URL { file.deletingPathExtension().appendingPathExtension("focus.json") }

    func focusedWorks() throws -> Set<String> {
        guard fm.fileExists(atPath: focusFile.path) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: focusFile))
    }

    func focus(_ work: String, enabled: Bool) throws {
        guard try entries().indexed[work]?.type == .work else { throw fault("请先选择作品") }
        var current = try focusedWorks()
        if enabled { current.insert(work) } else { current.remove(work) }
        try JSONEncoder().encode(current).write(to: focusFile, options: .atomic)
    }

    func references() throws -> [CosReference] {
        guard fm.fileExists(atPath: grants.path) else { return [] }
        return try JSONDecoder().decode([CosReference].self, from: Data(contentsOf: grants))
    }

    func revoke(_ id: UUID) throws {
        let remaining = try references().filter { $0.id != id }
        try JSONEncoder().encode(remaining).write(to: grants, options: .atomic)
        NotificationCenter.default.post(name: .cosHistoryInvalidated, object: nil)
    }

    // Only replace the explicitly selected local file grant. Public material
    // is imported from the picker, never by dereferencing its source text.
    func updateReference(_ id: UUID, with url: URL, source: String, access: AnalysisAccess) throws {
        guard let old = try references().first(where: { $0.id == id }), old.subject == nil else {
            throw fault("参考授权已过期，实拍人物请从原照片重新授权")
        }
        try authorize(url, for: old.entry, kind: old.kind, source: source, access: access, replacing: id)
    }

    func authorize(_ url: URL, for entry: String, kind: CosReference.Kind, source: String,
                   access: AnalysisAccess, replacing: UUID? = nil) throws {
        guard let item = try entries().indexed[entry], item.type != .series,
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw fault("请核对参考资料并填写出处")
        }
        let digest = try Data(SHA256.hash(data: access.reference(url)))
        let ref = CosReference(id: UUID(), entry: entry, kind: kind, source: source, url: url, digest: digest)
        _ = try ref.image(access)
        try store(ref, replacing: replacing)
    }

    fileprivate func store(_ ref: CosReference, replacing: UUID? = nil) throws {
        var list = try references()
        if let replacing {
            guard let i = list.firstIndex(where: { $0.id == replacing }), list[i].subject == nil,
                  list[i].entry == ref.entry, list[i].kind == ref.kind,
                  !list.contains(where: { $0.id != replacing && $0.entry == ref.entry && $0.url == ref.url }) else {
                throw fault("授权已变化或该文件已有授权")
            }
            list.remove(at: i)
        }
        list.removeAll { $0.entry == ref.entry && $0.url == ref.url && $0.subject?.id == ref.subject?.id }
        try JSONEncoder().encode(list + [ref]).write(to: grants, options: .atomic)
        NotificationCenter.default.post(name: .cosHistoryInvalidated, object: nil)
    }
}

extension AnalysisAccess {
    fileprivate func cosCrop(_ shot: Shot, _ person: Occurrence) throws -> CGImage {
        guard person.valid, let frame = shot.annotationVersion,
              person.frame == frame || person.frame.hasSuffix(":" + frame),
              let main = shot.photoName, person.role != .ignored else {
            throw fault("请核对画面版本和人物区域")
        }
        let input = try verifiedInput(shot)
        guard let box = NormalizedBox(person.box) else { throw fault("人物区域无效") }
        let rect = box.pixels(width: input.image.width, height: input.image.height)
        guard input.fileName == (shot.jpg ?? main), let crop = input.image.cropping(to: rect) else {
            throw fault("当前画面不可用，请重新核对人物区域")
        }
        return crop
    }
}

extension Ratings {
    func referenceIsCurrent(_ subject: CosReference.ConfirmedSubject) throws -> Bool {
        let current = try people(on: subject.shot).first { $0.id == subject.id }
        return current?.version == subject.version && current?.person == subject.person
    }

    func authorizeReference(_ edit: PeopleEdit, on shot: Shot, source: String, access: AnalysisAccess) throws {
        guard let person = edit.person, let selection = person.cos, !selection.character.isEmpty,
              person.role == .primary || person.role == .secondary, let name = shot.jpg ?? shot.photoName,
              !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw fault("请先保存拍摄主体的角色并填写出处")
        }
        let subject = CosReference.ConfirmedSubject(shot: shot, id: edit.id, version: edit.version, person: person)
        guard try referenceIsCurrent(subject) else { throw fault("人物已变化，请重新打开") }
        let ref = CosReference(id: UUID(), entry: selection.costume.isEmpty ? selection.character : selection.costume,
                               kind: .photo, source: source, url: file(shot.path(name)), digest: nil, subject: subject)
        _ = try ref.image(access)
        try cosLibrary.store(ref)
    }
}

struct CosMatch: Identifiable {
    let id: String
    let score: Float
    let reference: CosReference
    let image: CGImage
    let focused: Bool
}

struct CosRanking {
    enum Unknown: String {
        case missing = "暂无可用参考"
        case low = "相似度低"
        case tie = "候选接近"
        case rankOnly = "仅按相关性排序，请人工核对"
    }
    let matches: [CosMatch]
    let profile: SemanticProfile

    // #30's score and margin gates only apply to the original SigLIP recipes.
    var accepted: [CosMatch] { unknown == nil ? matches.filter { $0.score >= 0.45 } : [] }

    var unknown: Unknown? {
        guard let first = matches.first else { return .missing }
        if profile == .gemma560 { return .rankOnly }
        if first.score < 0.45 { return .low }
        if matches.count > 1 && first.score - matches[1].score < 0.02 { return .tie }
        return nil
    }
}

struct CosCandidates {
    let work, character, costume: CosRanking
    let skipped: Int
}

extension SemanticSettings {
    // Use only the explicitly selected environment, including for reference matching.
    func characterEncoder(resources: URL, access: AnalysisAccess) throws -> SemanticEncoder {
        guard !paused else { throw fault("请先继续本机语义分析") }
        return try installation.encoder(resources: resources, access: access)
    }
}

struct CosMatcher {
    let library: CosLibrary
    let access: AnalysisAccess
    let encoder: SemanticEncoder

    func candidates(on shot: Shot, person: Occurrence, rejected: Set<String> = [],
                    confirmed: (CosReference.ConfirmedSubject) throws -> Bool = { _ in false },
                    authorized: () throws -> Bool = { true }) throws -> CosCandidates {
        guard try authorized() else { throw fault("授权已变化") }
        try access.checkRuntime(encoder.runtime)
        let stamps = try access.poseStamps(shot)
        let crop = try access.cosCrop(shot, person)
        let query = try encoder.image(crop).bytes
        let index = try library.entries().indexed
        let grantStamp = try? FileStamp.read(library.grants)
        let refs = try library.references()
        func checkGrants() throws {
            guard try authorized(), let grantStamp, try FileStamp.read(library.grants) == grantStamp else {
                throw fault("参考授权已变化，请重试")
            }
        }
        let focus = try library.focusedWorks()
        struct Hit {
            let id: String
            let score: Float
            let reference: CosReference
            let focused: Bool
        }
        var best = [String: Hit]()
        var skipped = 0
        for ref in refs {
            try checkGrants()
            if let subject = ref.subject {
                guard subject.shot.annotationVersion != shot.annotationVersion, try confirmed(subject)
                else { skipped += 1; continue }
            }
            guard let item = index[ref.entry], let image = try? ref.image(access) else { skipped += 1; continue }
            let vector = try encoder.image(image).bytes
            var score: Float = 0
            query.withUnsafeBytes { a in
                vector.withUnsafeBytes { b in
                    vDSP_dotpr(a.bindMemory(to: Float.self).baseAddress!, 1,
                               b.bindMemory(to: Float.self).baseAddress!, 1, &score, vDSP_Length(query.count / 4))
                }
            }
            guard score.isFinite else { throw fault("参考图相似度异常") }
            // A collaboration costume can specify its own work. Don't
            // attribute it to every other work featuring the character.
            let links = (item.links ?? []).compactMap { index[$0] }
            var labels = [item] + links
            if item.type == .costume, !links.contains(where: { $0.type == .work }) {
                labels += links.flatMap { $0.links ?? [] }.compactMap { index[$0] }
            }
            if let selection = ref.subject?.person.cos {
                labels = [selection.work, selection.character, selection.costume].compactMap { index[$0] }
            }
            let focused = labels.contains { focus.contains($0.id) }
            for label in labels where !rejected.contains(label.id) && score > (best[label.id]?.score ?? -.infinity) {
                best[label.id] = Hit(id: label.id, score: score, reference: ref,
                                     focused: label.type == .work ? focus.contains(label.id) : focused)
            }
        }
        var previews = [UUID: CGImage]()
        func rank(_ type: CosEntry.Kind) throws -> CosRanking {
            let matches = best.values.filter { index[$0.id]?.type == type }
                .sorted {
                    if $0.score != $1.score { return $0.score > $1.score }
                    if $0.focused != $1.focused { return $0.focused }
                    return $0.id < $1.id
                }
            return try CosRanking(matches: matches.prefix(5).map { hit in
                let ref = hit.reference
                try checkGrants()
                if let subject = ref.subject, try !confirmed(subject) { throw fault("参考人物已变化") }
                let preview = try previews[ref.id] ?? ref.image(access, size: 360)
                previews[ref.id] = preview
                return CosMatch(id: hit.id, score: hit.score, reference: ref, image: preview, focused: hit.focused)
            }, profile: encoder.profile)
        }
        let result = try CosCandidates(work: rank(.work), character: rank(.character), costume: rank(.costume), skipped: skipped)
        guard try authorized(), try access.stamps(shot) == stamps,
              try library.references().map(\.id) == refs.map(\.id) else {
            throw fault("照片或参考授权已变化，请重试")
        }
        return result
    }
}
