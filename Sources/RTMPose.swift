import Foundation
import ImageIO

enum RTMPose {
    static let model = "pose/YOLOX-tiny-RTMPose-m-RGB2560-v3"

    static let guidedModel = "pose/YOLOX-tiny-RTMPose-m-SAM3DB-H-RGB2560-v4"

    #if !LUMA2
    static var processRuntime: (path: String, guided: Bool)? {
        let env = ProcessInfo.processInfo.environment
        if let path = env["LUMA_SAM3D_HOME"] { return (path, true) }
        if let path = env["LUMA_RTMPOSE_HOME"] { return (path, false) }
        return nil
    }
    #endif

    private static let local = support.deletingLastPathComponent()
        .appendingPathComponent("LumaModels/pose-v4/mac", isDirectory: true)

    private static func kind(_ path: String) -> mode_t {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : 0
    }

    // Do not traverse a symlink into another volume just to update a menu.
    private static var localTreePresent: Bool {
        let parent = local.deletingLastPathComponent()
        return [parent.deletingLastPathComponent(), parent, local].allSatisfy { kind($0.path) == S_IFDIR }
    }

    #if !LUMA2
    // A previous v4 opt-in also works without MHR. The new default needs both.
    // Only an explicit system choice can select Vision.
    private enum LocalMode {
        case system, explicitSAM, automaticSAM

        var usesGuidance: Bool { self != .system }
        var requiresSurface: Bool { self == .automaticSAM }
    }

    private static var localMode: LocalMode {
        if let choice = prefs.object(forKey: "photoPoseUseSAM3D") as? Bool {
            return choice ? .explicitSAM : .system
        }
        var marker = stat()
        guard localTreePresent, lstat(local.path + "/enabled-v4", &marker) == 0,
              marker.st_uid == geteuid(), marker.st_mode & S_IFMT == S_IFREG else { return .automaticSAM }
        return .explicitSAM
    }

    static var useLocalGuidance: Bool {
        get { localMode.usesGuidance }
        set { prefs.set(newValue, forKey: "photoPoseUseSAM3D") }
    }

    static var requiresLocalSurface: Bool { localMode.requiresSurface }

    // Never open weights or follow the venv's Python symlink here. The worker
    // still verifies every file before use.
    static var localFilesPresent: Bool { localTreePresent && guidedFilesPresent(local) }
    #endif

    static func guidedFilesPresent(_ runtime: URL) -> Bool {
        let root = runtime.path
        guard ["", "/.venv", "/.venv/bin", "/model"].allSatisfy({ kind(root + $0) == S_IFDIR }),
              [S_IFREG, S_IFLNK].contains(kind(root + "/.venv/bin/python")) else { return false }
        return ["yolox.onnx", "rtmpose-m.onnx", "sam-3d-body-vith-body.onnx", "LICENSE-SAM.txt"]
            .allSatisfy { kind(root + "/model/" + $0) == S_IFREG }
    }

    #if LUMA2
    // A quick conversion needs both models. Never consult the old Vision
    // preference, the v3 override or a marker that enabled pose-only v4.
    static func samRuntime(access: AnalysisAccess) throws -> URL {
        let root: URL
        if let path = ProcessInfo.processInfo.environment["LUMA_SAM3D_HOME"] {
            guard path.hasPrefix("/") else { throw fault("SAM 转换失败，请使用模型运行目录的绝对路径。") }
            root = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            root = local
        }
        guard (root.path != local.path || localTreePresent), guidedFilesPresent(root) else {
            throw fault("三维姿态识别失败，v4 模型或运行环境未安装完整。")
        }
        try access.checkRuntime(root)
        try access.checkRuntime(root, models: "model/mhr")
        guard surfaceFilesPresent(root) else {
            throw fault("SAM 原生网格生成失败，MHR 资源未安装完整。请检查 model/mhr 下的网格和许可文件。")
        }
        guard (try? trustedDirectory(root.appendingPathComponent("model/mhr"))) == true else {
            throw fault("SAM 原生网格生成失败，请检查本机 MHR 目录的所有者和写入权限。")
        }
        return root
    }
    #else
    static func selected() throws -> (runtime: URL, guided: Bool)? {
        if let (path, guided) = processRuntime {
            guard path.hasPrefix("/") else { throw fault("请使用姿势模型运行目录的绝对路径") }
            return (URL(fileURLWithPath: path, isDirectory: true), guided)
        }
        let mode = localMode
        guard mode.usesGuidance else { return nil }
        guard localFilesPresent else {
            throw fault("三维姿态识别失败，v4 模型或运行环境未安装完整。")
        }
        guard !mode.requiresSurface || localSurfaceFilesPresent else {
            throw fault("SAM 原生网格生成失败，MHR 资源未安装完整。请检查 model/mhr 下的网格和许可文件。")
        }
        return (local, true)
    }
    #endif

