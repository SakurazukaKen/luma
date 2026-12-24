import Foundation
import ImageIO

// The comparison is scoped to one verified local frame. The upright JPEG
// has no metadata. Only manual comparisons can include a numeric focal35.
struct PoseComparison {
    let frame: PoseFrame
    let stamps: [FileStamp]
    let jpeg: Data
    var readback = PoseReadback()
    var temporaryEpoch: Int64?
    var directions: [PoseDirection?] = []
    var focal35: Double?
    #if LUMA2
    struct ManualSAM {
        let cache: SAMPhotoCache?
        let detections: [PoseDetection]
        var pending: RTMPose.PhotoSession?
    }
    var manualSAM: ManualSAM?
    #endif

    struct Message: Encodable {
        let width, height, count, index: Int
        let jpeg: Data
        let joints: [String: PosePoint]
        var allowEstimate: Bool?
        var subjectBox: [Double]?
        var direction: PoseDirection?
        var guide: [String: [Double]]?
        var focal35: Double?
    }

    // A transient menu entry. Only the projection, never the local UUID,
    // is sent to the viewer.
    struct Choice {
        let subject: UUID?
        let message: Message

        // Prefer a usable torso when a cropped bystander is on the left.
        // PoseModel.fromPhoto still validates the geometry and performs the fit.
        var hasTorso: Bool {
            func seen(_ key: String) -> Bool { message.joints[key]?.visibility == "visible" }
            return seen("leftShoulder") && seen("rightShoulder") &&
                (seen("root") || (seen("leftHip") && seen("rightHip")))
        }
    }

