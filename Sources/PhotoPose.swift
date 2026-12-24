import AppKit

private extension AnalysisAccess {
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

    func checkedAccess(in browser: Browser, verified: Shot?) throws -> AnalysisAccess? {
        guard current(in: browser, verified: verified), let selected = browser.current else { return nil }
        var policy = try browser.photoPoseAccess(for: source)
        #if LUMA2
        if policy.liftBrowseOnlyForPose(selected), let verified,
           let frame = try browser.db.expectedReadOnlyFrame(selected), frame != verified.frameVersion { return nil }
        guard policy.shared == access.shared, policy.allows(selected), policy.allows(verified ?? source) else { return nil }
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
    fileprivate func photoPoseAccess(for shot: Shot) throws -> AnalysisAccess {
        #if LUMA2
        guard sharedSync != nil else { return try currentAnalysisAccess() }
        let library = try SharedLibrary(db.url)
        if shot.sharedRevision == nil, shot.sharedDigests == nil, try library.protection()?.pending != true {
            let access = try analysisAccessReader(duringPhotoPose: true)()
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
            let generation = photoPoseGeneration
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
                              !flag.value, photoPoseGeneration == generation,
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
                        guard let latest = try authorized(photo), try latest.stillShows(photo, stamps: comparison.stamps) else {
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
            pending.group.notify(queue: .main) { [weak self, weak parent = window, root, photoPoseGeneration] in
                guard let self, photoPoseTask === flag else { return }
                photoPoseTask = nil
                guard self.root == root, self.photoPoseGeneration == photoPoseGeneration,
                      window === parent, current?.cacheID == selected.cacheID else { return }
                showPhotoPose(detect: detect, present: present)
            }
        } catch { toast(error.localizedDescription) }
    }
}
