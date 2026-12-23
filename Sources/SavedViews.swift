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
    enum Order: String, Codable { case ascending, descending }

    var id = UUID()
    var name: String?
    var scope = Scope.all
    var day: String?
    var filter = Filter.all
    var order = Order.descending
    var search: PhotoSearch
    var photo: String?
    var hidden: Bool?

    func shared(photos: Set<String>) -> SavedView {
        var value = self
        if let photo, scope == .mac || !photos.contains(photo) {
            value.photo = nil
            value.hidden = true
        }
        return value
    }

    func validate() throws {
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
        guard sharePoseTerms || view.search.poseTerms.isEmpty else {
            throw fault("请先核对并同意同步姿势搜索词")
        }
        try payloads(SavedView.self, "INSERT INTO saved_view(id,payload) VALUES(?,?)",
                     [view.id.uuidString, String(decoding: try JSONEncoder().encode(view), as: UTF8.self)])
    }

    func savedViews() throws -> [SavedView] {
        try payloads(SavedView.self, """
            SELECT payload FROM saved_view ORDER BY remote IS NULL DESC,remote DESC,rowid DESC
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
                // A redacted echo must not erase the local identity.
                try payloads(SavedView.self, """
                    INSERT INTO saved_view(id,remote,payload) VALUES(?,?,?)
                    ON CONFLICT(id) DO UPDATE SET remote=excluded.remote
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