    // Confidences are untouched. This only admits a silhouette for manual
    // review. It cannot qualify a body as a match for a saved person.
    private func position(_ body: PoseDetection) -> CGFloat? {
        func point(_ key: String) -> CGPoint? {
            guard let p = body.joints[key], p.confidence >= 0.1 else { return nil }
            return CGPoint(x: p.x * Double(frame.visual.width), y: p.y * Double(frame.visual.height))
        }
        func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        }
        // The hybrid worker requires a unique set of measured anchors.
        // A projected torso can locate a crop, but never qualify a match.
        if let guide = body.guide, let l = guide["leftShoulder"]?.first, let r = guide["rightShoulder"]?.first {
            return (l + r) * Double(frame.visual.width) / 2
        }
        guard let left = point("leftShoulder"), let right = point("rightShoulder") else { return nil }
        let neck = mid(left, right)
        let waist: CGPoint
        let hipsKnown = body.joints["leftHip"]?.visibility == "visible" &&
                        body.joints["rightHip"]?.visibility == "visible"
        let rootKnown = body.joints["root"]?.visibility == "visible"
        if let a = point("leftHip"), let b = point("rightHip"), hipsKnown || !rootKnown {
            waist = mid(a, b)
        } else if let root = point("root") { waist = root }
        else {
            // In a close-up the waist may be outside the frame. Only
            // admit supported upper bodies, without creating new joints.
            let span = hypot(left.x - right.x, left.y - right.y)
            let across = abs(left.x - right.x)
            guard ["leftKnee","rightKnee","leftAnkle","rightAnkle"].allSatisfy({ point($0) == nil })
            else { return nil }
            let edge = 0.9 * CGFloat(frame.visual.height)
            // A near-profile shoulder span is too short to set scale.
            // A clear nose and a supporting upper arm can bound it.
            if let nose = point("nose"), body.joints["nose"]?.visibility == "visible",
               ["leftShoulder","rightShoulder"].allSatisfy({ (body.joints[$0]?.confidence ?? 0) >= 0.3 }) {
                let head = hypot(nose.x - neck.x, nose.y - neck.y)
                if head >= max(12, span), across >= head * 0.08, neck.y - nose.y > head * 0.6,
                   neck.y + head * (0.52 / 0.195) >= edge,
                   ["leftElbow","rightElbow"].contains(where: { key in
                       guard let elbow = point(key), (body.joints[key]?.confidence ?? 0) >= 0.3 else { return false }
                       let shoulder = key == "leftElbow" ? left : right
                       let arm = hypot(elbow.x - shoulder.x, elbow.y - shoulder.y)
                       return arm > head * 0.5 && arm < head * 2.6
                   }) { return neck.x }
            }
            guard span >= 12, across >= 0.5 * span, neck.y + across * (0.52 / 0.36) >= edge else { return nil }
            let support = ["nose", "leftElbow", "rightElbow"].filter { key in
                guard let p = point(key), key != "nose" || p.y < neck.y else { return false }
                let distance = hypot(p.x - neck.x, p.y - neck.y)
                return distance > span * 0.1 && distance < span * 1.8
            }
            return support.count >= 2 ? neck.x : nil
        }
        let dx = left.x - right.x, dy = left.y - right.y
        let up = CGPoint(x: neck.x - waist.x, y: neck.y - waist.y)
        let torso = hypot(up.x, up.y), span = abs(dx * up.y - dy * up.x)
        guard torso >= 12 * 0.52, span >= torso else { return nil }
        if body.joints["leftShoulder"]?.visibility != "visible" ||
            body.joints["rightShoulder"]?.visibility != "visible" || !(hipsKnown || rootKnown) {
            let support = ["nose","leftElbow","rightElbow","leftKnee","rightKnee"].filter { key in
                guard let p = point(key) else { return false }
                let from = key.hasSuffix("Knee") ? waist : neck
                let distance = hypot(p.x - from.x, p.y - from.y)
                return distance > torso * 0.04 && distance < torso * 1.5
            }
            guard support.count >= 2, span >= 0.08 * torso * torso, hypot(dx, dy) <= 1.6 * torso else { return nil }
        }
        return neck.x
    }

    func choices(in db: Ratings, on shot: Shot) throws -> [Choice] {
        guard frame.source == shot.frameVersion else { throw fault("画面已变化，请重新识别") }
        let width = frame.visual.width, height = frame.visual.height
        if temporaryEpoch == nil {
            let subjects = try db.subjectPoses(on: shot, verified: frame)
            return subjects.enumerated().map { index, subject in
                let message = Message(width: width, height: height, count: subjects.count, index: index,
                                      jpeg: jpeg, joints: subject.estimate?.projectionJoints ?? [:])
                return Choice(subject: subject.id, message: message)
            }
        }
        let people = try db.people(on: shot)
        let match = PoseDetection.assignments(frame.detections, to: people.map { $0.person?.box ?? [] },
                                              width: width, height: height)
        var subjects = [Int: UUID](), boxes = [Int: [Double]](), hidden = Set<Int>()
        for i in people.indices {
            if people[i].person?.role.isSubject != true {
                hidden.formUnion(match.candidates[i])
            } else if let index = match.unique[i] {
                subjects[index] = people[i].id
                boxes[index] = people[i].person?.box
            }
        }
        let bodies = frame.detections.indices.compactMap { i -> (x: CGFloat, detection: Int)? in
            guard !hidden.contains(i), let x = position(frame.detections[i]) else { return nil }
            return (x, i)
        }.sorted { $0.x < $1.x }
        return bodies.enumerated().map { index, body in
            let direction = directions.indices.contains(body.detection) ? directions[body.detection] : nil
            let message = Message(width: width, height: height, count: bodies.count, index: index,
                                  jpeg: jpeg, joints: frame.detections[body.detection].projectionJoints,
                                  allowEstimate: true, subjectBox: boxes[body.detection],
                                  direction: (direction ?? PoseDirection()).reconciling(frame.detections[body.detection].turn),
                                  guide: frame.detections[body.detection].guide, focal35: focal35)
            return Choice(subject: subjects[body.detection], message: message)
        }
    }

    fileprivate static func rendition(_ input: AnalysisInput, on shot: Shot) throws -> Data {
        let bytes = NSMutableData()
        guard input.fileName == (shot.jpg ?? shot.photoName),
              let destination = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil)
        else { throw fault("画面已变化，请重新分析") }
        CGImageDestinationAddImage(destination, input.image, nil)
        guard CGImageDestinationFinalize(destination) else { throw fault("无法生成实拍对照画面") }
        return bytes as Data
    }

    func message(in db: Ratings, on shot: Shot, selected: UUID) throws -> Message {
        guard let choice = try choices(in: db, on: shot).first(where: { $0.subject == selected }) else {
            throw fault("人物已变化，请重新选择")
        }
        return choice.message
    }
}

extension AnalysisInput {
    // Equal upright pixels do not prove that the same lens value was used.
    func matchesPhotoPose(_ shot: Shot, visual: VisualVersion, focal35: Double?) -> Bool {
        fileName == (shot.jpg ?? shot.photoName) && version == visual && self.focal35 == focal35
    }
}

