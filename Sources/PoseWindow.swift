import AppKit
import WebKit

// Only the bundled viewer is readable. The demo has no catalog, cookies or
// network dependencies. Hide the photo window even when presenting windowed.
final class PoseWindow: NSObject, NSWindowDelegate {
    static let shared = PoseWindow()
    private var window: NSWindow?
    private weak var library: NSWindow?
    var isPresenting: Bool { window != nil }

    private var source: PosePhotoBridge?

    func show(from parent: NSWindow, db: Ratings, photo: PosePhotoBridge? = nil) {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard let panel = makePanel(frame: parent.frame, db: db, photo: photo) else {
            let alert = NSAlert()
            alert.messageText = "未找到三维人体白模资源，请重新安装 Luma。"
            alert.runModal()
            return
        }

        library = parent
        parent.orderOut(nil)
        panel.makeKeyAndOrderFront(nil)
    }

    func makePanel(frame: NSRect, db: Ratings, photo: PosePhotoBridge? = nil,
                   destination: @escaping PoseExport.Destination = PoseExport.choose) -> NSWindow? {
        guard window == nil,
              let page = Bundle.main.url(forResource: "pose", withExtension: "html", subdirectory: "Pose")
        else { return nil }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if photo?.isPhotoSAM != true {
            let authorize: PoseExport.Authorization = { done in
                if let photo { photo.checkOutput(done) } else { done(true) }
            }
            let library = PoseLibraryBridge(db: db, page: page, authorize: authorize)
            for name in ["customPoses", "poseLooks", "poseHair"] {
                configuration.userContentController.addScriptMessageHandler(library, contentWorld: .page, name: name)
            }
            configuration.userContentController.addScriptMessageHandler(
                PoseExport(page: page, destination: destination, authorize: authorize), contentWorld: .page, name: "poseExport")
        }
        if let photo {
            configuration.userContentController.addScriptMessageHandler(photo, contentWorld: .page, name: photo.handlerName)
        }
        let viewer = WKWebView(frame: .zero, configuration: configuration)
        let panel = NSWindow(contentRect: frame,
                             styleMask: [.titled, .resizable, .closable],
                             backing: .buffered, defer: false)
        panel.title = "Luma · 三维人体白模"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentMinSize = NSSize(width: 680, height: 480)
        panel.contentView = viewer
        panel.setFrame(frame, display: false)
        source = photo
        photo?.install(page: page) { [weak self] in self?.endPresentation() }
        window = panel
        viewer.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        return panel
    }

    // Losing access must remove the comparison and any export sheet without
    // revealing the photo library to the person watching the presentation.
    private func endPresentation() {
        guard let window else { return }
        if source?.cancelledBySelection == true { return window.close() }
        let message = source?.endMessage ?? "授权或画面已变化，已停止展示。关闭此窗口将返回图库。"
        source?.stop()
        source = nil
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        let viewer = window.contentView as? WKWebView
        viewer?.stopLoading()
        viewer?.configuration.userContentController.removeAllScriptMessageHandlers()
        let cover = NSView()
        let notice = NSTextField(labelWithString: message)
        notice.font = .systemFont(ofSize: 16)
        notice.translatesAutoresizingMaskIntoConstraints = false
        cover.addSubview(notice)
        NSLayoutConstraint.activate([
            notice.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
            notice.centerYAnchor.constraint(equalTo: cover.centerYAnchor)
        ])
        window.contentView = cover
    }

    func windowWillClose(_ notification: Notification) {
        source?.stop()
        source = nil
        window?.contentView = nil
        library?.makeKeyAndOrderFront(nil)
        window = nil
    }
}

// A file-backed WKWebView cannot use browser storage or browser sessions
// for the local library. Only accept requests from this exact bundled page.
private final class PoseLibraryBridge: NSObject, WKScriptMessageHandlerWithReply {
    let db: Ratings
    let page: URL
    let authorize: PoseExport.Authorization
    private var lastSaved: UUID?
    private let styles = ["short","crop","long","waves","lowPony","pony","twin","bun","doubleBun","none"]
    private let faces = ["maid","lady","girl"]
    init(db: Ratings, page: URL, authorize: @escaping PoseExport.Authorization) {
        self.authorize = authorize
        self.db = db
        self.page = page
    }

