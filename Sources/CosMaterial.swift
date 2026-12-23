import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// One portable image, never a path, grant, or permission to analyze.
struct CosMaterial: Codable {
    let entry: CosEntry
    let kind: CosReference.Kind
    let source: String
    let digest: Data
    let image: Data

    var fileExtension: String? {
        guard let decoder = CGImageSourceCreateWithData(image as CFData, nil),
              let type = CGImageSourceGetType(decoder), let format = UTType(type as String),
              format.conforms(to: .image), decode(decoder, 256) != nil else { return nil }
        return format.preferredFilenameExtension
    }
}

extension CosLibrary {
    func backupMaterial(_ id: UUID, into folder: URL, access: AnalysisAccess) throws -> URL {
        guard let ref = try references().first(where: { $0.id == id }), ref.subject == nil,
              let entry = try entries().indexed[ref.entry]?.shareable() else {
            throw fault("仅能单独备份仍获授权的外部参考文件")
        }
        let image = try access.reference(ref.url)
        let digest = Data(SHA256.hash(data: image))
        guard digest == ref.digest else { throw fault("参考文件已变化，请重新授权") }
        let package = CosMaterial(entry: entry, kind: ref.kind, source: ref.source, digest: digest, image: image)
        let destination = folder.appendingPathComponent(UUID().uuidString + ".lumaref")
        let bytes = try JSONEncoder().encode(package)
        try bytes.write(to: destination, options: .withoutOverwriting)
        guard try Data(contentsOf: destination) == bytes else { throw fault("参考素材备份回读失败") }
        return destination
    }

    func restoreMaterial(_ url: URL, access: AnalysisAccess) throws -> CosMaterial {
        let saved = try JSONDecoder().decode(CosMaterial.self, from: access.reference(url))
        guard try entries().indexed[saved.entry.id]?.shareable() == saved.entry,
              saved.digest == Data(SHA256.hash(data: saved.image)), saved.fileExtension != nil else {
            throw fault("素材已损坏或关联不一致，请先同步角色资料并核对编号")
        }
        return saved
    }
}
