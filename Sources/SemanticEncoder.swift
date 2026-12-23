import Foundation
import ImageIO

// One serial client per process. Neither queries nor original paths go in argv,
// on disk or to a network endpoint. No fallback when the sandbox is unavailable.
class OfflineEncoder {
    private let script: String
    private let limit: Int
    private let fixed: Bool
    private let options: [String]
    let runtime: URL
    let resources: URL
    private let model: URL
    private(set) var available = true
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var supportsBGR = false

    fileprivate init(runtime: URL, resources: URL, model: URL, script: String, limit: Int, fixed: Bool, options: [String] = []) {
        self.options = options
        self.fixed = fixed
        self.script = script
        self.limit = limit
        self.model = model
        self.runtime = runtime
        self.resources = resources
    }

    deinit { stop() }

    fileprivate func invalidate() {
        available = false
        stop()
    }

    private func stop() {
        try? input?.close()
        try? output?.close()
        if let process, process.isRunning { process.terminate() }
        process = nil
    }

    private func read(_ length: Int) throws -> Data {
        var data = Data()
        while data.count < length {
            guard let chunk = try output?.read(upToCount: length - data.count), !chunk.isEmpty else {
                throw fault("本地计算进程中断，请检查离线模型和 Python 环境")
            }
            data.append(chunk)
        }
        return data
    }

    private func response() throws -> Data {
        let length = try read(4).reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= limit else { throw fault("本地模型响应异常") }
        return try read(length)
    }

    private func start() throws {
        #if arch(arm64)
        guard #available(macOS 14, *) else { throw fault("本机模型需要 macOS 14 或更新系统") }
        #else
        throw fault("本机模型需要 Apple 芯片 Mac")
        #endif
        for path in [runtime, model, runtime.appendingPathComponent(".venv/bin/python")] {
            guard path.isFileURL,
                  try path.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
            else { throw fault("模型和运行环境必须位于本机磁盘") }
        }
        let task = Process()
        task.executableURL = file("/usr/bin/sandbox-exec")
        task.arguments = ["-p", "(version 1)(allow default)(deny network*)",
                          runtime.appendingPathComponent(".venv/bin/python").path, "-I", "-B",
                          resources.appendingPathComponent(script).path,
                          model.path] + options + ["--bgr24"]
        task.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "HF_HUB_OFFLINE": "1",
                            "HF_HUB_DISABLE_TELEMETRY": "1", "TOKENIZERS_PARALLELISM": "false"]
        task.currentDirectoryURL = resources
        task.qualityOfService = .utility
        let stdin = Pipe(), stdout = Pipe()
        task.standardInput = stdin
        task.standardOutput = stdout
        task.standardError = FileHandle.nullDevice
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw fault("无法建立安全的本地计算管道")
        }
        try task.run()
        process = task
        let ready = try response()
        supportsBGR = ready == Data("ready:BGR24".utf8)
        guard supportsBGR || ready == Data("ready".utf8) else {
            throw fault("模型或依赖校验失败 · " + String(decoding: ready, as: UTF8.self))
        }
    }

    fileprivate func encode(_ request: (Bool) throws -> (UInt8, Data)) throws -> Data {
        do {
            if process?.isRunning != true { try start() }
            let (kind, data) = try request(supportsBGR)
            var header = Data([kind])
            withUnsafeBytes(of: UInt32(data.count).bigEndian) { header.append(contentsOf: $0) }
            try input?.write(contentsOf: header)
            try input?.write(contentsOf: data)
            let vector = try response()
            guard !fixed || vector.count == limit else { throw fault("模型输出维度异常") }
            return vector
        } catch {
            invalidate()
            throw error
        }
    }

    // Only the exact sRGB layout used by AnalysisInput can bypass ImageIO.
    // Opaque pixels need no unpremultiplication. Never copy row padding.
    private static func packedBGR(_ image: CGImage) -> Data? {
        let w = image.width, h = image.height, stride = image.bytesPerRow
        guard image.colorSpace?.name == CGColorSpace.sRGB, image.decode == nil,
              image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.bitmapInfo.rawValue == CGImageAlphaInfo.premultipliedLast.rawValue,
              stride >= w * 4, stride <= 2560 * 4,
              let pixels = image.dataProvider?.data, CFDataGetLength(pixels) == stride * h,
              let start = CFDataGetBytePtr(pixels) else { return nil }
        defer { withExtendedLifetime(pixels) {} }
        var data = Data(count: 4 + w * h * 3)
        let opaque = data.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) -> Bool in
            out.storeBytes(of: UInt16(w).bigEndian, as: UInt16.self)
            out.storeBytes(of: UInt16(h).bigEndian, toByteOffset: 2, as: UInt16.self)
            var j = 4
            for y in 0..<h {
                var p = start + y * stride
                for _ in 0..<w {
                    guard p[3] == 255 else { return false }
                    out[j] = p[2]
                    out[j + 1] = p[1]
                    out[j + 2] = p[0]
                    j += 3
                    p += 4
                }
            }
            return true
        }
        return opaque ? data : nil
    }

    static func imageFrame(_ image: CGImage, bgr: Bool) throws -> (kind: UInt8, data: Data) {
        guard (1...2560).contains(image.width), (1...2560).contains(image.height) else {
            throw fault("分析画面尺寸超出限制")
        }
        if bgr, let data = packedBGR(image) { return (66, data) }
        let bytes = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil) else {
            throw fault("无法准备分析图像")
        }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output), bytes.length <= 32 << 20 else { throw fault("分析画面转换失败") }
        return (73, bytes as Data)
    }
}