    // One small local preference per Ratings database. This table is never
    // queried by pose sync and exposes no photo, person or path fields.
    private struct Looks: Codable {
        struct Choice: Codable {
            let name, figure, hair: String
            let face: String?
        }
        let selected: String
        let looks: [Choice]
    }

    // Reference presentations need only the public appearance identifiers, never
    // the character name or the user's last unrelated standalone selection.
    static func appearance(in db: Ratings, character: String) -> [String: String]? {
        guard let saved = try? db.payloads(Looks.self, "SELECT payload FROM local_pose_looks WHERE id=1").first,
              let choice = saved.looks.first(where: { $0.name == character }) else { return nil }
        var look = ["figure": choice.figure, "hair": choice.hair]
        if choice.figure == "sam" { look["face"] = choice.face ?? "maid" }
        return look
    }

    private func localLooks(_ request: [String: Any]) throws -> Any {
        try db.payloads(Looks.self, """
            CREATE TABLE IF NOT EXISTS local_pose_looks(id INTEGER PRIMARY KEY, payload TEXT NOT NULL)
            """)
        if request.isEmpty {
            let saved = try db.payloads(Looks.self, "SELECT payload FROM local_pose_looks WHERE id=1").first
            let data = try JSONEncoder().encode(saved ?? Looks(selected: "", looks: []))
            return try JSONSerialization.jsonObject(with: data)
        }
        guard request.count == 2, let selected = request["selected"] as? String,
              let rows = request["looks"] as? [[String: String]], rows.count <= 256 else {
            throw fault("搭配无效")
        }
        let figures = ["sam","lady","maid","miss","male","lad","girl","boy","kid","female","neutral"]
        var names = Set<String>()
        let choices = try rows.map { row -> Looks.Choice in
            let face = row["face"]
            guard row.count == (face == nil ? 3 : 4), let name = row["name"], PhotoCollection.portable(name, limit: 60),
                  names.insert(name).inserted, let figure = row["figure"], figures.contains(figure),
                  face == nil || (figure == "sam" && faces.contains(face ?? "")),
                  let hair = row["hair"], styles.contains(hair), figure != "neutral" || hair == "none" else {
                throw fault("搭配无效")
            }
            return Looks.Choice(name: name, figure: figure, hair: hair, face: face)
        }
        guard selected.isEmpty || names.contains(selected) else { throw fault("角色无效") }
        let data = try JSONEncoder().encode(Looks(selected: selected, looks: choices))
        try db.payloads(Looks.self, "INSERT OR REPLACE INTO local_pose_looks VALUES(1,?)",
                        [String(decoding: data, as: UTF8.self)])
        return true
    }

    private func hasFaceColumn() throws -> Bool {
        try !db.payloads(Int.self, "SELECT 1 FROM pragma_table_info('local_pose_hair') WHERE name='face'").isEmpty
    }

