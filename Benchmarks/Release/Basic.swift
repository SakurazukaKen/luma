import Foundation

// A private entry point, built without Sources/main.swift. No Browser, app settings,
// catalog, device, semantic background worker or installed bundle is used here.
@main
enum Basic {
    struct Phase: Encodable {
        let seconds, cpuSeconds, childCPUSeconds: Double
        let peakRSSBytes, childPeakRSSBytes: Int
        let indexBytes: Int64
    }

    struct Result: Encodable {
        var stages = [String: Phase]()
        var elapsedSeconds = 0.0
        var inputBytes: Int64 = 0, databaseBytes: Int64 = 0, indexBytes: Int64 = 0
        var withFaces = 0, withBodies = 0, withJoints = 0
        var groups = 0, withCapture = 0, faces = 0, bodies = 0, joints = 0
        var coverage = ["metadata": 0, "semantic": 0, "face": 0, "pose": 0]
    }

    static func check(_ valid: Bool) throws {
        if !valid { throw fault("基础建库核验失败") }
    }

    private static var failureCode: Int32 = 10
    static let policy = AnalysisAccess(folders: [])
    static let root = home.deletingLastPathComponent()
    static let database = home.appendingPathComponent("ratings.sqlite")
    static let copies = root.appendingPathComponent("copies")
    static let runtime = root.appendingPathComponent("runtime")

    static var now: Double { ProcessInfo.processInfo.systemUptime }

    static func usage(_ who: Int32) throws -> (cpu: Double, peak: Int) {
        var info = rusage()
        try check(getrusage(who, &info) == 0)
        let seconds = Double(info.ru_utime.tv_sec + info.ru_stime.tv_sec)
        let fraction = Double(info.ru_utime.tv_usec + info.ru_stime.tv_usec) / 1_000_000
        return (seconds + fraction, info.ru_maxrss)
    }

    static func closedSize(_ url: URL) throws -> Int64 {
        // A non-empty WAL would make the size of the main file misleading.
        for suffix in ["-wal", "-journal"] where fm.fileExists(atPath: url.path + suffix) {
            try check(try fm.attributesOfItem(atPath: url.path + suffix)[.size] as? Int == 0)
        }
        return try FileStamp.read(url).size
    }