// Only bundled, reviewed recipes can select code or SQL namespaces.
enum SemanticProfile: String, Codable, CaseIterable {
    case original = "Siglip2-75de2d55-sRGB2560-v1"
    case large = "Siglip2-3f9f96cb-sRGB2560-v1"
    case large16 = "Siglip2-787800c8-sRGB2560-v1"
    case gemma560 = "EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1"

    static let shared = SemanticProfile.large16
    static let sharedID = "semantic/" + shared.rawValue

    var title: String {
        switch self {
        case .original: return "Base 224 · 75de2d55"
        case .large: return "Base 256 · 3f9f96cb"
        case .large16: return "Large 256 · 787800c8"
        case .gemma560: return "EmbeddingGemma 2 · 560 · f9972ac2"
        }
    }
    var dimensions: Int { self == .large16 ? 1024 : 768 }
    var byteCount: Int { dimensions * MemoryLayout<Float>.stride }
    var other: SemanticProfile { self == .shared ? .original : .shared }
    var supportsMirror: Bool { self == .shared || self == .gemma560 }
    var remoteID: String { "semantic/" + rawValue }
}

struct SemanticVector: Equatable {
    let profile: SemanticProfile
    let bytes: Data
}

final class SemanticEncoder: OfflineEncoder {
    static let bytes = SemanticProfile.shared.byteCount

    let profile: SemanticProfile

    init(runtime: URL, resources: URL, model: URL? = nil, profile: SemanticProfile = .shared) {
        self.profile = profile
        super.init(runtime: runtime, resources: resources, model: model ?? runtime.appendingPathComponent("model"),
                   script: "Semantic/encoder.py", limit: profile.byteCount, fixed: true, options: [profile.rawValue])
    }

    func image(_ image: CGImage) throws -> SemanticVector {
        try SemanticVector(profile: profile, bytes: encode { try Self.imageFrame(image, bgr: $0) })
    }

    func text(_ query: String) throws -> SemanticVector {
        guard !query.isEmpty, query.utf8.count <= 4096 else { throw fault("请输入较短的画面描述") }
        return try SemanticVector(profile: profile, bytes: encode { _ in (84, Data(query.utf8)) })
    }
}

final class FaceEncoder: OfflineEncoder {
    static let installation = support.deletingLastPathComponent()
        .appendingPathComponent("LumaModels/face-v2/mac", isDirectory: true)

    // Discovery never starts Python. On launch the bundled detector verifies
    // the exact model and licence digests before receiving the first frame.
    static func discover(_ root: URL = installation, access: AnalysisAccess) -> URL? {
        (try? checkRuntime(root, access: access)) == nil ? nil : root
    }

    static func checkRuntime(_ root: URL, access: AnalysisAccess) throws {
        try access.checkRuntime(root)
        let python = root.appendingPathComponent(".venv/bin/python")
        let models = root.appendingPathComponent("model")
        let assets = ["det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md", "LVFace-README.md"]
        guard [root, models, python].allSatisfy({ path in
            path.isFileURL && (try? path.resolvingSymlinksInPath()
                .resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
        }), fm.isExecutableFile(atPath: python.path), assets.allSatisfy({ name in
            let path = models.appendingPathComponent(name).path
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG &&
                info.st_size > 0 && info.st_nlink == 1 && fm.isReadableFile(atPath: path)
        }) else {
            throw fault("SCRFD-10GF 与 LVFace-B 不可用。请检查本机 face-v2/mac 中的 .venv、model 和两份许可说明。")
        }
    }

    init(runtime: URL, resources: URL) {
        super.init(runtime: runtime, resources: resources, model: runtime.appendingPathComponent("model"),
                   script: "Semantic/faces.py", limit: 4 << 20, fixed: false)
    }

    func detect(_ image: CGImage) throws -> [FaceDetection] {
        do {
            let payload = try encode { try Self.imageFrame(image, bgr: $0) }
            let faces = try JSONDecoder().decode([FaceDetection].self, from: payload)
            guard FaceDetection.validFrame(faces) else { throw fault("检测框或 512 维特征不符合要求") }
            return faces
        } catch {
            if available { invalidate() }
            throw fault("SCRFD-10GF 与 LVFace-B 分析失败 · " + error.localizedDescription)
        }
    }
}