    private func savedAppearances() throws -> [[String:String]] {
        // Opening an old library should not write to it.
        let face = try hasFaceColumn() ? "face" : "'maid'"
        return try db.payloads([String:String].self, """
            SELECT json_object('id',id,'hair',hair,'face',\(face)) FROM local_pose_hair JOIN custom_pose USING(id)
            """)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.fromPosePage(page),
              let value = message.body as? [String: Any] else {
            return replyHandler(nil, "请求无效")
        }
        if message.name == "poseLooks" {
            do { replyHandler(try localLooks(value), nil) }
            catch { replyHandler(nil, "无法读写本机角色搭配") }
            return
        }
        // Only a version this window just saved can acquire a local
        // appearance. This small table is never read by pose sync.
        if message.name == "poseHair" {
            let face = value["face"] as? String
            guard value.count == (face == nil ? 2 : 3), faces.contains(face ?? "maid"),
                  let id = value["id"] as? String,
                  let lastSaved, id == lastSaved.uuidString,
                  let hair = value["hair"] as? String, styles.contains(hair) else {
                return replyHandler(nil, "姿势或造型无效")
            }
            do {
                try db.payloads(String.self, """
                    CREATE TABLE IF NOT EXISTS local_pose_hair(
                        id TEXT PRIMARY KEY, hair TEXT NOT NULL, face TEXT NOT NULL DEFAULT 'maid')
                    """)
                if try !hasFaceColumn() {
                    try db.payloads(String.self, "ALTER TABLE local_pose_hair ADD COLUMN face TEXT NOT NULL DEFAULT 'maid'")
                }
                try db.payloads(String.self, "INSERT OR REPLACE INTO local_pose_hair(id,hair,face) VALUES(?,?,?)",
                                [id,hair,face ?? "maid"])
                self.lastSaved = nil
                replyHandler(true,nil)
            } catch { replyHandler(nil,"无法在本机记住造型") }
            return
        }
        do {
            if value.isEmpty {
                let poses = try JSONEncoder().encode(db.customPoses())
                let hair = try? savedAppearances()
                replyHandler(["poses": try JSONSerialization.jsonObject(with: poses), "hair": hair ?? []], nil)
            } else {
                let payload = try JSONSerialization.data(withJSONObject: value)
                let pose = try JSONDecoder().decode(CustomPose.self, from: payload)
                authorize { [self] allowed in
                    guard allowed else { return replyHandler(nil, "授权或画面已变化") }
                    do {
                        try db.savePose(pose)
                        lastSaved = pose.id
                        replyHandler(["id": pose.id.uuidString], nil)
                    } catch { replyHandler(nil, "无法另存姿势") }
                }
            }
        } catch {
            replyHandler(nil, "无法读写自定义姿势")
        }
    }
}

// A comparison is pinned to its original frame and people. Temporary
// detections are never promoted to occurrences or sent to the catalog.
final class PosePhotoBridge: NSObject, WKScriptMessageHandlerWithReply {
    private let browser: Browser
    private let shot: Shot
    private let subjects: [PeopleEdit]
    private let selected: Int
    private let access: AnalysisAccess
    private let generation: UUID
    private let selection: PhotoPoseSelection?
    enum Content {
        case comparison(PoseComparison)
        case independent(PoseReferenceLibrary.Demonstration)
    }
    private var choices = [PoseComparison.Choice]()
    private let temporaryEpoch: Int64?
    private let guidedPhoto: Bool
    private let initialSubjectChosen: Bool
    private var projectionID = UUID()
    private enum SurfaceSource {
        case model(URL)
        #if LUMA2
        case cache
        #endif
    }
    private var offeredSurface: (position: Int, source: SurfaceSource)?
    #if LUMA2
    private var manualSAM: PoseComparison.ManualSAM?
    #endif
    // Active through preview, even after the sole reply is handed to the page.
    // Keep only the cancellation token, never the mesh, in the presentation.
    private var surfaceTask: StopFlag?
    private var surfaceReply: ((Any?, String?) -> Void)?
    private let demo: CustomPose.Snapshot?
    fileprivate var isPhotoSAM: Bool {
        #if LUMA2
        return selection != nil
        #else
        return false
        #endif
    }
    var handlerName: String {
        if isPhotoSAM { return "posePhotoSAM" }
        return demo == nil ? "posePhoto" : "poseDemo"
    }
    private var readback = PoseReadback()
    private var readbackPass = 0
    private let expected: [FileStamp]
    private let visual: VisualVersion
    private var checking = false
    private var timer: Timer?
    private var page: URL?
    private var onRevoked: (() -> Void)?
    fileprivate var cancelledBySelection: Bool { isPhotoSAM && browser.current?.id != shot.id }
    fileprivate private(set) var endMessage: String?

