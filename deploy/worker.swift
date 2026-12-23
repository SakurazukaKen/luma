import Foundation
import IOKit.ps
import AppKit
#if LUMA_PACKAGED_WORKER
import CryptoKit
#if !LUMA2
#error("The packaged worker requires the Luma 2 credential namespace")
#endif
#endif

// Direct worker only. No application database, SMB, web session or image cache.
@main
enum Worker {
    static let semanticProfile = SemanticProfile.sharedID

    #if LUMA_PACKAGED_WORKER
    static func resources() throws -> URL {
        // Foundation shortens /private/tmp to the /tmp symlink. Keep the
        // physical path so O_NOFOLLOW_ANY can refuse links inside the kit.
        guard let binary = Bundle.main.executableURL,
              let path = realpath(binary.path, nil) else { throw fault("无法定位计算节点") }
        defer { free(path) }
        let root = file(String(cString: path)).deletingLastPathComponent()
            .appendingPathComponent("Resources", isDirectory: true)
        let failure = fault("请检查计算节点资源是否完整、只读且未被替换")

        // Python -B still reads caches and a package can shadow a .py module.
        // Check the complete import tree against the embedded list, including directories.
        func verify(_ url: URL, _ name: String) throws {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw failure }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & 0o222 == 0,
                  !FileManager.default.isWritableFile(atPath: url.path) else { throw failure }
            if let (length, expected) = workerResources[name] {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_size == length,
                      let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: length + 1),
                      Data(SHA256.hash(data: data)).base64EncodedString() == expected else { throw failure }
                return
            }
            let prefix = name.isEmpty ? "" : name + "/"
            let children = Set(workerResources.keys.filter { $0.hasPrefix(prefix) }.compactMap {
                $0.dropFirst(prefix.count).split(separator: "/").first.map(String.init)
            })
            guard info.st_mode & S_IFMT == S_IFDIR,
                  try Set(FileManager.default.contentsOfDirectory(atPath: url.path)) == children else { throw failure }
            for child in children {
                try verify(url.appendingPathComponent(child, isDirectory: false), prefix + child)
            }
        }
        try verify(root, "")
        return root
    }
    #endif

    static func invitation() -> String? {
        guard isatty(STDIN_FILENO) == 1 else { return readLine() }
        var settings = termios()
        guard tcgetattr(STDIN_FILENO, &settings) == 0 else { return nil }
        let saved = settings
        settings.c_lflag &= ~tcflag_t(ECHO)
        guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &settings) == 0 else { return nil }
        defer {
            settings = saved
            tcsetattr(STDIN_FILENO, TCSANOW, &settings)
            print()
        }
        FileHandle.standardError.write(Data("计算节点配对码 ".utf8))
        return readLine()
    }

    struct Endpoint {
        let host: String
        let port: UInt16
        let name: String

        init(_ args: ArraySlice<String>) throws {
            guard args.count == 3, let host = args.first, let name = args.last,
                  let port = UInt16(args[args.startIndex + 1]), port > 0 else { throw DeviceFailure.workerCode }
            self.host = host
            self.port = port
            self.name = name
        }

        func pair() throws -> MacDevice {
            guard let code = invitation() else { throw DeviceFailure.workerCode }
            return try MacDevice.pair(host: host, port: port, code: code, name: name, role: .worker)
        }
    }

    enum Module {
        case semantic(URL)
        case pose(PoseWorker.Version)

        var profile: String {
            switch self {
            case .semantic: return semanticProfile
            case .pose(let version): return version.rawValue
            }
        }

        var extensions: [String]? {
            switch self {
            case .semantic: return nil
            case .pose: return ["jpg", "jpeg", "png"]
            }
        }

        func prepare() throws -> WorkerLoop.Encode {
            let analyze: (AnalysisInput) throws -> WorkerLoop.Output
            switch self {
            case .semantic(let runtime):
                #if LUMA_PACKAGED_WORKER
                let resources = try Worker.resources()
                #else
                let resources = file(#filePath).deletingLastPathComponent().deletingLastPathComponent()
                #endif
                let encoder = SemanticEncoder(runtime: runtime, resources: resources)
                _ = try encoder.text("校验")
                analyze = { .vector(try encoder.image($0.image).bytes) }
            case .pose(let version):
                analyze = { input in
                    guard input.version.preprocessing == "sRGB-2560-v1" else { throw DeviceFailure.incompatible }
                    do { return .pose(try PoseWorker.analyze(input.image, digest: input.version.digest, version: version)) }
                    catch PoseWorker.Failure.invalidResult { return .invalid }
                }
            }
            return { bytes, ext in
                if case .pose = self, !PoseWorker.supports(bytes) { return nil }
                guard let input = try? AnalysisAccess.decodeInput(name: "input." + ext, verified: bytes,
                    raw: rawTypes.contains(ext), jpeg: ["jpg", "jpeg"].contains(ext)) else { return nil }
                return try analyze(input)
            }
        }
    }

    enum Command {
        static let usage = """
            luma-worker pair HOST PORT NAME | forget
            luma-worker check [--module pose|pose-v2] [HOST PORT NAME]
            luma-worker run|serve --experimental (RUNTIME | --module pose|pose-v2)
            luma-worker once --experimental (RUNTIME | --module pose|pose-v2) HOST PORT NAME
            RUNTIME 为本机 SigLIP 2 Large patch16 256 环境根目录，包含 .venv/bin/python 和 model/。
            共享语义版本 \(semanticProfile) · 1024 维小端 float32
            """
        case help
        case pair(Endpoint)
        case forget
        case check(String, Endpoint?)
        case work(WorkerLoop.Mode, Module, Endpoint?)

        init(_ args: [String]) throws {
            switch (args.first, args.count) {
            case ("--help", 1), ("-h", 1): self = .help
            case ("forget", 1): self = .forget
            case ("pair", 4): self = .pair(try Endpoint(args.dropFirst()))
            case ("check", _):
                let pose = args.count >= 3 && args[1] == "--module" ? PoseWorker.Version(module: args[2]) : nil
                let endpoint = args.dropFirst(pose != nil ? 3 : 1)
                guard endpoint.isEmpty || endpoint.count == 3 && endpoint.first != "--module" else { throw fault(Self.usage) }
                self = .check(pose?.rawValue ?? semanticProfile, endpoint.isEmpty ? nil : try Endpoint(endpoint))
            default:
                guard let name = args.first, let mode = WorkerLoop.Mode(rawValue: name),
                      args.dropFirst().first == "--experimental" else { throw fault(Self.usage) }
                let options = args.dropFirst(2).dropLast(mode == .once ? 3 : 0)
                let module: Module
                if options.count == 2, options.first == "--module",
                   let version = PoseWorker.Version(module: options.last!) { module = .pose(version) }
                else if options.count == 1, let path = options.first, path != "--module" { module = .semantic(dir(path)) }
                else { throw fault(Self.usage) }
                self = .work(mode, module, mode == .once ? try Endpoint(args.suffix(3)) : nil)
            }
        }
    }

    static func device(_ endpoint: Endpoint?) throws -> MacDevice {
        if let endpoint { return try endpoint.pair() }
        guard let saved = try MacDevice.saved(role: .worker) else { throw fault("请先配对计算节点") }
        return saved
    }

    static func pressure() -> String {
        if let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let power = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue(),
           power as String == kIOPSBatteryPowerValue { return "battery" }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == applicationID ? "foreground" : ""
    }

    static func main() {
        do {
            #if LUMA_PACKAGED_WORKER
            if CommandLine.arguments.dropFirst().elementsEqual(["verify-resources"]) {
                _ = try resources()
                print("资源校验通过 · " + MacDevice.service)
                return
            }
            #endif
            switch try Command(Array(CommandLine.arguments.dropFirst())) {
            case .help: print(Command.usage)
            case .forget: try MacDevice.forget(role: .worker)
            case .pair(let endpoint): try endpoint.pair().save(role: .worker)
            case .check(let profile, let endpoint):
                let response = try device(endpoint).call("jobs.check", ["profile": profile])
                guard let state = response["state"] as? String, ["ready", "paused"].contains(state) else {
                    throw fault("服务端未启用匹配的分析版本")
                }
                print(state)
            case .work(let mode, let module, let endpoint):
                let worker = try WorkerLoop(device: device(endpoint), profile: module.profile,
                    extensions: module.extensions, pressure: pressure, sleep: Thread.sleep(forTimeInterval:))
                try worker.run(mode, warmup: module.prepare)
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
