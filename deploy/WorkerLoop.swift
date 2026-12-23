import CryptoKit
import Foundation

struct WorkerLoop {
    enum Mode: String { case once, run, serve }
    // A nil output means decode failed. Reject an invalid result for this
    // frame only. A thrown encoder error still stops the node.
    enum Output {
        case vector(Data)
        case pose([String: Any])
        case invalid
    }
    typealias Encode = (Data, String) throws -> Output?

    let device: MacDevice
    let profile: String
    let extensions: [String]?
    let pressure: () -> String
    let sleep: (Double) -> Void

    private func state(_ response: [String: Any], _ allowed: String...) throws -> String {
        guard let value = response["state"] as? String, allowed.contains(value) else {
            throw DeviceFailure.incompatible
        }
        return value
    }

    private func fail(_ lease: String, _ reason: String, pressure: String? = nil) throws -> String {
        var payload = ["profile": profile, "lease": lease, "reason": reason]
        payload["pressure"] = pressure
        let reply = try device.call("jobs.fail", payload)
        return try state(reply, "retry", "failed", "stale")
    }

    func run(_ mode: Mode, warmup: () throws -> Encode) throws {
        var encode: Encode?
        var interrupted: String?
        var previous = ""
        repeat {
            var outcome: String
            var delay = 0.0
            do {
                if let lease = interrupted {
                    _ = try fail(lease, "interrupted")
                    interrupted = nil
                }
                if let encode {
                    var claim: [String: Any] = ["profile": profile, "backend": "mac",
                        "pressure": mode == .once ? "" : pressure()]
                    if let extensions { claim["extensions"] = extensions }
                    let job = try device.call("jobs.claim", claim)
                    outcome = try state(job, "waiting", "paused", "disabled", "stale", "retry", "failed", "leased")
                    if outcome == "leased" {
                        guard job["profile"] as? String == profile,
                              let frame = job["frame"] as? String, let digest = frame.components(separatedBy: ".").last,
                              Data(base64Encoded: digest)?.count == 32,
                              let lease = job["lease"] as? String, UUID(uuidString: lease) != nil,
                              let seconds = job["delay"] as? Double, seconds.isFinite, seconds >= 0 else {
                            throw DeviceFailure.incompatible
                        }
                        interrupted = lease
                        outcome = try autoreleasepool { try process(lease, digest, encode, mode) }
                        interrupted = nil
                        delay = seconds
                    }
                } else {
                    let check = try device.call("jobs.check", ["profile": profile])
                    outcome = try state(check, "ready", "paused", "disabled")
                    if outcome == "ready", mode != .once, !pressure().isEmpty { outcome = "paused" }
                }
            } catch DeviceFailure.connection where mode == .serve,
                    DeviceFailure.localNetworkDenied where mode == .serve {
                outcome = "offline"
            }
            if outcome == "ready" {
                encode = try warmup()
                continue
            }
            let idle = ["paused", "waiting", "offline", "disabled"].contains(outcome)
            if !idle || previous != outcome {
                print(outcome)
                fflush(stdout)
                previous = outcome
            }
            if outcome == "waiting" && mode != .serve { return }
            if outcome == "disabled" && mode != .serve { throw DeviceFailure.incompatible }
            if mode == .once { return }
            if idle || delay > 0 { sleep(idle ? 15 : delay) }
        } while true
    }

    private func process(_ lease: String, _ digest: String, _ encode: Encode, _ mode: Mode) throws -> String {
        func yieldForBattery() throws -> Bool {
            guard mode != .once, pressure() == "battery" else { return false }
            _ = try fail(lease, "interrupted", pressure: "battery")
            return true
        }
        var bytes = Data()
        var total: Int?
        while true {
            if try yieldForBattery() { return "paused" }
            let part = try device.call("jobs.input", ["profile": profile, "lease": lease, "offset": bytes.count])
            if try state(part, "ok", "stale") == "stale" { return "stale" }
            guard let size = part["size"] as? Int, let data = part["data"] as? String,
                  let expected = part["digest"] as? String, let ext = part["extension"] as? String else {
                throw DeviceFailure.incompatible
            }
            guard size > 0, size <= 512 * 1024 * 1024 else { return try fail(lease, "size") }
            if let extensions, !extensions.contains(ext) { return try fail(lease, "decode") }
            guard (total ?? size) == size, expected == digest, let chunk = Data(base64Encoded: data),
                  !chunk.isEmpty, bytes.count + chunk.count <= size else { return try fail(lease, "digest") }
            total = size
            bytes.append(chunk)
            if bytes.count < size { continue }
            guard Data(SHA256.hash(data: bytes)).base64EncodedString() == digest else { return try fail(lease, "digest") }
            if try yieldForBattery() { return "paused" }
            let output: Output?
            do { output = try encode(bytes, ext) }
            catch {
                _ = try? fail(lease, "encode")
                throw error
            }
            var payload: [String: Any] = ["profile": profile, "lease": lease]
            switch output {
            case .vector(let vector): payload["vector"] = vector.base64EncodedString()
            case .pose(let pose): payload["pose"] = pose
            case .invalid: return try fail(lease, "encode")
            case nil: return try fail(lease, "decode")
            }
            let result = try device.call("jobs.submit", payload)
            return try state(result, "accepted", "stale")
        }
    }
}