    init(browser: Browser, shot: Shot, edit: PeopleEdit? = nil, access: AnalysisAccess,
         generation: UUID, content: Content, selection: PhotoPoseSelection? = nil) throws {
        self.browser = browser
        self.shot = shot
        self.access = access
        self.generation = generation
        self.selection = selection
        subjects = try browser.db.people(on: shot)
        if let edit, !subjects.contains(edit) || edit.person?.role.isSubject != true {
            throw fault("人物已变化，请重新选择")
        }
        switch content {
        case .comparison(let photo):
            let choices = try photo.choices(in: browser.db, on: shot)
            self.choices = choices
            #if LUMA2
            if selection != nil {
                manualSAM = photo.manualSAM
                if !choices.contains(where: { $0.message.guide != nil }) {
                    manualSAM?.pending?.stop()
                    manualSAM?.pending = nil
                }
            }
            #endif
            initialSubjectChosen = edit != nil || choices.count == 1
            temporaryEpoch = photo.temporaryEpoch
            guidedPhoto = photo.temporaryEpoch != nil && photo.frame.model == RTMPose.guidedModel
            if let edit, let index = choices.firstIndex(where: { $0.subject == edit.id }) {
                selected = index
            } else {
                guard edit == nil, photo.temporaryEpoch != nil else { throw fault("请重新选择人物") }
                guard !choices.isEmpty else {
                    #if LUMA2
                    if selection != nil {
                        throw fault(photo.frame.detections.isEmpty
                            ? "SAM 原生网格生成失败，未识别到人物。请换一张人物清晰的照片。"
                            : "SAM 原生网格生成失败，未找到可选人物。请检查人物是否入镜，或已标为背景、忽略。")
                    }
                    #endif
                    throw fault(photo.frame.detections.isEmpty
                        ? "未识别到人物。请换一张人物清晰的照片。"
                        : "未找到可拟合的人物。请核对双肩、髋部是否入镜，或人物是否已标为背景、忽略。")
                }
                let primary = Set(subjects.filter { $0.person?.role == .primary }.map(\.id))
                selected = choices.firstIndex { $0.subject.map(primary.contains) == true }
                    ?? choices.firstIndex(where: \.hasTorso) ?? 0
            }
            demo = nil
            readback = photo.readback
            expected = photo.stamps
            visual = photo.frame.visual
        case .independent(let pose):
            guard let edit, let index = subjects.firstIndex(of: edit) else { throw fault("请重新选择人物") }
            selected = index
            temporaryEpoch = nil
            guidedPhoto = false
            initialSubjectChosen = false
            demo = pose.snapshot
            expected = pose.stamps
            visual = pose.visual
        }
        super.init()
        guard try validate() != nil else { throw fault("授权或人物已变化，请重新核对") }
    }

    private func confirmedCharacter(_ id: UUID) -> String? {
        guard let key = subjects.first(where: { $0.id == id })?.person?.cos?.character, !key.isEmpty,
              let entries = try? browser.db.cosLibrary.entries(),
              let entry = entries.first(where: { $0.type == .character && $0.id == key }),
              PhotoCollection.portable(entry.name, limit: 60),
              !entries.contains(where: { $0.type == .character && $0.id != key && $0.name == entry.name })
        else { return nil }
        return entry.name
    }

    private var currentFrame: Bool {
        if let selection { return selection.current(in: browser, verified: shot) }
        return browser.current?.id == shot.id && browser.current?.frameVersion == shot.frameVersion
    }

    private func validate() throws -> AnalysisAccess? {
        guard demo != nil || currentFrame,
              (selection == nil ? browser.analysisGeneration : browser.manualReadGeneration) == generation,
              !browser.clearingAnalysis, !browser.transfers.busy, browser.copying == nil,
              access.allows(shot), try browser.db.people(on: shot) == subjects else { return nil }
        if let selection { return try selection.checkedAccess(in: browser, verified: shot) }
        return try browser.currentAnalysisAccess() == access ? access : nil
    }

    // A pending check keeps the session alive, but cannot authorize a read
    // or deliver a result. Those boundaries require validate() to succeed.
    private func keepPresentation() -> Bool {
        do {
            if try validate() != nil { return true }
            revoke()
        } catch is PhotoPoseWait { return true }
        catch { revoke(error) }
        return false
    }