extension AnalysisAccess {
    #if LUMA2
    // A read-only Mac copy may have a shared policy. Only the selected
    // original's actual location determines whether it can use local storage.
    func canCachePhotoPose(_ shot: Shot) -> Bool {
        guard shot.sharedRevision == nil, shot.sharedDigests == nil else { return false }
        if let shared {
            let folder = safeParentPath(shot.folder).lowercased()
            guard Set([safeParentPath(shared.root).lowercased()]).excludingFolder(folder) == nil else { return false }
        }
        return (try? dir(shot.folder).resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
    }
    #endif

    func stillShows(_ shot: Shot, stamps expected: [FileStamp], readback: PoseReadback = PoseReadback(),
                    pass: Int = 0) throws -> Bool {
        let live = try stamps(shot) { try readback.check($0, handle: $1, info: $2, pass: pass) }
        guard live == expected else { return false }
        #if LUMA2
        // FileStamp excludes ctime because opening an SMB member can
        // change it. Local in-place edits can restore every other field.
        if let listed = shot.browseVersion {
            guard let live = shot.browsed(nil).browseVersion, listed.primary.stamp == live.primary.stamp,
                  listed.jpeg?.stamp == live.jpeg?.stamp else { return false }
            return listed == live || BrowseDirectory.smbVolume(shot.folder)
        }
        #endif
        return true
    }
}

extension SemanticIndex {
    // Non-window comparisons never start a session or consult the manual
    // mesh cache. Neither path indexes the picture or creates people records.
    static func temporaryPoseComparison(on shot: Shot, in directory: URL, access: AnalysisAccess,
                                        detect: ((CGImage) throws -> [PoseDetection])? = nil,
                                        stop: StopFlag? = nil,
                                        authorized: () throws -> Bool) throws -> PoseComparison {
        guard shot.frameVersion != nil, try authorized()
        else { throw fault("请检查原片是否已核验并允许 AI 分析") }
        let epoch = try temporaryPoseEpoch(on: shot, in: directory, access: access)
        let stamps = try access.poseStamps(shot)
        let input = try access.verifiedInput(shot, forPhotoPose: true)
        return try compare(shot, input: input, stamps: stamps, epoch: epoch, in: directory,
                           detect: detect, stop: stop, authorized: { try authorized() ? access : nil })
    }

    #if LUMA2
    static func preparePhotoPose(_ selection: PhotoPoseSelection, previous: RatingSnapshot, flag: StopFlag,
                                 in directory: URL, detect: ((CGImage) throws -> [PoseDetection])?,
                                 loaded: () throws -> Shot? = { nil },
                                 authorized: (Shot?) throws -> AnalysisAccess?) throws -> (Shot, PoseComparison) {
        guard let access = try authorized(nil) else { throw PhotoInputIssue.unverified }
        _ = try temporaryPoseEpoch(on: selection.source, in: directory, access: access)
        let shot = try selection.resolved(previous, loaded: loaded)
        guard let access = try authorized(nil) else { throw PhotoInputIssue.unverified }
        let epoch = try temporaryPoseEpoch(on: shot, in: directory, access: access)
        let stamps: [FileStamp], photo: Shot, input: AnalysisInput
        var readback = PoseReadback()
        if shot.needsIdentity {
            stamps = try access.stamps(shot)
            (photo, input) = try access.readPoseFrame(shot, previous: previous, flag: flag) { try authorized(nil) != nil }
        } else {
            guard shot.frameVersion != nil, let access = try authorized(shot) else { throw PhotoInputIssue.unverified }
            var verified = shot
            // Older local copies may have only the digest evidence. Bind its
            // ctime as well, including the RAW we don't decode for a JPG pair.
            // Members without stamps are checked by digest in poseStamps.
            if detect == nil, shot.browseVersion == nil, access.canCachePhotoPose(shot) {
                guard let live = shot.browsed(nil).browseVersion, let proof = shot.evidence,
                      proof.stamp == nil || live.primary.matches(proof) else { throw PhotoInputIssue.changed }
                if shot.paired, let jpg = shot.jpg, let pair = proof.companions?[jpg], pair.stamp != nil,
                   live.jpeg?.matches(pair) != true { throw PhotoInputIssue.changed }
                verified.browseVersion = live
            }
            photo = verified
            stamps = try access.poseStamps(shot) { readback.record($0, change: $1, bytes: $2) }
            input = try access.verifiedInput(shot, forPhotoPose: true)
        }
        return try (photo, compare(photo, input: input, stamps: stamps, epoch: epoch, in: directory,
                                   detect: detect, stop: flag, manual: true, readback: readback,
                                   authorized: { try authorized(photo) }))
    }
    #endif

