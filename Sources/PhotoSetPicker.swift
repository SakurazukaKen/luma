import AppKit

struct PhotoSetPicker {
    let covers: Workspace
    let id: String
    var photos: [Shot]
    let title: String
    let root: String
    private let undoStart: Int
    private let selected: String?
    private let index: Int
    private let outer: (photos: [Shot], counts: SearchCounts, inventory: UUID, ratings: UInt64)?
    private let filter: Filter
    private let location: LocationFilter
    private let grid, strip, zoom: Bool
    private let offset: NSPoint
    private let gridY, stripX: CGFloat
    #if LUMA2
    private let checked: Set<String>
    #endif

    init(_ browser: Browser, covers: Workspace, group: SemanticPhotoSet) {
        self.covers = covers
        id = group.id
        photos = group.photos
        title = group.name + "  ·  " + (group.day ?? "日期未知")
        root = browser.root
        undoStart = browser.history.count
        selected = browser.current?.id
        index = browser.index
        let global = (covers.tool as? PhotoSetSession)?.entry == .library
        outer = global && !browser.searching && browser.usesSetPages ?
            (browser.list, browser.resultCounts, browser.combined.inventoryID, browser.db.identities.ratingRevision) : nil
        filter = browser.filter
        location = browser.locationFilter
        grid = browser.grid
        strip = browser.strip
        zoom = browser.zoom
        offset = browser.offset
        gridY = browser.gridY
        stripX = browser.stripX
        #if LUMA2
        checked = browser.checkedPhotos
        #endif
    }

    // The standard browser, menus and shortcuts must not apply source or
    // Lightroom criteria behind the picker, even for a stale menu item.
    func allows(_ filter: Filter) -> Bool {
        [.all, .unrated, .rated, .three, .four, .five].contains(filter)
    }

    func blocks(_ command: NSMenuItem) -> Bool {
        [18, 20, 94].contains(command.tag)
    }

    // A rating can remove a photo from the current star filter. Allow undo
    // against the whole set, but only for this visit and still-visible copies.
    func canUndo(in browser: Browser) -> Bool {
        guard browser.history.count > undoStart, let last = browser.history.last else { return false }
        let edits = last.batch.map { batch in
            Array(browser.history.reversed().prefix { $0.batch == batch })
        } ?? [last]
        guard edits.count <= browser.history.count - undoStart else { return false }
        let allowed = Set(browser.visibleSetMembers(photos).map(\.cacheID))
        return edits.allSatisfy { allowed.contains($0.shot.cacheID) }
    }

    func restoreView(in browser: Browser) {
        browser.grid = grid
        browser.strip = strip
        browser.filter = filter
        browser.locationFilter = location
        #if LUMA2
        browser.checkedPhotos = checked
        #endif
    }

    func restore(in browser: Browser) {
        restoreView(in: browser)
        (covers.tool as? PhotoSetSession)?.beginRestore()
        func finish() {
            if browser.current?.id == selected {
                browser.zoom = zoom
                browser.offset = offset
                browser.gridY = gridY
                browser.stripX = stripX
            }
            (covers.tool as? PhotoSetSession)?.resume()
        }
        // The album grid stays mounted. A visit with no edits need not
        // perform a second outer folder or semantic query to reveal it.
        if let outer, browser.combined.inventoryID == outer.inventory,
           browser.db.identities.ratingRevision == outer.ratings, !browser.searching {
            browser.list = outer.photos
            browser.resultCounts = outer.counts
            browser.index = index
            browser.updateInspector()
            browser.needsDisplay = true
            finish()
        } else {
            browser.rebuild(selected, at: index, afterSelection: finish)
        }
    }
}

extension Browser {
    var canFilterByLocation: Bool { !singlePhoto && setPicker == nil }

    var photoSetSession: PhotoSetSession? {
        (setPicker?.covers.tool as? PhotoSetSession) ?? (workspace?.tool as? PhotoSetSession)
    }

    var canEditSetSelection: Bool {
        setPicker == nil || photoSetSession?.checkMembership() == true
    }

    func pickPhotoSet(_ group: SemanticPhotoSet) {
        guard let covers = workspace else { return }
        // Keep the actual cover scroll view mounted for the return trip.
        setPicker = PhotoSetPicker(self, covers: covers, group: group)
        covers.content.isHidden = true
        workspace = nil
        window?.makeFirstResponder(self)
        filter = .all
        #if LUMA2
        checkedPhotos = []
        #endif
        locationFilter = .all
        strip = true
        switchMode(true)
        rebuild()
    }

    func returnToPhotoSets() {
        revealSetList()?.restore(in: self)
    }

    func revealSetList() -> PhotoSetPicker? {
        guard let picker = setPicker else { return nil }
        closeWorkspace()
        setPicker = nil
        workspace = picker.covers
        picker.covers.content.frame = workspaceFrame
        picker.covers.content.isHidden = false
        window?.makeFirstResponder(self)
        return picker
    }

    func discardSetPicker() {
        guard let picker = setPicker else { return }
        setPicker = nil
        picker.covers.tool?.stop()
        picker.covers.content.removeFromSuperview()
        if workspace == nil {
            searchField.isHidden = false
            inspectorView?.isHidden = inspectorMode == .tasks
            #if LUMA2
            searchPanel?.isHidden = false
            #endif
        }
    }

    // Do not revive a removed copy or silently substitute a new file at
    // its path. A paged source may hold members outside the loaded page.
    func visibleSetMembers(_ photos: [Shot]) -> [Shot] {
        guard let access = try? browsingAnalysisAccess() else { return [] }
        #if LUMA2
        lazy var folder = Set(currentSource?.folder.photos.map(\.cacheID) ?? [])
        #endif
        return RecycledCopies(directory: db.directory).visible(photos).filter { member in
            guard access.visible(member) else { return false }
            let id = db.identity(member)
            if combined.local.copies(id).contains(where: { $0.cacheID == member.cacheID }) { return true }
            #if LUMA2
            guard sharedCheckpoint?.revoked != true else { return false }
            if currentSource != nil { return folder.contains(member.cacheID) }
            #endif
            return combined.source.copies(id).contains { $0.cacheID == member.cacheID }
        }
    }

    // A cover already supplies the permitted, ordered members. The entry
    // query, folder page and its sort order only select covers.
    func filterSet(_ picker: PhotoSetPicker, keeping requested: String?, at fallback: Int, preserveView: Bool) {
        let keep = preserveView ? current?.id ?? requested : requested
        let result = SearchScope(self).run(visibleSetMembers(picker.photos), keep: keep, flag: StopFlag(), merge: false)
        list = result?.photos ?? []
        resultCounts = result?.counts ?? SearchCounts()
        #if LUMA2
        checkedPhotos.formIntersection(list.lazy.map(\.cacheID))
        #endif
        if preserveView, let selected = result?.selected {
            index = selected
            updateInspector()
            needsDisplay = true
        } else {
            gridY = 0
            select(result?.selected ?? fallback, reset: true)
        }
    }
}