    func install(page: URL, onRevoked: @escaping () -> Void) {
        self.page = page
        self.onRevoked = onRevoked
        if guidedPhoto { browser.guidedPreview = self }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard keepPresentation() else { return }
            guard !checking else { return }
            checking = true
            check { [weak self] allowed, _ in
                guard let self, self.page != nil else { return }
                checking = false
                if !allowed { revoke() }
            }
        }
    }

    // A transient change can be undone before the next periodic file check.
    // Once the current selection or permission changes the old job stays gone.
    func recheckPresentation() {
        if page != nil { _ = keepPresentation() }
    }

    private func revoke(_ error: Error? = nil) {
        guard page != nil else { return }
        if isPhotoSAM {
            let issue = error as? PhotoInputIssue ?? .unverified
            endMessage = issue.localizedDescription + "。关闭此窗口将返回图库。"
        }
        let cover = onRevoked
        stop()
        cover?()
    }

    // A save sheet may outlive the original authorization. Recheck after
    // choosing the destination, before writing either export or custom pose.
    func checkOutput(_ done: @escaping (Bool) -> Void) {
        guard !isPhotoSAM, surfaceTask == nil else { return done(false) }
        check(output: true) { [weak self] allowed, _ in done(allowed && self?.surfaceTask == nil) }
    }

    private func check(output: Bool = false, offerSurface: Bool = false, chosenGuide: [String: [Double]]? = nil,
                       _ done: @escaping (Bool, SurfaceSource?) -> Void) {
        guard page != nil else { return done(false, nil) }
        let access: AnalysisAccess
        do {
            guard let approved = try validate() else { return done(false, nil) }
            access = approved
        } catch let pending as PhotoPoseWait {
            pending.group.notify(queue: .main) { [weak self] in
                guard let self else { return done(false, nil) }
                check(output: output, offerSurface: offerSurface, chosenGuide: chosenGuide, done)
            }
            return
        } catch { return done(false, nil) }
        // All choices belong to this one frame. Release also drops its lens value.
        let manual = isPhotoSAM
        let checkPhoto = temporaryEpoch != nil && !choices.isEmpty
        let focal35 = choices.first?.message.focal35
        let directory = browser.db.directory
        #if LUMA2
        let cache = manualSAM?.cache
        #endif
        let pass = readbackPass
        readbackPass += 1
        DispatchQueue.global(qos: .userInitiated).async { [access, shot, visual, expected, temporaryEpoch, readback] in
            let result = Result { () throws -> Bool in
                if let temporaryEpoch {
                    guard try SemanticIndex.allowsTemporaryPose(on: shot, in: directory, access: access,
                                                                epoch: temporaryEpoch, manual: manual)
                    else { return false }
                    if output {
                        guard try access.poseStamps(shot) == expected else { return false }
                        let input = try access.verifiedInput(shot, forPhotoPose: checkPhoto)
                        guard input.matchesPhotoPose(shot, visual: visual, focal35: focal35) else { return false }
                    }
                } else if output {
                    return try SemanticIndex(directory: directory).allowsPoseOutput(on: shot, access: access, visual: visual)
                }
                guard try access.stillShows(shot, stamps: expected, readback: readback, pass: pass)
                else { throw PhotoInputIssue.changed }
                return true
            }
            let source: SurfaceSource? = {
                guard (try? result.get()) == true, offerSurface else { return nil }
                #if LUMA2
                if let chosenGuide, cache?.rechecked(access)?.surface(guide: chosenGuide) != nil { return .cache }
                #endif
                return RTMPose.surfaceRuntime(access: access).map(SurfaceSource.model)
            }()
            DispatchQueue.main.async { [weak self] in
                guard let self, page != nil else { return done(false, nil) }
                do {
                    guard let latest = try validate() else { return done(false, nil) }
                    if manual && latest.token != access.token {
                        return check(output: output, offerSurface: offerSurface, chosenGuide: chosenGuide, done)
                    }
                    done(try result.get(), source)
                } catch is PhotoPoseWait {
                    check(output: output, offerSurface: offerSurface, chosenGuide: chosenGuide, done)
                } catch {
                    if manual { revoke(error) }
                    done(false, nil)
                }
            }
        }
    }

    func stop() {
        if browser.guidedPreview === self { browser.guidedPreview = nil }
        onRevoked = nil
        releasePhoto()
        page = nil
        timer?.invalidate()
        timer = nil
    }

    private func releasePhoto() {
        cancelSurface(discardPending: true)
        #if LUMA2
        manualSAM = nil
        #endif
        choices.removeAll()
        offeredSurface = nil
    }

    private func cancelSurface(discardPending: Bool = false) {
        #if LUMA2
        // A completed preview can be replaced without cancelling the other
        // candidates. Never hand off an in-flight decode to a new selection.
        if discardPending || surfaceReply != nil {
            manualSAM?.pending?.stop()
            manualSAM?.pending = nil
        }
        #endif
        surfaceTask?.stop()
        surfaceTask = nil
        let reply = surfaceReply
        surfaceReply = nil
        reply?(NSNull(), nil)
    }

    private func requestSurface(_ position: Int, reply: @escaping (Any?, String?) -> Void) {
        guard surfaceTask == nil, let offer = offeredSurface, position == offer.position,
              let temporaryEpoch, choices.indices.contains(position),
              let guide = choices[position].message.guide, keepPresentation() else { return reply(NSNull(), nil) }
        let focal35 = choices[position].message.focal35
        let task = StopFlag()
        surfaceTask = task
        surfaceReply = reply
        let directory = browser.db.directory
        #if LUMA2
        let manual = manualSAM
        let session = manual?.pending
        let selectable = choices.compactMap(\.message.guide)
        let pinnedLocal = manual?.cache != nil && shot.browseVersion != nil
        #else
        let pinnedLocal = false
        #endif
        let photoSAM = isPhotoSAM
        DispatchQueue.global(qos: .userInitiated).async { [weak self, shot, visual, expected] in
            func currentAccess() throws -> AnalysisAccess {
                let access = try PhotoPoseWait.check(task) { [weak self] in
                    guard let self, surfaceTask === task, let policy = try validate() else { throw fault("已停止") }
                    return policy
                }
                try task.checkpoint()
                guard try access.stillShows(shot, stamps: expected) else { throw PhotoInputIssue.changed }
                return access
            }

            // The initial read verified both the digest and lens. On a local
            // volume stillShows also checks ctime for both frame members.
            // Decode again only to send a new PNG or without that evidence.
            func verify(needsImage: Bool) throws -> CGImage? {
                let access = try currentAccess()
                guard try SemanticIndex.allowsTemporaryPose(on: shot, in: directory, access: access,
                                                            epoch: temporaryEpoch, manual: photoSAM)
                else { throw fault("授权或画面已变化") }
                if case .model(let runtime) = offer.source, RTMPose.surfaceRuntime(access: access) != runtime {
                    throw fault("网格资源已变化")
                }
                var image: CGImage?
                if needsImage || !pinnedLocal {
                    guard try access.poseStamps(shot) == expected else { throw PhotoInputIssue.changed }
                    try task.checkpoint()
                    let input = try access.verifiedInput(shot, forPhotoPose: true)
                    guard input.matchesPhotoPose(shot, visual: visual, focal35: focal35) else { throw PhotoInputIssue.changed }
                    image = input.image
                }
                return image
            }

            let result = Result { () throws -> [String: Any]? in
                let mesh: [String: Any]?
                #if LUMA2
                let cache = try manual?.cache?.rechecked(currentAccess())
                #endif
                switch offer.source {
                #if LUMA2
                case .cache:
                    _ = try verify(needsImage: false)
                    mesh = cache?.surface(guide: guide)
                case .model where session?.canSelect(guide) == true:
                    _ = try verify(needsImage: false)
                    mesh = try session?.surface(guide: guide, stop: task, selectable: selectable)
                #endif
                case .model(let runtime):
                    guard let image = try verify(needsImage: true) else { return nil }
                    mesh = try RTMPose.surface(image, runtime: runtime, guide: guide, stop: task, focal35: focal35)
                }
                guard let mesh else { return nil }
                _ = try verify(needsImage: false)
                #if LUMA2
                if case .model = offer.source, let manual {
                    cache?.store(detections: manual.detections, guide: guide, surface: mesh,
                                        stop: task, authorized: { (try? currentAccess()) != nil })
                }
                #endif
                return mesh
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, surfaceTask === task else { return }
                switch result {
                case .success(let mesh?): finishSurface(mesh, task: task)
                case .failure(let issue as PhotoInputIssue) where photoSAM: revoke(issue)
                default: cancelSurface(discardPending: true)
                }
            }
        }
    }

    private func finishSurface(_ result: [String: Any], task: StopFlag) {
        guard surfaceTask === task else { return }
        do {
            guard try validate() != nil else { return cancelSurface(discardPending: true) }
        } catch is PhotoPoseWait {
            check { [weak self] allowed, _ in
                guard let self, surfaceTask === task else { return }
                if allowed { finishSurface(result, task: task) }
                else { cancelSurface(discardPending: true) }
            }
            return
        } catch { return cancelSurface(discardPending: true) }
        #if LUMA2
        // Only a worker waiting for another selection belongs to the open preview.
        if manualSAM?.pending?.available == false { manualSAM?.pending = nil }
        #endif
        let deliver = surfaceReply
        surfaceReply = nil
        deliver?(result, nil)
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let page, message.name == handlerName, message.fromPosePage(page) else {
            return replyHandler(nil, "授权已变化")
        }
        if demo == nil, let request = message.body as? [String: Any] {
            guard request.count == 1 else { return replyHandler(NSNull(), nil) }
            if let cancel = request["cancelSurface"] as? NSNumber, CFGetTypeID(cancel) == CFBooleanGetTypeID(),
               cancel.boolValue {
                // Invalidate both the offer and any choice still awaiting a
                // policy check. A retry begins with a fresh choice request.
                projectionID = UUID()
                offeredSurface = nil
                cancelSurface(discardPending: true)
                return replyHandler(true, nil)
            }
            guard let index = request["surface"] as? NSNumber, CFGetTypeID(index) == CFNumberGetTypeID(),
                  let position = index as? Int else { return replyHandler(NSNull(), nil) }
            return requestSurface(position, reply: replyHandler)
        }
        guard let number = message.body as? NSNumber, !isPhotoSAM || CFGetTypeID(number) == CFNumberGetTypeID(),
              let index = number as? Int else { return replyHandler(nil, "授权已变化") }
        // Dropping a photograph never requires an active analysis permission.
        if index == -2, demo == nil {
            releasePhoto()
            return replyHandler(true,nil)
        }
        guard keepPresentation(), index == -1 || choices.indices.contains(index) else {
            return replyHandler(nil, "授权已变化")
        }
        // The reference library never installs the comparison handler. Neither
        // the selected photograph nor its image-space joints cross this bridge.
        if let demo {
            guard index == -1 else { return replyHandler(nil, "仅可独立演示") }
            return checkOutput { [self] allowed in
                guard allowed, let data = try? JSONEncoder().encode(demo),
                      var value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return replyHandler(nil, "授权或画面已变化")
                }
                if let character = confirmedCharacter(subjects[selected].id) {
                    value["look"] = PoseLibraryBridge.appearance(in: browser.db, character: character)
                }
                replyHandler(value, nil)
            }
        }
        let position = index == -1 ? selected : index
        guard choices.indices.contains(position) else { return replyHandler(nil,"对照已结束") }
        cancelSurface()
        let id = UUID()
        projectionID = id
        offeredSurface = nil
        let offer = guidedPhoto && choices[position].message.guide != nil
        let chosen = initialSubjectChosen || index >= 0
        check(offerSurface: offer, chosenGuide: chosen ? choices[position].message.guide : nil) { [weak self] allowed, source in
            guard let self, allowed, self.page == page, projectionID == id, choices.indices.contains(position),
                  let data = try? JSONEncoder().encode(choices[position].message),
                  var value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return replyHandler(nil, "授权或画面已变化")
            }
            if let character = choices[position].subject.flatMap(confirmedCharacter) {
                if isPhotoSAM {
                    value["look"] = PoseLibraryBridge.appearance(in: browser.db, character: character)
                } else {
                    value["character"] = character
                }
            }
            if let source {
                // A suggested person can explain availability. It cannot
                // authorize a SAM request in a multi-person quick conversion.
                if !isPhotoSAM || chosen { offeredSurface = (position, source) }
                value["surfaceAvailable"] = true
                if chosen { value["surfacePreferred"] = true }
                #if LUMA2
                if isPhotoSAM, chosen, case .cache = source { value["surfaceCached"] = true }
                #endif
            } else if guidedPhoto {
                if offer && isPhotoSAM { cancelSurface(discardPending: true) }
                value["surfaceUnavailable"] = offer ? "resources" : "guide"
            }
            replyHandler(value,nil)
        }
    }
}