    static func measure(_ expected: [String: String]) throws -> Result {
        let index = home.appendingPathComponent(SemanticIndex.namespace + ".sqlite")
        var phases = [String: Phase]()
        func stage<T>(_ name: String, _ body: () throws -> T) throws -> T {
            failureCode += 1
            let start = now, before = try usage(RUSAGE_SELF), children = try usage(RUSAGE_CHILDREN)
            let value = try autoreleasepool(invoking: body)
            var workers = try usage(RUSAGE_CHILDREN)
            if name == "semantic" || name == "face" {
                // OfflineEncoder terminates the child on release. Count and wait for
                // its exit before starting the next serial job.
                let deadline = now + 15
                while workers.cpu <= children.cpu && now < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                    workers = try usage(RUSAGE_CHILDREN)
                }
                try check(workers.cpu > children.cpu && workers.peak > 0)
            }
            let bytes = try closedSize(index), after = try usage(RUSAGE_SELF)
            phases[name] = Phase(seconds: now - start, cpuSeconds: after.cpu - before.cpu,
                                 childCPUSeconds: workers.cpu - children.cpu, peakRSSBytes: after.peak,
                                 childPeakRSSBytes: workers.peak, indexBytes: bytes)
            return value
        }
        let start = now
        let photos = try stage("metadata") { try catalog(expected) }
        try stage("semantic") { try analyze(.semantic, photos) }
        try stage("face") { try analyze(.face, photos) }
        try stage("pose") { try analyze(.pose, photos) }
        var result = try stage("query") { try reopen(photos) }
        result.elapsedSeconds = now - start
        result.stages = phases
        result.inputBytes = photos.compactMap { $0.evidence?.stamp?.size }.reduce(0, +)
        result.databaseBytes = try closedSize(database)
        result.indexBytes = try closedSize(index)
        return result
    }

    static func main() {
        do {
            let env = ProcessInfo.processInfo.environment
            let current = fm.currentDirectoryPath
            try check(CommandLine.arguments.count == 1 && current.hasPrefix("/private/var/folders/") &&
                      root.lastPathComponent.hasPrefix("luma90-basic-") &&
                      home.lastPathComponent == "state" && current == env["HOME"] &&
                      current == env["CFFIXED_USER_HOME"] && current == env["TMPDIR"] &&
                      home.path == dir(current).resolvingSymlinksInPath().path && !fm.fileExists(atPath: database.path) &&
                      !SemanticIndex.exists(in: home))
            let expected = try JSONDecoder().decode([String: String].self, from: FileHandle.standardInput.readDataToEndOfFile())
            try check([20, 1000].contains(expected.count) && Set(expected.values).count == expected.count)
            let result = try measure(expected)
            FileHandle.standardOutput.write(try JSONEncoder().encode(result))
        } catch {
            exit(failureCode) // Input paths, private metadata and raw framework errors stay inside the worker.
        }
    }

    static func catalog(_ expected: [String: String]) throws -> [Shot] {
        let db = try Ratings(database)
        let inventory = LocalIndex.read(catalog: nil, roots: [copies])
        try check(inventory.scannedRoots == [copies.path] && inventory.photos.count == expected.count)
        let shots = try inventory.photos.map { entry in
            try autoreleasepool {
                let shot = entry.identified(nil, checkGroup: true)
                try check(shot.folder == copies.path && shot.files == [shot.main] && shot.main == shot.jpg &&
                          shot.frameVersion != nil && shot.frameVersion == expected[shot.main] && shot.capture != nil)
                return shot
            }
        }
        try check(Set(shots.map(\.main)) == Set(expected.keys))
        try db.index(shots, receipts: [:])
        let visible = try AnalysisLifecycle(directory: home).reconcile(shots, access: policy,
                                                                        scanned: inventory.scannedRoots).visible
        try check(visible.count == shots.count)
        return visible
    }

    static func analyze(_ module: LocalModule, _ photos: [Shot]) throws {
        let job = try LocalAnalysis(db: Ratings(database), access: policy, authorized: { true },
                                    settings: SemanticSettings(runtime: runtime.appendingPathComponent("semantic"), selected: .original),
                                    faceRuntime: runtime.appendingPathComponent("face"), resources: runtime)
        let status = try job.run(module, .retry, on: photos)
        try check(status.total == photos.count && status.covered == photos.count && status.failed.isEmpty)
    }

    static func reopen(_ photos: [Shot]) throws -> Result {
        let db = try Ratings(database), index = try SemanticIndex(directory: home, profile: .original)
        let restored = try photos.map { original -> Shot in
            guard let proof = db.identities.cached[original.id], proof == original.evidence else {
                throw fault("缺少照片信息")
            }
            return original.identified(proof, offline: true)
        }
        let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false, connected: true,
                                filter: .all, search: PhotoSearch(include: [.filename(".jpg")]))
        let query = try index.reference(restored[0], access: policy)
        let hits = try scope.semanticResults(restored, access: policy, index: index,
                                             vector: query, keep: nil, flag: StopFlag())
        try check(hits.counts.coverage == photos.count && hits.photos.count == photos.count &&
                  Set(hits.photos.map(\.id)) == Set(photos.map(\.id)))
        var result = Result()
        result.groups = photos.count
        result.coverage["metadata"] = restored.count
        result.coverage["semantic"] = hits.counts.coverage
        for shot in restored {
            try autoreleasepool {
                guard let capture = shot.capture,
                      let faces = try index.faceFrame(on: shot, access: policy),
                      let pose = try index.poseFrame(on: shot, access: policy) else { throw fault("结果不完整") }
                let vector = try index.reference(shot, access: policy)
                let norm = vector.bytes.withUnsafeBytes { $0.bindMemory(to: Float.self).reduce(0) { $0 + $1 * $1 } }
                try check(abs(norm - 1) < 0.001 && FaceDetection.validFrame(faces.detections) &&
                          faces.visual == pose.visual && pose.visual.source == .jpeg &&
                          pose.photometry?.model == Photometry.version)
                if capture.camera != nil || capture.lens != nil || capture.day != nil ||
                    capture.captured != nil || capture.focalLength != nil || capture.equivalent != nil {
                    result.withCapture += 1
                }
                result.coverage["face", default: 0] += 1
                result.coverage["pose", default: 0] += 1
                if !faces.detections.isEmpty { result.withFaces += 1 }
                if !pose.detections.isEmpty { result.withBodies += 1 }
                if pose.detections.contains(where: { !$0.joints.isEmpty }) { result.withJoints += 1 }
                result.faces += faces.detections.count
                result.bodies += pose.detections.count
                for body in pose.detections {
                    for (name, point) in body.joints {
                        try check(PoseDetection.jointNames[name] != nil && (0...1).contains(point.x) &&
                                  (0...1).contains(point.y) && (0...1).contains(point.confidence))
                    }
                    result.joints += body.joints.count
                }
            }
        }
        return result
    }
}
