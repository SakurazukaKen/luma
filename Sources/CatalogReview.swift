import Foundation
import SQLite3

struct CatalogRow: Identifiable {
    enum Status: String, CaseIterable {
        case reviewed = "已完成首次核对"
        case equal = "相同"
        case keepLightroom = "保留 Lightroom 正星"
        case keepLuma = "保留 Luma 正星"
        case conflict = "正星冲突"
        case clear = "明确清除 · 逐张核对"
        case unmatched = "未匹配"
        case ambiguous = "身份或主照片不确定"
        case localConflict = "先解决 Luma 评分冲突"
    }

    let id = UUID()
    let path: String
    let shot: Shot?
    let main: CatalogPhoto?
    let local: RatingState?
    let version: Set<UUID>
    let status: Status
    var lightroom: Int? { main?.rating }
}

// The original Lightroom value and the confirmed Luma value may still differ.
// Nothing here implies a successful write-back to Lightroom.
struct CatalogBinding: Codable, Equatable {
    let image: Int64
    let path: String
    let photo: String
    let lightroom: Int
    let luma: Int
    let version: Set<UUID>
}

extension CatalogBinding {
    // Use a separate read-only connection for automatic background scans.
    static func read(_ catalog: URL, library: URL) throws -> [Int64: CatalogBinding] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(library.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            throw fault("无法读取本机评分库")
        }
        return try read(catalog, db: db)
    }

    static func read(_ catalog: URL, db: OpaquePointer) throws -> [Int64: CatalogBinding] {
        var q: OpaquePointer?
        defer { sqlite3_finalize(q) }
        let sql = "SELECT payload FROM catalog_binding WHERE catalog=?"
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK,
              sqlite3_bind_text(q, 1, catalog.path, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
        else { throw fault("无法读取主照片关联") }
        let decoder = JSONDecoder()
        var result = [Int64: CatalogBinding]()
        while true {
            let step = sqlite3_step(q)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw fault("读取主照片关联失败") }
            let data = Data(bytes: sqlite3_column_blob(q, 0), count: Int(sqlite3_column_bytes(q, 0)))
            let binding = try decoder.decode(CatalogBinding.self, from: data)
            result[binding.image] = binding
        }
    }
}

struct CatalogReview {
    let catalog: URL
    let rows: [CatalogRow]
    enum Choice { case luma, lightroom, highest }
    private(set) var choices = [UUID: Choice]()

    mutating func chooseConflicts(_ source: Choice) {
        for row in rows where row.status == .conflict { choose(source, for: row) }
    }

    mutating func choose(_ source: Choice?, for row: CatalogRow) {
        guard row.status == .conflict || (row.status == .clear && source != .highest) else { return }
        choices[row.id] = source
    }

    func selection(_ row: CatalogRow) -> Int? {
        guard let local = row.local, let remote = row.lightroom else { return nil }
        switch row.status {
        case .equal, .keepLuma: return local.stars
        case .keepLightroom: return remote
        case .conflict, .clear:
            switch choices[row.id] {
            case .luma: return local.stars
            case .lightroom: return remote
            case .highest: return max(local.stars, remote)
            case nil: return nil
            }
        default: return nil
        }
    }
}

extension Browser {
    func catalogReview() throws -> CatalogReview {
        guard !macLoading, let catalog = mac.catalog else { throw fault("请先读取指定的 Lightroom 目录") }
        let bindings = try db.identities.catalogBindings(catalog)
        let snapshot = RatingSnapshot(db, includingPrevious: false)
        var rows = [CatalogRow]()
        var groups = mac.catalogData
        var seen = Set<String>(), ambiguous = Set<String>()
        let managed = mac.managedPhotos
        for shot in managed where mac.ratings[shot.id] != nil {
            if let digest = shot.evidence?.digest, !seen.insert(digest).inserted { ambiguous.insert(digest) }
        }
        for shot in managed {
            let group = groups.removeValue(forKey: shot.id)
            let main = group?.main(shot)
            let local = snapshot.rating(shot)
            let status: CatalogRow.Status
            if let main, let digest = db.identities.corrections.sharedDigest(shot),
               digest == db.identities.initialPhoto[shot.id], !ambiguous.contains(digest) {
                if let saved = bindings[main.id] {
                    status = saved.photo == digest && saved.path == shot.path(main.name) ? .reviewed : .ambiguous
                }
                else if local.conflict != nil { status = .localConflict }
                else if local.stars == main.rating { status = .equal }
                else if local.stars == 0 { status = local.choices.isEmpty ? .keepLightroom : .clear }
                else if main.rating == 0 { status = .keepLuma }
                else { status = .conflict }
            } else {
                status = group == nil ? .unmatched : .ambiguous
            }
            rows.append(CatalogRow(path: shot.path(shot.photoName ?? shot.main), shot: shot, main: main,
                                   local: local, version: db.identities.version[db.identity(shot)] ?? [], status: status))
        }
        for (key, group) in groups.sorted(by: { $0.key < $1.key }) {
            let folder = (key as NSString).deletingLastPathComponent
            for photo in group.originals {
                rows.append(CatalogRow(path: folder + "/" + photo.name, shot: nil, main: photo,
                                       local: nil, version: [], status: .unmatched))
            }
        }
        return CatalogReview(catalog: catalog, rows: rows)
    }

    func acceptCatalog(_ review: CatalogReview) throws {
        guard !macLoading, let catalog = mac.catalog, catalog == review.catalog else {
            throw fault("Lightroom 目录已切换，请重新核对")
        }
        let currentData = try LocalIndex.catalogInfo(catalog)
        let snapshot = RatingSnapshot(db, includingPrevious: false)
        var decisions = [(binding: CatalogBinding, edit: RatingChange?)]()
        var undo = [UndoEntry]()
        for row in review.rows {
            guard let stars = review.selection(row), let shot = row.shot, let main = row.main,
                  let evidence = shot.evidence else { continue }
            guard !mac.previousOnly.contains(shot.id),
                  db.identities.corrections.sharedDigest(shot) != nil, currentData[shot.id]?.main(shot) == main,
                  try PhotoEvidence.read(file(row.path), cached: evidence) == evidence,
                  snapshot.rating(shot) == row.local, (db.identities.version[evidence.digest] ?? []) == row.version
            else { throw fault("主照片或评分已变化，请重新核对") }
            let edit = try stars == row.local?.stars ? nil : db.change(shot, to: stars, source: "LrC · " + catalog.path)
            let binding = CatalogBinding(image: main.id, path: row.path, photo: evidence.digest,
                                         lightroom: main.rating, luma: stars, version: edit.map { [$0.id] } ?? row.version)
            decisions.append((binding, edit))
            if let edit { undo.append(UndoEntry(shot, edit)) }
        }
        guard !decisions.isEmpty else { return }
        if try db.identities.catalogBindings(catalog).isEmpty {
            try Ratings.writeBackup(db.db, to: db.directory.appendingPathComponent("Before-LrC-" + UUID().uuidString))
        }
        try db.identities.accept(catalog, decisions)
        history.append(contentsOf: undo)
        recount()
        rebuild(current?.id, at: index)
    }
}
