import AppKit

private extension AnalysisAccess {
    // Only this manual request can use the selected read-only copy.
    mutating func liftBrowseOnlyForPose(_ shot: Shot) -> Bool {
        browseOnly.remove(shot.id) != nil
    }

    func stillAllowsPose(_ shot: Shot, under policy: AnalysisAccess) -> Bool {
        // Loading the inventory changes management status, not AI permissions.
        var current = policy
        current.browseOnly = browseOnly
        return current == self && allows(shot)
    }
}

// A temporary comparison reads only the selected copy. Its proof never
// changes the browsing journal or grants permission to manage originals.
struct PhotoPoseSelection {
    private let root: String
    let source: Shot
    let access: AnalysisAccess
    private let expected: String?
    #if LUMA2
    private var pending: SourceOrder?

    func resolved(_ previous: RatingSnapshot) throws -> Shot {
        guard let pending else { return source }
        guard let photo = pending.checked(source, cached: previous.cached[source.id]) else {
            throw fault("当前照片尚未核实，请等目录加载完成后重试")
        }
        return photo
    }
    #endif

    init(_ shot: Shot, in browser: Browser) throws {
        source = shot
        root = browser.root
        let policy = try browser.currentAnalysisAccess()
        #if LUMA2
        if shot.unidentified == true, let listing = browser.currentSource, listing.firstScreen,
           listing.folder.root == root, let order = listing.folder.order {
            pending = order
        }
        var temporary = policy
        let readOnly = temporary.liftBrowseOnlyForPose(shot)
        expected = readOnly ? try browser.db.expectedReadOnlyFrame(shot) : shot.frameVersion
        access = temporary
        #else
        expected = shot.frameVersion
        access = policy
        #endif
        guard access.allows(shot) else { throw fault("当前副本已排除 AI 分析或已删除") }
    }

    func current(in browser: Browser, verified: Shot? = nil) -> Bool {
        guard browser.root == root, let current = browser.current, current.id == source.id else { return false }
        if let verified {
            guard verified.id == source.id, let version = verified.frameVersion,
                  expected == nil || version == expected else { return false }
        }
        #if LUMA2
        if pending != nil {
            guard current.files == source.files else { return false }
            if let verified, current.unidentified != true {
                if let key = current.browseID { return key == verified.browseVersion?.key }
                return current.frameVersion == verified.frameVersion
            }
            return true
        }
        #endif
        return current.cacheID == source.cacheID
    }

    func stillAllowed(in browser: Browser) throws -> Bool {
        try access.stillAllowsPose(source, under: browser.currentAnalysisAccess())
    }
}

extension Browser {
    var convertingPose: Bool { photoPoseTask != nil }

    // Explicitly requested on the current copy. Moving to another picture,
    // replacing the library or revoking access cancels this request.
    func showPhotoPose(detect: ((CGImage) throws -> [PoseDetection])? = nil,
                       present: ((PosePhotoBridge) -> Void)? = nil) {
        guard !convertingPose, !PoseWindow.shared.isPresenting else { return }
        #if LUMA2
        guard !clearingPoseCache else { return toast("正在清除白模缓存，请稍后重试") }
        #endif
        guard let selected = current else { return toast("请先选一张照片") }
        guard !clearingAnalysis, !transfers.busy, copying == nil, sharedSync == nil
        else { return toast("请等待传输、同步或清理完成，再识别姿势") }
        do {
            let selection = try PhotoPoseSelection(selected, in: self)
            let access = selection.access
            guard let parent = window else { throw fault("请回到当前照片后重新识别姿势") }
            #if LUMA2
            let previous = RatingSnapshot(db)
            #endif
            let directory = db.directory
            let generation = photoPoseGeneration
            let flag = StopFlag()
            #if LUMA2
            flag.pausedByTask = { [holds] in holds.holds(.pose) }
            #endif
            photoPoseTask = flag
            stopSlide()
            DispatchQueue.global(qos: .userInitiated).async { [weak self, weak parent] in
                let work = Result {
                    try flag.checkpoint()
                    let authorized = { (verified: Shot?) in
                        try DispatchQueue.main.sync { [weak self, weak parent] in
                            guard let self, let parent, window === parent, photoPoseTask === flag,
                                  !flag.value, selection.current(in: self, verified: verified), photoPoseGeneration == generation,
                                  !clearingAnalysis, !transfers.busy, copying == nil else { return false }
                            return try selection.stillAllowed(in: self)
                        }
                    }
                    #if LUMA2
                    return try SemanticIndex.preparePhotoPose(selection, previous: previous, flag: flag,
                        in: directory, access: access, detect: detect, authorized: authorized)
                    #else
                    let photo = selection.source
                    let comparison = try SemanticIndex.temporaryPoseComparison(
                        on: photo, in: directory, access: access, detect: detect, authorized: { try authorized(photo) })
                    return (photo, comparison)
                    #endif
                }
                DispatchQueue.main.async { [weak self, weak parent] in
                    guard let self, photoPoseTask === flag else { return }
                    photoPoseTask = nil
                    guard !flag.value, selection.current(in: self), let parent, window === parent,
                          !PoseWindow.shared.isPresenting else { return }
                    do {
                        let (photo, comparison) = try work.get()
                        let bridge = try PosePhotoBridge(browser: self, shot: photo, access: access,
                            generation: generation, content: .comparison(comparison), selection: selection)
                        if let present { return present(bridge) }
                        guard parent.isVisible, parent.attachedSheet == nil, NSApp.modalWindow == nil else {
                            throw fault("请回到当前照片后重新识别姿势")
                        }
                        PoseWindow.shared.show(from: parent, db: db, photo: bridge)
                    } catch { toast(error.localizedDescription) }
                }
            }
        } catch { toast(error.localizedDescription) }
    }
}
