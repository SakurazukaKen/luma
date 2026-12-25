#if LUMA2
import Foundation

// The sidebar may be on a parent directory, or on All. Neither can be
// reconstructed from the physical path of the preferred copy.
struct BrowsePosition {
    let path: String
    let identity: String?
    let folder: String?

    init?(lastKey: String) {
        guard let last = prefs.string(forKey: lastKey) else { return nil }
        path = last
        let saved = prefs.object(forKey: "browse." + lastKey) as? [String: String]
        identity = saved?["path"] == last ? saved?["identity"] : nil
        folder = saved?["path"] == last ? saved?["folder"] : nil
    }
}

extension Browser {
    var browsesIndex: Bool {
        !singlePhoto && ((unified && sharedCheckpoint != nil) || (root.isEmpty && onMac))
    }

    func rememberBrowsePosition(_ photo: Shot) {
        guard browsesIndex else { return }
        let key = "browse." + lastKey
        guard day == nil, query.isEmpty, searchOrder == nil else {
            prefs.removeObject(forKey: key)
            return
        }
        prefs.set(["folder": folderPath, "path": photo.id, "identity": db.identity(photo)], forKey: key)
        if prefs.object(forKey: dayKey) != nil { prefs.removeObject(forKey: dayKey) }
    }

    // Called after recount, once the current inventory has built the folder
    // tree. A Mac-only selection may still be missing from the first snapshot.
    func openingPhoto(_ position: BrowsePosition) -> String? {
        let copies = position.identity.map { combined.copies($0) } ?? []
        let photo = copies.first(where: { $0.id == position.path }) ?? copies.first ??
            scopePhotos.first(where: { $0.id == position.path })
        if macLoading {
            if photo == nil { return nil }
            if let folder = position.folder, !folder.isEmpty, folderTree.parents[folder] == nil { return nil }
        }

        var folder = position.folder ?? ""
        if position.folder == nil, let photo, exclusion(photo.folder) == nil {
            // Older builds stored only the path. Infer a folder only when
            // there is a single unambiguous location in this library.
            let paths = folderTree.locations.paths(photo)
            if paths.count == 1 { folder = paths[0] }
        }
        if !folder.isEmpty, folderTree.parents[folder] != nil,
           folderTree.locations.directories(folder).contains(where: { exclusion($0) == nil }) {
            folderPath = folder
            previousFolderPath = folder
        }
        return photo?.id ?? position.path
    }
}
#endif
