import AppKit

private extension AnalysisAccess {
    func requirePoseAccess(_ shot: Shot) throws {
        guard allows(shot) else {
            throw visible(shot) ? PhotoInputIssue.excluded : PhotoInputIssue.deleted
        }
    }

    // Only this manual request can use the selected read-only copy.
    mutating func liftBrowseOnlyForPose(_ shot: Shot) -> Bool {
        browseOnly.remove(shot.id) != nil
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

    func resolved(_ previous: RatingSnapshot, loaded: () throws -> Shot?) throws -> Shot {
        guard let pending else { return source }
        guard let photo = try pending.checked(source, cached: previous.cached[source.id]) ?? loaded() else {
            throw fault("无法核实当前照片，请刷新文件夹后重新选择")
        }
        return photo
    }
    #endif

    init(_ shot: Shot, in browser: Browser) throws {
        source = shot
        root = browser.root
        let policy = try browser.photoPoseAccess(for: shot)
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
        try access.requirePoseAccess(shot)
    }

    func current(in browser: Browser, verified: Shot? = nil) -> Bool {
        guard browser.root == root, let current = browser.current, current.id == source.id else { return false }
        if let verified {
            guard verified.id == source.id, let version = verified.frameVersion,
                  expected == nil || version == expected else { return false }
        }
        #if LUMA2
        guard current.photoName == source.photoName, current.jpg == source.jpg else { return false }
        if pending != nil, verified == nil || current.unidentified == true { return true }
        // A directory refresh can replace the browsing key with the digest of
        // exactly the same pair. Prefer both digests as soon as they exist.
        let reference = verified ?? source
        if let frame = reference.frameVersion, let live = current.frameVersion {
            return frame == live
        }
        if let key = reference.browseVersion?.key {
            return key == current.browseVersion?.key
        }
        #endif
        return current.cacheID == source.cacheID
    }

    func checkedAccess(in browser: Browser, verified: Shot?) throws -> AnalysisAccess? {
        guard let selected = browser.current, browser.root == root, selected.id == source.id else { return nil }
        guard current(in: browser, verified: verified) else { throw PhotoInputIssue.changed }
        var policy = try browser.photoPoseAccess(for: source)
        #if LUMA2
        if policy.liftBrowseOnlyForPose(selected), let verified,
           let frame = try browser.db.expectedReadOnlyFrame(selected), frame != verified.frameVersion { throw PhotoInputIssue.changed }
        guard policy.shared == access.shared else { return nil }
        try policy.requirePoseAccess(selected)
        try policy.requirePoseAccess(verified ?? source)
        #else
        guard policy == access, policy.allows(source) else { return nil }
        #endif
        return policy
    }
}

struct PhotoPoseWait: Error {
    let group: DispatchGroup

    static func untilFinished(_ group: inout DispatchGroup?) throws -> Never {
        if let group { throw PhotoPoseWait(group: group) }
        let gate = DispatchGroup()
        gate.enter()
        group = gate
        throw PhotoPoseWait(group: gate)
    }

    // Only a worker waits. Keep its decoded input or response and repeat
    // just the policy check when the shared inventory finishes.
    static func check<T>(_ flag: StopFlag, afterWait: () throws -> Void = {}, _ body: () throws -> T) throws -> T {
        while true {
            try flag.checkpoint()
            do { return try DispatchQueue.main.sync(execute: body) }
            catch let pending as PhotoPoseWait {
                while pending.group.wait(timeout: .now() + 0.1) == .timedOut { try flag.checkpoint() }
                try flag.checkpoint()
                try afterWait()
            }
        }
    }
}

extension Browser {
    func photoPoseRulesChanged() {
        guidedPreview?.recheckPresentation()
        guard let photoPoseTask, let current,
              AnalysisAccess(folders: localAIExcluded.union(sharedAIExcluded)).exclusion(current.folder) != nil else { return }
        photoPoseTask.stop()
        self.photoPoseTask = nil
        toast(PhotoInputIssue.excluded.localizedDescription)
    }

