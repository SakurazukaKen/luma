import Foundation

// Cold starts against a private SQLite library. Keep the service pin, pair
// with new credentials, and deliberately bring the old mirror back online.
@main
enum RecoveryMac {
    static func main() {
        do { try run() }
        catch { print(error.localizedDescription); exit(1) }
    }

    static func run() throws {
        let args = CommandLine.arguments
        let base = dir(args[1])
        guard base.lastPathComponent.hasPrefix("luma91."),
              home.resolvingSymlinksInPath() == base.resolvingSymlinksInPath() else {
            throw fault("需要临时图库")
        }
        let root = base.appendingPathComponent("originals").path
        let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
        let shared = try SharedLibrary(db.url)
        let service = SemanticService(directory: base, resources: dir(fm.currentDirectoryPath).deletingLastPathComponent())
        let catalog = db.cosLibrary
        if args[2] == "offline" {
            try shared.prepare()
            let photos = try shared.snapshot(root: root)!.photos
            let shot = photos.first { $0.stem == "red" }!
            let grant = try catalog.references().first!
            try catalog.revoke(grant.id)
            try db.set(shot, 3)
            let index = try SemanticIndex(directory: base)
            guard try index.rank(photos, query: nil, flag: StopFlag()).coverage > 0 else {
                throw fault("离线缓存为空")
            }
            return
        }
        let device = try MacDevice.pair(host: "127.0.0.1", port: UInt16(args[3])!, code: readLine()!, name: "Mac")
        while !(try shared.receive(device, root: root)).complete {}
        let snapshot = try shared.snapshot(root: root)!
        let shot = snapshot.photos.first { $0.stem == "red" }!
        let index = try SemanticIndex(directory: base)
        try db.index([], receipts: [:])
        let ids = Set(snapshot.photos.compactMap { $0.evidence?.digest })
        try db.identities.prepareSharing(ids, legacy: [:])
        if args[2] == "seed" {
            try db.exchange(device, photos: ids)
            try db.exchangePeople(device, frames: [shot.annotationVersion!])
            try db.exchangePoses(device)
            let edit = try db.people(on: shot).first!
            try db.rejectCos("other", for: edit, on: shot)
            let ref = base.appendingPathComponent("hero.jpg")
            try catalog.authorize(ref, for: "hero", kind: .art, source: "fixture", access: AnalysisAccess(folders: []))
            let grant = try catalog.references().first!
            let destination = base.appendingPathComponent("data/references")
            guard try fm.contentsOfDirectory(atPath: destination.path).isEmpty else { throw fault("未授权入档") }
            _ = try catalog.backupMaterial(grant.id, into: destination, access: AnalysisAccess(folders: []))
            try service.configure(SemanticSettings(runtime: dir(args[4]), mirrorNAS: true))
            // macOS does not allow nesting the encoder sandbox inside the
            // drill sandbox. Fetch one complete page from the real CPU node.
            let policy = try shared.protection()!.page!
            let profile = SemanticProfile.sharedID
            let reply = try device.call("semantic.sync", ["profile": profile, "token": policy.token,
                                                          "inventory": snapshot.state.cursor])
            let page = try JSONDecoder().decode(MirrorPage.self, from: JSONSerialization.data(withJSONObject: reply))
            guard page.reset && page.complete else { throw fault("未收到完整索引") }
            let state = MirrorState(service: device.serviceID, root: root, profile: profile, policy: policy.token,
                                    folders: [], cursor: page.cursor, lastSync: Date(), complete: true)
            var allowed = [String: String]()
            for photo in snapshot.photos { allowed[photo.id] = photo.frameVersion }
            try index.apply(page, state: state, replacing: nil, allowed: allowed)
            guard db.value(shot) == 5, try catalog.references().count == 1 else { throw fault("初始评分或授权错误") }
        } else {
            let fresh = try Ratings(base.appendingPathComponent("new/ratings.sqlite")).cosLibrary
            _ = try fresh.exchange(device, flag: StopFlag())
            let recovered = try fresh.restoreMaterial(base.appendingPathComponent("restored.lumaref"),
                                                       access: AnalysisAccess(folders: []))
            guard recovered.entry.id == "hero", recovered.source == "fixture", recovered.kind == .art,
                  try fresh.references().isEmpty else { throw fault("素材关联或授权隔离错误") }
            try recovered.image.write(to: base.appendingPathComponent("new/verified.jpg"), options: .withoutOverwriting)
            guard service.settings?.paused == true, try index.rank(snapshot.photos, query: nil, flag: StopFlag()).coverage == 0,
                  try catalog.references().isEmpty, db.value(shot) == 3,
                  !snapshot.photos.contains(where: { $0.stem == "gone" }),
                  try shared.protection()!.access(local: []).exclusion(root + "/private") != nil else {
                throw fault("清除、撤权、删除、排除或待提交状态错误")
            }
            try db.exchange(device, photos: ids)
            try db.exchangePeople(device, frames: [shot.annotationVersion!])
            try db.exchangePoses(device)
        }
        let edit = try db.people(on: shot).first!
        guard edit.person?.cos?.character == "hero", try db.cosRejections(edit.id) == ["other"],
              try db.customPoses().first?.snapshot.manual == ["leftWrist"] else { throw fault("人工记录丢失") }
    }
}
