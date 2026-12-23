#if LUMA2
import Foundation

// A single abortable, offline process handles one request at a time.
// The wire format contains no service token, lease, file name or cache path.
final class MacWorkerProcess {
    typealias Packet = MacWorkerSession.Packet
    enum Failure: Error { case engine }

    let capability: MacWorkerCapability
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let lock = NSLock()
    private var watchdog: DispatchSourceTimer?
    private let timeout: TimeInterval
    private var stopped = false
    private var deadline: DispatchTime = .distantFuture

    var available: Bool { lock.withLock { !stopped } && process.isRunning }

    init(interpreter: URL, script: URL, capability: MacWorkerCapability, timeout: TimeInterval = 90,
         pressure: @escaping () -> Bool) throws {
        self.capability = capability
        self.timeout = timeout
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        let model = capability.modelDirectory ?? capability.runtime.appendingPathComponent("model")
        process.arguments = ["-p", "(version 1)(allow default)(deny network*)", interpreter.path, "-I", "-B",
                             script.path, capability.profile, model.path,
                             capability.surface ? "1" : "0"]
        process.currentDirectoryURL = scratch
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": scratch.path, "TMPDIR": scratch.path + "/",
            "CFFIXED_USER_HOME": scratch.path, "HF_HUB_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1",
            "TRANSFORMERS_OFFLINE": "1", "TOKENIZERS_PARALLELISM": "false"]
        process.qualityOfService = .background
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in try? fm.removeItem(at: scratch) }
        do {
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0, !pressure()
            else { throw Failure.engine }
            try process.run()
            // Arm only after launching the child. A cancellation arriving
            // during spawn must stop the child, not a not-yet-running task.
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            deadline = .now() + timeout
            timer.schedule(deadline: .now(), repeating: .milliseconds(100))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if pressure() || lock.withLock({ .now() >= self.deadline }) { stop() }
            }
            watchdog = timer
            timer.resume()
            guard !pressure(), try response(limit: 1024)["ready"] as? Bool == true else { throw Failure.engine }
        } catch {
            stop()
            if !process.isRunning { try? fm.removeItem(at: scratch) }
            throw Failure.engine
        }
    }

    deinit { stop() }

    func stop() {
        guard lock.withLock({
            guard !stopped else { return false }
            stopped = true
            return true
        }) else { return }
        watchdog?.cancel()
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(300)) { [process] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private func response(limit: Int) throws -> Packet {
        func read(_ count: Int) throws -> Data {
            var bytes = Data()
            while bytes.count < count {
                guard let part = try output.fileHandleForReading.read(upToCount: count - bytes.count), !part.isEmpty
                else { throw Failure.engine }
                bytes.append(part)
            }
            return bytes
        }
        let length = try read(4).reduce(0) { $0 << 8 | Int($1) }
        guard (1...limit).contains(length),
              let packet = try JSONSerialization.jsonObject(with: read(length)) as? Packet else { throw Failure.engine }
        return packet
    }

    func encode(_ bytes: Data, _ options: Packet) throws -> Packet {
        guard lock.withLock({
            deadline = .now() + timeout
            return !stopped
        }), process.isRunning else { throw Failure.engine }
        let header = try JSONSerialization.data(withJSONObject: options)
        guard header.count <= 8192, bytes.count <= 512 << 20 else { throw Failure.engine }
        let sizes = [UInt32(header.count).bigEndian, UInt32(bytes.count).bigEndian]
        try input.fileHandleForWriting.write(contentsOf: sizes.withUnsafeBytes { Data($0) })
        try input.fileHandleForWriting.write(contentsOf: header)
        try input.fileHandleForWriting.write(contentsOf: bytes)
        // 64 LVFace descriptors in JSON can exceed the existing MHR limit.
        let result = try response(limit: capability.profile == MacWorkerCapability.faceProfile ? 1 << 20 : 600 << 10)
        // The per-person selection window starts at completion. Cold start
        // and inference time must not consume it.
        lock.withLock { deadline = .now() + timeout }
        return result
    }
}
#endif