    fileprivate func photoPoseAccess(for shot: Shot) throws -> AnalysisAccess {
        #if LUMA2
        try AnalysisAccess(folders: localAIExcluded.union(sharedAIExcluded)).requirePoseAccess(shot)
        guard sharedSync != nil else { return try currentAnalysisAccess() }
        let library = try SharedLibrary(db.url)
        if shot.sharedRevision == nil, shot.sharedDigests == nil, try library.protection()?.pending != true {
            let access = try analysisAccessReader(readingSnapshot: true)()
            if access.canCachePhotoPose(shot) { return access }
        }
        try PhotoPoseWait.untilFinished(&photoPoseSync)
        #else
        return try currentAnalysisAccess()
        #endif
    }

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
        guard !clearingAnalysis, !transfers.busy, copying == nil
        else { return toast("请等待传输、同步或清理完成，再识别姿势") }
        do {
            let selection = try PhotoPoseSelection(selected, in: self)
            let access = selection.access
            guard let parent = window else { throw fault("请回到当前照片后重新识别姿势") }
            #if LUMA2
            let previous = RatingSnapshot(db)
            #endif
            let directory = db.directory
            let generation = manualReadGeneration
            let flag = StopFlag()
            #if LUMA2
            flag.pausedByTask = { [holds] in holds.holds(.pose) }
            #endif
            photoPoseTask = flag
            stopSlide()
            DispatchQueue.global(qos: .userInitiated).async { [weak self, weak parent] in
                func authorized(_ verified: Shot?) throws -> AnalysisAccess? {
                    try PhotoPoseWait.check(flag) { [weak self, weak parent] in
                        guard let self, let parent, window === parent, photoPoseTask === flag,
                              !flag.value, manualReadGeneration == generation,
                              !clearingAnalysis, !transfers.busy, copying == nil else { return nil }
                        return try selection.checkedAccess(in: self, verified: verified)
                    }
                }
                do {
                    #if LUMA2
                    let (photo, comparison) = try SemanticIndex.preparePhotoPose(selection, previous: previous, flag: flag,
                        in: directory, detect: detect, loaded: {
                            try PhotoPoseWait.check(flag) { [weak self] in
                                guard let self, photoPoseTask === flag, selection.current(in: self),
                                      let current else { return nil }
                                if current.unidentified != true { return current }
                                if scanning != nil { try PhotoPoseWait.untilFinished(&photoPoseScan) }
                                return nil
                            }
                        }, authorized: authorized)
                    #else
                    let photo = selection.source
                    let comparison = try SemanticIndex.temporaryPoseComparison(
                        on: photo, in: directory, access: access, detect: detect, authorized: { try authorized(photo) != nil })
                    #endif
                    // A sync can start between the final file check and presentation.
                    try PhotoPoseWait.check(flag, afterWait: {
                        guard let latest = try authorized(photo), try latest.stillShows(
                            photo, stamps: comparison.stamps, readback: comparison.readback) else {
                            throw fault("无法核实原片，请刷新文件夹后重新选择")
                        }
                        _ = try SemanticIndex.temporaryPoseEpoch(on: photo, in: directory, access: latest)
                    }) { [weak self, weak parent] in
                        guard let self, photoPoseTask === flag else { return }
                        guard !flag.value, selection.current(in: self), let parent, window === parent,
                              !PoseWindow.shared.isPresenting else { photoPoseTask = nil; return }
                        let bridge = try PosePhotoBridge(browser: self, shot: photo, access: access,
                            generation: generation, content: .comparison(comparison), selection: selection)
                        if let present { photoPoseTask = nil; return present(bridge) }
                        guard parent.isVisible, parent.attachedSheet == nil, NSApp.modalWindow == nil else {
                            throw fault("请回到当前照片后重新识别姿势")
                        }
                        photoPoseTask = nil
                        PoseWindow.shared.show(from: parent, db: db, photo: bridge)
                    }
                } catch {
                    DispatchQueue.main.async { [weak self, weak parent] in
                        guard let self, photoPoseTask === flag else { return }
                        photoPoseTask = nil
                        if !flag.value, selection.current(in: self), window === parent { toast(error.localizedDescription) }
                    }
                }
            }
        } catch let pending as PhotoPoseWait {
            let flag = StopFlag()
            photoPoseTask = flag
            stopSlide()
            pending.group.notify(queue: .main) { [weak self, weak parent = window, root, manualReadGeneration] in
                guard let self, photoPoseTask === flag else { return }
                photoPoseTask = nil
                guard self.root == root, self.manualReadGeneration == manualReadGeneration,
                      window === parent, current?.cacheID == selected.cacheID else { return }
                showPhotoPose(detect: detect, present: present)
            }
        } catch { toast(error.localizedDescription) }
    }
}