    static func surfaceFilesPresent(_ root: URL) -> Bool {
        let directory = root.appendingPathComponent("model/mhr")
        return [root, root.appendingPathComponent("model"), directory].allSatisfy { kind($0.path) == S_IFDIR } &&
            ["rig.npz", "lod1.npz", "LICENSE.txt"].allSatisfy {
                kind(directory.appendingPathComponent($0).path) == S_IFREG
            }
    }

    #if !LUMA2
    static var localSurfaceFilesPresent: Bool { localTreePresent && surfaceFilesPresent(local) }
    #endif

    private static func trustedDirectory(_ dir: URL) throws -> Bool {
        var info = stat()
        guard lstat(dir.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o022 == 0 else { return false }
        return try dir.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
    }

    // A fresh check before and after each generation catches removed or
    // replaced resources without holding model files open in the viewer.
    static func surfaceRuntime(access: AnalysisAccess) -> URL? {
        #if LUMA2
        return try? samRuntime(access: access)
        #else
        guard let selected = try? selected(), selected.guided else { return nil }
        let root = selected.runtime
        let directory = root.appendingPathComponent("model/mhr")
        guard surfaceFilesPresent(root),
              (try? trustedDirectory(directory)) == true,
              (try? access.checkRuntime(root, models: "model/mhr")) != nil else { return nil }
        return root
        #endif
    }

    // Same restricted schema on the wire and in the manual photo cache.
    // Never encode PoseDetection directly: it may also contain Vision faces.
    struct Recognition: Codable {
        struct Body: Codable {
            let joints: [String: PosePoint]
            let guide: [String: [Double]]?
            let turn: PoseDirection.Horizontal?
        }
        let width, height: Int
        let bodies: [Body]
    }

    private static let failure = NSError(domain: "Luma.RTMPose", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "本机姿势推理失败，请检查 Metal、运行环境、模型校验值与许可文件。"])

    // Detection and its matching surface use the same camera. The v3
    // runtime and the original guide / surface JSON formats are unchanged.
    static func modelOptions(guided: Bool, surface: Bool, focal35: Double?) -> [String] {
        guard guided else { return [] }
        var options = ["--sam3d"]
        if let focal35, focal35.isFinite, (1...65535).contains(focal35) {
            options += ["--focal35", String(focal35)]
        }
        if surface { options.append("--surface") }
        return options
    }