    private static func compare(_ shot: Shot, input: AnalysisInput, stamps: [FileStamp], epoch: Int64,
                                in directory: URL, detect: ((CGImage) throws -> [PoseDetection])?,
                                stop: StopFlag?, manual: Bool = false, readback: PoseReadback = PoseReadback(),
                                authorized: () throws -> AnalysisAccess?) throws -> PoseComparison {
        // The manual request is fenced by its own generation. Unrelated index
        // cleanup can advance the analysis epoch. Always validate the latest
        // committed policy and the selected file, even for a cache hit.
        guard let source = shot.frameVersion, input.fileName == (shot.jpg ?? shot.photoName), let access = try authorized(),
              try allowsTemporaryPose(on: shot, in: directory, access: access, epoch: epoch, manual: manual)
        else { throw PhotoInputIssue.unverified }
        let detections: [PoseDetection]
        let model: String
        #if LUMA2
        var manualSAM: PoseComparison.ManualSAM?
        try stop?.checkpoint()
        if let detect {
            detections = try detect(input.image)
        } else if manual, let stop {
            guard try access.stillShows(shot, stamps: stamps, readback: readback) else { throw PhotoInputIssue.changed }
            let cache = access.canCachePhotoPose(shot) ? SAMPhotoCache(directory: directory, shot: shot,
                visual: input.version, focal35: input.focal35, epoch: epoch, access: access) : nil
            var session: RTMPose.PhotoSession?
            if let saved = cache?.detections() {
                detections = saved
            } else {
                guard let access = try authorized() else { throw PhotoInputIssue.unverified }
                let runtime = try RTMPose.samRuntime(access: access)
                (detections, session) = try RTMPose.beginPhoto(input.image, runtime: runtime,
                                                              focal35: input.focal35, stop: stop)
            }
            manualSAM = .init(cache: cache, detections: detections, pending: session)
        } else {
            let runtime = try RTMPose.samRuntime(access: access)
            detections = try RTMPose.detect(input.image, runtime: runtime, guided: true,
                                            focal35: input.focal35, stop: stop)
        }
        model = RTMPose.guidedModel
        // SAM already supplies the head turn. The mesh viewer needs no
        // additional face landmarks or gaze estimates from Vision.
        let directions: [PoseDirection?] = []
        #else
        if detect == nil, let selection = try RTMPose.selected() {
            try access.checkRuntime(selection.runtime, models: selection.guided ? "model" : "env/bin/python")
            detections = try RTMPose.detect(input.image, runtime: selection.runtime, guided: selection.guided,
                                            focal35: input.focal35)
            model = selection.guided ? RTMPose.guidedModel : RTMPose.model
        } else {
            detections = try (detect ?? PoseDetection.analyzeTemporaryBodies)(input.image)
            model = PoseDetection.temporaryModel
        }
        let directions = PoseDirection.estimates(in: input.image, bodies: detections)
        #endif
        let frame = PoseFrame(source: source, model: model, visual: input.version, detections: detections)
        let jpeg = try PoseComparison.rendition(input, on: shot)
        guard let access = try authorized(),
              try allowsTemporaryPose(on: shot, in: directory, access: access, epoch: epoch, manual: manual)
        else { throw PhotoInputIssue.unverified }
        guard try access.stillShows(shot, stamps: stamps, readback: readback) else { throw PhotoInputIssue.changed }
        var comparison = PoseComparison(frame: frame, stamps: stamps, jpeg: jpeg, readback: readback, temporaryEpoch: epoch,
                                        directions: directions, focal35: input.focal35)
        #if LUMA2
        comparison.manualSAM = manualSAM
        #endif
        return comparison
    }

    func allowsPoseOutput(on shot: Shot, access: AnalysisAccess, visual: VisualVersion) throws -> Bool {
        try poseFrame(on: shot, access: access)?.visual == visual
    }

    func poseComparison(on shot: Shot, access: AnalysisAccess) throws -> PoseComparison {
        guard let frame = try poseFrame(on: shot, access: access) else {
            throw fault("画面不可用，请重新核对分析权限和姿势")
        }
        let stamps = try access.stamps(shot)
        let input = try access.verifiedInput(shot)
        guard input.version == frame.visual else { throw fault("画面已变化，请重新分析") }
        let jpeg = try PoseComparison.rendition(input, on: shot)
        guard try access.stamps(shot) == stamps,
              try policyToken() == access.token else { throw fault("授权或画面已变化") }
        return PoseComparison(frame: frame, stamps: stamps, jpeg: jpeg)
    }
}
