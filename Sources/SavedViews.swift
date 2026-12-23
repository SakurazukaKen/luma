import Foundation

extension PhotoRule {
    static func validateBackground(_ name: String) throws {
        guard PhotoCollection.portable(name, limit: 77), name.utf8.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8)
        else { throw fault("背景名称限 1–77 个可见字符，请勿填写路径") }
    }
}

extension Filter {
    var supportsSavedView: Bool {
        [Filter.all, .unrated, .rated, .three, .four, .five, .pairs, .ratingConflict].contains(self)
    }
}

extension PhotoSearch {
    var poseTerms: [String] {
        (include + exclude).compactMap {
            guard case .pose(let tag) = $0 else { return nil }
            return tag
        }
    }
}

// A name denotes a smart album. A bookmark stores identity instead of an
// index, relative filename, path, media revision or layout preference.
struct SavedView: Codable, Identifiable {
    enum Scope: String, Codable { case all, mac, nas }
    enum Order: String, Codable, CaseIterable {
        case timeDescending, timeAscending, filenameAscending, filenameDescending, ascending, descending

        var title: String {
            switch self {
            case .timeDescending: return "拍摄时间 · 从新到旧"
            case .timeAscending: return "拍摄时间 · 从旧到新"
            case .filenameAscending: return "文件名 · 升序"
            case .filenameDescending: return "文件名 · 降序"
            case .ascending: return "路径升序"
            case .descending: return "路径降序"
            }
        }
    }

    var id = UUID()
    var name: String?
    var scope = Scope.all
    var day: String?
    var filter = Filter.all
    var order = Order.descending
    var search: PhotoSearch
    var photo: String?
    var hidden: Bool?
    var localRevision: Bool?
    var semantic: SemanticQuery?
    #if LUMA2
    var people: SavedPeople?
    #endif

    // Legacy shared views only understand path order and a single collection.
    // Never publish a weakened condition set to a client that cannot apply it.
    var localOnly: Bool {
        if semantic != nil || localRevision == true || order != .ascending && order != .descending || search.albums != nil { return true }
        #if LUMA2
        if people != nil { return true }
        if search.any && Set(search.include.map { SearchDraft.Row($0).field }).count > 1 { return true }
        if search.include.filter(\.isDate).count > 1 { return true }
        #endif
        return (search.include + search.exclude).contains {
            guard case .day(let a, let b) = $0 else { return false }
            return (a?.count ?? 0) > 10 || (b?.count ?? 0) > 10
        }
    }

    func shared(photos: Set<String>) -> SavedView {
        var value = self
        if let photo, scope == .mac || !photos.contains(photo) {
            value.photo = nil
            value.hidden = true
        }
        return value
    }

    func validate() throws {
        #if LUMA2
        if let people {
            guard (1...12).contains(people.ids.count), Set(people.ids).count == people.ids.count,
                  people.anchors.count == people.ids.count, people.excluded.isSubset(of: people.ids)
            else { throw fault("请重新选择人物") }
        }
        #endif
        if case .temporary = semantic { throw fault("临时参考图不能保存，请改用图库照片") }
        guard filter.supportsSavedView else {
            throw fault("备份、拷贝和 Lightroom 筛选仅限本机，请先切换到图库筛选")
        }
        if let name, !PhotoCollection.valid("album:" + name) { throw fault("相册名称限 1–80 个可见字符") }
        let rules = search.include + search.exclude
        guard rules.count <= 32, try JSONEncoder().encode(self).count <= 3500 else {
            throw fault("条件过长，请精简后再保存")
        }
        let values = try rules.compactMap { rule -> String? in
            switch rule {
            case .text(let s), .path(let s), .filename(let s), .camera(let s), .lens(let s): return s
            case .background(let s):
                try PhotoRule.validateBackground(s)
                return nil
            case .pose(let tag):
                guard ManualPose.validTag(tag) else { throw fault("每项填写一个姿势标签，限 1–40 字，不能包含路径") }
                return nil
            default: return rule.person?.1
            }
        } + [day].compactMap { $0 }
        guard values.allSatisfy({ PhotoCollection.portable($0, limit: 256) })
        else { throw fault("请使用相对目录或简短关键字，绝对路径留在本机") }
    }
}

