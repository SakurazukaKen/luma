import AppKit

enum MigrationScope: Equatable {
    case current, ratedBackup, stars(Int), catalogZero, unmanagedZero, unrated, all
    #if LUMA2
    case selectedFolder(String)
    #endif

    var requiresZero: Bool { [.catalogZero, .unmanagedZero, .unrated].contains(self) }

    func includes(_ s: Shot, _ db: Ratings) -> Bool {
        switch self {
        case .current: return false
        case .ratedBackup: return max(db.value(s), db.catalogStars[s.id] ?? 0) > 0
        case .stars(let minimum): return db.value(s) >= minimum
        case .catalogZero: return Filter.lrZero.accepts(s, db)
        case .unmanagedZero: return db.knownStars(s) == 0 && db.catalogStars[s.id] == nil
        case .unrated: return db.knownStars(s) == 0
        case .all: return true
        #if LUMA2
        case .selectedFolder: return true
        #endif
        }
    }
}

struct Candidates {
    var photos = [Shot]()
    var skipped = 0
    var summary: String { skipped > 0 ? "已跳过 \(skipped) 组排除目录中的照片" : "" }
}

extension Browser {
    var backingUpSelection: Bool {
        onMac || (combinesCopies && current.map { db.present.contains($0.id) } == true)
    }

    func candidates(_ scope: MigrationScope, skipCopied: Bool = false, backup: Bool = false, checkedOnly: Bool = false) -> Candidates {
        if singlePhoto { return Candidates() }
        if (onMac || backup) && mac.catalog == nil && scope.requiresZero { return Candidates() }
        func matchingSide(_ shot: Shot) -> Bool {
            #if LUMA2
            guard shot.unidentified != true else { return false }
            #endif
            return !mac.previousOnly.contains(shot.id) && (!combinesCopies || db.present.contains(shot.id) == backup)
        }
        if scope == .current {
            guard let current, matchingSide(current) else { return Candidates() }
            return Candidates(photos: [current])
        }
        var result = Candidates()
        var seen = Set<String>()
        #if LUMA2
        // A folder selected inside a search still represents search results.
        // Never turn those results into an exception to the exclusion rules.
        let searching = !query.isEmpty
        let source: [Shot]
        let includeExcluded: Bool
        if case .selectedFolder(let key) = scope {
            guard !searching, !key.isEmpty, key == folderPath else { return Candidates() }
            source = batchSelection.filter { folderTree.locations.contains($0, in: key) }
            includeExcluded = true
        } else {
            source = checkedOnly || searching || !checkedPhotos.isEmpty ? batchSelection : list
            includeExcluded = backup && !searching
        }
        #else
        let source = list
        let includeExcluded = backup
        #endif
        for s in source where matchingSide(s) && scope.includes(s, db) && seen.insert(s.id).inserted {
            if !includeExcluded && exclusion(s.folder) != nil { result.skipped += 1; continue }
            if skipCopied && db.onDisk(s) && (db.copies[s.id] == nil || db.copies[s.id] == db.value(s)) {
                continue
            }
            result.photos.append(s)
        }
        return result
    }
}

// Keep the displayed count, size and eventual transfer on the same snapshot.
final class ExportOptions: NSView {
    let popup = NSPopUpButton(frame: R(x: 86, y: 213, width: 300, height: 28))
    let skip = NSButton(checkboxWithTitle: "批量时跳过已按相同星级拷贝的照片", target: nil, action: nil)
    private let summary = NSTextField(labelWithString: "")
    private unowned let browser: Browser
    private var counting = StopFlag()
    private let sizes = DispatchQueue(label: "luma.export.sizes", qos: .utility)
    private(set) var queue = [(Shot, Int)]()

    init(_ browser: Browser, selected: Shot) {
        self.browser = browser
        super.init(frame: R(x: 0, y: 0, width: 404, height: 246))
        for n in 1...5 {
            #if LUMA2
            popup.addItem(withTitle: "已勾选 · \(n) 星及以上")
            #else
            popup.addItem(withTitle: "\(n) 星及以上")
            #endif
            popup.lastItem?.representedObject = MigrationScope.stars(n)
        }
        #if LUMA2
        if browser.query.isEmpty && !browser.folderPath.isEmpty {
            popup.addItem(withTitle: "本文件夹已勾选 · 含未评分和排除项")
            popup.lastItem?.representedObject = MigrationScope.selectedFolder(browser.folderPath)
        }
        #endif
        popup.addItem(withTitle: "当前照片 · " + selected.main)
        popup.lastItem?.representedObject = MigrationScope.current
        skip.state = .on
        skip.frame = R(x: 0, y: 154, width: 385, height: 24)
        summary.frame = R(x: 0, y: 184, width: 404, height: 22)
        summary.font = .systemFont(ofSize: 12)
        addSubview(summary)
        for control: NSControl in [popup, skip] {
            control.target = self
            control.action = #selector(updateSelection)
            addSubview(control)
        }
        updateSelection()
    }
    required init?(coder: NSCoder) { fatalError() }
    func stopCounting() { counting.stop() }

    @objc private func updateSelection() {
        guard let scope = popup.selectedItem?.representedObject as? MigrationScope else { return }
        skip.isEnabled = scope != .current
        let result = browser.candidates(scope, skipCopied: skip.state == .on, checkedOnly: true)
        queue = result.photos.map { ($0, browser.db.value($0)) }
        counting.stop()
        counting = StopFlag()
        let flag = counting
        let prefix = "\(queue.count) 组    \(result.summary)    "
        summary.stringValue = prefix + "正在统计容量…"
        sizes.async { [weak self] in
            var bytes: Int64 = 0
            var complete = true
            outer: for s in result.photos {
                for name in s.files {
                    if flag.value { return }
                    guard let n = try? file(s.path(name)).resourceValues(forKeys: [.fileSizeKey]).fileSize else {
                        complete = false
                        break outer
                    }
                    bytes += Int64(n)
                }
            }
            let size = complete ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) : "容量未知"
            DispatchQueue.main.async {
                if !flag.value { self?.summary.stringValue = prefix + size }
            }
        }
    }
}