    private static func png(_ image: CGImage) throws -> Data {
        let bytes = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil)
        else { throw failure }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw failure }
        return bytes as Data
    }

    // Only verified upright pixels, an optional guide and the numeric
    // equivalent focal length reach the selected local runtime.
    private static func launch(runtime: URL, guided: Bool, focal35: Double?, surface: Bool,
                               photo: Bool = false, stop: StopFlag?) throws -> (Process, Pipe, Pipe, URL) {
        let process = Process(), input = Pipe(), output = Pipe()
        let interpreter = runtime.appendingPathComponent(guided ? ".venv/bin/python" : "env/bin/python")
        let modelDir = guided ? runtime.appendingPathComponent("model") : runtime
        let script = Bundle.main.resourceURL!.appendingPathComponent("Semantic/rtmpose.py")
        var directories = [runtime, interpreter.deletingLastPathComponent().deletingLastPathComponent(),
                           interpreter.deletingLastPathComponent(), modelDir]
        if surface || photo { directories.append(modelDir.appendingPathComponent("mhr")) }
        guard try directories.allSatisfy(trustedDirectory) else { throw failure }
        guard try interpreter.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
        else { throw failure }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var launched = false
        defer { if !launched { try? FileManager.default.removeItem(at: scratch) } }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", "(version 1)(allow default)(deny network*)", interpreter.path,
                             "-I", "-B", script.path, "--model", modelDir.path, "--metal"]
            + modelOptions(guided: guided, surface: surface, focal35: focal35)
            + (photo ? ["--photo-session"] : [])
        process.currentDirectoryURL = scratch
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": scratch.path, "TMPDIR": scratch.path + "/",
                               "CFFIXED_USER_HOME": scratch.path]
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw failure }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        if photo {
            process.terminationHandler = { _ in try? FileManager.default.removeItem(at: scratch) }
        }
        try stop?.checkpoint()
        try process.run()
        launched = true
        return (process, input, output, scratch)
    }

    private static func run(_ image: CGImage, runtime: URL, guided: Bool, focal35: Double?,
                            guide: [String: [Double]]? = nil, stop: StopFlag? = nil) throws -> Data {
        let bytes = try png(image)
        let (process, input, output, scratch) = try launch(runtime: runtime, guided: guided, focal35: focal35,
                                                          surface: guide != nil, stop: stop)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let timeout = DispatchSource.makeTimerSource(queue: .global())
        let limit = DispatchTime.now() + 60
        if stop == nil { timeout.schedule(deadline: limit) }
        else { timeout.schedule(deadline: .now(), repeating: .milliseconds(100)) }
        timeout.setEventHandler {
            if (stop?.value == true || DispatchTime.now() >= limit) && process.isRunning { process.terminate() }
        }
        timeout.resume()
        defer { timeout.cancel() }
        do {
            if let guide {
                var header = try JSONEncoder().encode(["guide": guide])
                header.append(10)
                try input.fileHandleForWriting.write(contentsOf: header)
            }
            try input.fileHandleForWriting.write(contentsOf: bytes)
            try input.fileHandleForWriting.close()
        } catch {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw failure
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, stop?.value != true else { throw failure }
        return data
    }

    #if LUMA2
    static func beginPhoto(_ image: CGImage, runtime: URL, focal35: Double?, stop: StopFlag) throws
        -> (detections: [PoseDetection], session: PhotoSession) {
        try stop.checkpoint()
        guard (1...2560).contains(image.width), (1...2560).contains(image.height) else { throw failure }
        let bytes = try png(image)
        guard bytes.count <= 32 * 1024 * 1024 else { throw failure }
        let (process, input, output, _) = try launch(runtime: runtime, guided: true, focal35: focal35,
                                                     surface: false, photo: true, stop: stop)
        let session = PhotoSession(process, input, output, image.width, image.height, stop)
        do {
            return (try session.start(bytes), session)
        } catch {
            session.stop()
            try stop.checkpoint()
            throw failure
        }
    }

    // One upright frame, one choice per person. The UI can stop the process from
    // another thread without waiting for a pipe or cleaning up its working directory.
    final class PhotoSession {
        private let process: Process
        private let input, output: FileHandle
        private let width, height: Int
        private let initial: StopFlag
        private let timer = DispatchSource.makeTimerSource(queue: .global())
        private let lock = NSLock()
        private enum Phase { case detecting, waiting, decoding, stopped }
        private var phase = Phase.detecting
        private var deadline = DispatchTime.now() + 60
        private var choicesExpire = DispatchTime.distantFuture
        private var remaining = [[String: [Double]]]()
        private var selection: StopFlag?

        fileprivate init(_ process: Process, _ input: Pipe, _ output: Pipe,
                         _ width: Int, _ height: Int, _ flag: StopFlag) {
            self.process = process
            self.input = input.fileHandleForWriting
            self.output = output.fileHandleForReading
            self.width = width
            self.height = height
            initial = flag
            timer.schedule(deadline: .now(), repeating: .milliseconds(100))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if lock.withLock({ self.expired }) { stop() }
            }
            timer.resume()
        }

        deinit { stop() }

        private var expired: Bool {
            initial.value || selection?.value == true || DispatchTime.now() >= deadline
        }

        var available: Bool {
            lock.withLock { phase == .waiting && !expired && process.isRunning }
        }

        func canSelect(_ guide: [String: [Double]]) -> Bool {
            lock.withLock { phase == .waiting && !expired && process.isRunning && remaining.contains(guide) }
        }

        func stop() {
            guard lock.withLock({
                guard phase != .stopped else { return false }
                phase = .stopped
                remaining.removeAll()
                selection = nil
                return true
            }) else { return }
            timer.cancel()
            guard process.isRunning else { return }
            process.terminate()
            // A blocked runtime must not outlive cancellation or keep the
            // background reader waiting forever. Only signal our own child.
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(300)) { [process] in
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }

        // The worker flushes a single JSON line before it waits for input.
        // A fixed-size read-to-completion here would deadlock on small results.
        private func line(limit: Int) throws -> Data {
            var result = Data(), bytes = [UInt8](repeating: 0, count: 16384)
            while result.count < limit {
                let n = Darwin.read(output.fileDescriptor, &bytes, bytes.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0, result.count + n <= limit else { throw failure }
                result.append(contentsOf: bytes.prefix(n))
                if let end = bytes.prefix(n).firstIndex(of: 10) {
                    guard end == n - 1 else { throw failure }
                    return result
                }
            }
            throw failure
        }

        fileprivate func start(_ bytes: Data) throws -> [PoseDetection] {
            let prefix = withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { Data($0) }
            try input.write(contentsOf: prefix)
            try input.write(contentsOf: bytes)
            let detections = try decodeDetections(line(limit: 512 * 1024), width: width, height: height, guided: true)
            try lock.withLock {
                guard phase == .detecting, !expired else { throw failure }
                phase = .waiting
                choicesExpire = .now() + 90
                deadline = choicesExpire
                remaining = detections.compactMap(\.guide)
            }
            if !detections.contains(where: { $0.guide != nil }) { stop() }
            return detections
        }

        private struct Request: Encodable {
            let guide: [String: [Double]]
            let more: String?
        }

        func surface(guide: [String: [Double]], stop: StopFlag,
                     selectable: [[String: [Double]]] = []) throws -> [String: Any]? {
            let request = lock.withLock { () -> Request? in
                guard phase == .waiting, !expired, process.isRunning,
                      selectable.isEmpty || selectable.contains(guide),
                      let index = remaining.firstIndex(of: guide) else { return nil }
                remaining.remove(at: index)
                // Exclude hidden people and any person already decoded.
                let more = remaining.contains(where: selectable.contains) ? UUID().uuidString : nil
                phase = .decoding
                deadline = .now() + 60
                selection = stop
                return Request(guide: guide, more: more)
            }
            var reuse = false
            defer { if !reuse { self.stop() } }
            guard let request else { return nil }
            try stop.checkpoint()
            var header = try JSONEncoder().encode(request)
            header.append(10)
            guard header.count <= 8192 else { return nil }
            try input.write(contentsOf: header)
            if request.more == nil { try input.close() }
            let data = try line(limit: 600 * 1024)
            let result: [String: Any]?
            if let more = request.more {
                guard let packet = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? [String: Any],
                      packet.count == 2, packet["more"] as? String == more,
                      let surface = packet["surface"] as? [String: Any] else { return nil }
                result = checkedSurface(surface, width: width, height: height)
            } else {
                guard try output.read(upToCount: 1) == nil else { throw failure }
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw failure }
                result = try decodeSurface(data, width: width, height: height)
            }
            return lock.withLock {
                guard phase == .decoding, !expired, let result else { return nil }
                if request.more != nil, process.isRunning, DispatchTime.now() < choicesExpire {
                    phase = .waiting
                    selection = nil
                    deadline = choicesExpire
                    reuse = true
                }
                return result
            }
        }
    }
    #endif

    static func surface(_ image: CGImage, runtime: URL, guide: [String: [Double]], stop: StopFlag,
                        focal35: Double? = nil) throws -> [String: Any]? {
        let data = try run(image, runtime: runtime, guided: true, focal35: focal35, guide: guide, stop: stop)
        return try decodeSurface(data, width: image.width, height: image.height)
    }

    static func decodeSurface(_ data: Data, width: Int, height: Int) throws -> [String: Any]? {
        guard data.count <= 600 * 1024,
              let value = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? [String: Any]
        else { return nil }
        return checkedSurface(value, width: width, height: height)
    }

    private static func checkedSurface(_ value: [String: Any], width: Int, height: Int) -> [String: Any]? {
        guard value.count == 5, value["format"] as? String == "mhr-lod1-v1" else { return nil }
        func matches(_ key: String, _ expected: Int) -> Bool {
            guard (1...2560).contains(expected), let n = value[key] as? NSNumber,
                  CFGetTypeID(n) == CFNumberGetTypeID(), !CFNumberIsFloatType(n) else { return false }
            return n == NSNumber(value: expected)
        }
        func buffer(_ key: String, bytes: Int) -> Data? {
            guard let encoded = value[key] as? String, encoded.utf8.count == (bytes + 2) / 3 * 4,
                  let decoded = Data(base64Encoded: encoded), decoded.count == bytes else { return nil }
            return decoded
        }
        let count = 18439
        guard matches("width", width), matches("height", height),
              let vertices = buffer("vertices", bytes: count * 3 * 4),
              let faces = buffer("faces", bytes: 36874 * 3 * 2) else { return nil }
        // Check the normalized median in one pass, without duplicating
        // the mesh or sorting the depths. NaN/Inf fail the range tests.
        let valid = vertices.withUnsafeBytes { bytes -> Bool in
            func read(_ offset: Int) -> Float {
                Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            }
            var nearer = 0, farther = 0
            for i in stride(from: 0, to: bytes.count, by: 12) {
                let z = read(i + 8)
                guard abs(read(i)) <= 16, abs(read(i + 4)) <= 16, z > 0, z <= 16 else { return false }
                if z < 1 - 1e-5 { nearer += 1 }
                if z > 1 + 1e-5 { farther += 1 }
            }
            return nearer <= count / 2 && farther <= count / 2
        }
        guard valid, faces.withUnsafeBytes({ bytes in
            stride(from: 0, to: bytes.count, by: 2).allSatisfy {
                UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt16.self)) < count
            }
        }) else { return nil }
        return value
    }

    static func detect(_ image: CGImage, runtime: URL, guided: Bool, focal35: Double? = nil,
                       stop: StopFlag? = nil) throws -> [PoseDetection] {
        let data = try run(image, runtime: runtime, guided: guided, focal35: focal35, stop: stop)
        return try decodeDetections(data, width: image.width, height: image.height, guided: guided)
    }

    static func decodeDetections(_ data: Data, width: Int, height: Int, guided: Bool) throws -> [PoseDetection] {
        guard data.count <= 512 * 1024, (1...2560).contains(width), (1...2560).contains(height),
              let result = try? JSONDecoder().decode(Recognition.self, from: data),
              result.width == width, result.height == height, result.bodies.count <= 64
        else { throw failure }
        return try result.bodies.map { body in
            let detection = PoseDetection(joints: body.joints, aspect: Double(width) / Double(height),
                                          guide: body.guide, turn: body.turn)
            if body.turn != nil {
                guard body.guide != nil, body.joints["nose"]?.visibility == "visible" else { throw failure }
            }
            if let guide = body.guide {
                let names = Set(["left", "right"].flatMap { side in
                    ["Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"].map { side + $0 }
                } + ["nose"])
                guard guided, Set(guide.keys) == names, guide.values.allSatisfy({ ray in
                    ray.count == 3 && (-3...4).contains(ray[0]) && (-3...4).contains(ray[1]) &&
                    (0.1...6).contains(ray[2])
                }), abs(guide["leftHip"]![2] + guide["rightHip"]![2] - 2) <= 1e-5 else { throw failure }
            }
            guard !body.joints.isEmpty, body.joints["root"] == nil,
                  detection.projectionJoints == body.joints,
                  body.joints.values.allSatisfy({ p in
                      (0...1).contains(p.x) && (0...1).contains(p.y) && (0.3...1).contains(p.confidence)
                      && (p.rawScore.map { guided && $0 > 1 && p.confidence == 1 } ?? true)
                      && p.visibility == (p.confidence >= 0.7 ? "visible" : "unknown")
                  }) else { throw failure }
            return detection
        }
    }
}