private struct ViewPage: VersionPage {
    struct Row: Decodable {
        let seq: Int
        let view: SavedView
    }
    let rows: [Row]
    let reset, complete: Bool
}

extension Ratings {
    func prepareViews() throws {
        try payloads(SavedView.self, """
            CREATE TABLE IF NOT EXISTS saved_view(id TEXT PRIMARY KEY, remote INTEGER, payload TEXT NOT NULL)
            """)
    }

    func saveView(_ view: SavedView, sharePoseTerms: Bool = false) throws {
        try view.validate()
        guard view.localOnly || sharePoseTerms || view.search.poseTerms.isEmpty else {
            throw fault("请先核对并同意同步姿势搜索词")
        }
        // Shared entries are immutable. An explicit Mac update shadows the
        // prior entry locally and must survive a delayed echo or full replay.
        let sql: String
        if view.localRevision == true {
            sql = "INSERT INTO saved_view(id,remote,payload) VALUES(?,-1,?) ON CONFLICT(id) DO UPDATE SET remote=-1,payload=excluded.payload"
        } else if view.localOnly {
            sql = "INSERT INTO saved_view(id,remote,payload) VALUES(?,-1,?)"
        } else {
            sql = "INSERT INTO saved_view(id,payload) VALUES(?,?)"
        }
        try payloads(SavedView.self, sql,
                     [view.id.uuidString, String(decoding: try JSONEncoder().encode(view), as: UTF8.self)])
    }

    func savedViews() throws -> [SavedView] {
        try payloads(SavedView.self, """
            SELECT payload FROM saved_view ORDER BY (remote IS NULL OR remote=-1) DESC,CASE WHEN remote>0 THEN remote END DESC,rowid DESC
            """)
    }

    func exchangeViews(_ device: LibraryDevice, photos: Set<String>, flag: StopFlag = StopFlag()) throws {
        // Older cursors may have advanced past unsupported person or scene rules.
        let cursor = try owner {
            try payloads(SavedView.self, """
                SELECT payload FROM saved_view JOIN person_color_cursor USING(id)
                WHERE stream='views.personPoses' AND remote > 0
                """).first?.id.uuidString
        }
        try exchangeVersions(device, operation: "views.sync", flag: flag, cursor: cursor,
                             options: ["personColors": true, "sceneMarks": true, "personPoses": true], pending: {
            return try payloads(SavedView.self,
                    "SELECT payload FROM saved_view WHERE remote IS NULL ORDER BY rowid LIMIT 64")
                    .map { $0.shared(photos: photos) }
        }, apply: { (page: ViewPage) in
            if page.reset {
                // A restored server may have reused sequence numbers. Keep
                // local and pending data, but reset the ordering checkpoint.
                try payloads(SavedView.self, "UPDATE saved_view SET remote=0 WHERE remote>0")
            }
            for row in page.rows {
                #if LUMA2
                guard row.view.people == nil else { throw fault("人物相册仅限本机") }
                #endif
                guard row.view.semantic == nil && row.view.localRevision == nil else {
                    throw fault("共享相册包含仅限本机的条件")
                }
                // A redacted echo must not erase the local identity.
                try payloads(SavedView.self, """
                    INSERT INTO saved_view(id,remote,payload) VALUES(?,?,?)
                    ON CONFLICT(id) DO UPDATE SET remote=excluded.remote WHERE saved_view.remote IS NOT -1
                    """, [row.view.id.uuidString, String(row.seq),
                          String(decoding: try JSONEncoder().encode(row.view), as: UTF8.self)])
            }
            let next = page.rows.last?.view.id.uuidString
            if let next {
                try payloads(SavedView.self, "INSERT OR REPLACE INTO person_color_cursor VALUES('views.personPoses',?)", [next])
            }
            return next
        })
    }
}
