#if LUMA2
import CryptoKit
import Foundation

struct MacWorkerCapability: Equatable {
    static let faceProfile = "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"
    let profile: String
    let runtime: URL
    var surface = false
    var dimensions: Int?
    var modelDirectory: URL?

    var supported: Bool {
        profile == Self.faceProfile || profile == RTMPose.guidedModel ||
            (profile == SemanticProfile.sharedID && dimensions == SemanticProfile.shared.dimensions)
    }

    func validVector(_ encoded: String) -> Bool {
        guard supported, let dimensions, let data = Data(base64Encoded: encoded), data.count == dimensions * 4 else { return false }
        let norm = data.withUnsafeBytes { values in
            stride(from: 0, to: data.count, by: 4).reduce(0.0) {
                let bits = values.loadUnaligned(fromByteOffset: $1, as: UInt32.self)
                let value = Double(Float(bitPattern: UInt32(littleEndian: bits)))
                return $0 + value * value
            }
        }
        return (0.999...1.001).contains(norm)
    }

    static func validFaces(_ frame: [String: Any]) -> Bool {
        for key in ["width", "height"] {
            guard let n = frame[key] as? NSNumber, CFGetTypeID(n) == CFNumberGetTypeID(),
                  !CFNumberIsFloatType(n), (1...2560).contains(n.doubleValue) else { return false }
        }
        // Reject extra fields so a name, path or identity can never ride along.
        guard frame.count == 4, let digest = frame["digest"] as? String, digest.utf8.count == 44,
              let bytes = Data(base64Encoded: digest), bytes.count == 32, bytes.base64EncodedString() == digest,
              let rows = frame["detections"] as? [[String: Any]], rows.count <= 64 else { return false }
        func coordinates(_ values: [NSNumber], count: Int, minimum: Double = 0) -> Bool {
            values.count == count && values.allSatisfy {
                CFGetTypeID($0) == CFNumberGetTypeID() && (minimum...1).contains($0.doubleValue)
            }
        }
        return rows.allSatisfy { row in
            guard row.count == 4, let box = row["box"] as? [NSNumber], coordinates(box, count: 4),
                  NormalizedBox(box.map(\.doubleValue)) != nil,
                  let eyes = row["eyes"] as? [[NSNumber]], eyes.isEmpty || eyes.count == 2,
                  eyes.allSatisfy({ coordinates($0, count: 2) }),
                  let score = row["confidence"] as? NSNumber, coordinates([score], count: 1),
                  let vector = row["vector"] as? [NSNumber], coordinates(vector, count: 512, minimum: -1)
            else { return false }
            let norm = vector.reduce(0.0) { $0 + $1.doubleValue * $1.doubleValue }
            return 0.999 < norm && norm < 1.001
        }
    }

    var supportsTIFF: Bool {
        [SemanticProfile.gemma560.remoteID, RTMPose.guidedModel, Self.faceProfile].contains(profile)
    }

    func extensions(allowTIFF: Bool) -> [String] {
        ["jpg", "jpeg", "png"] + (allowTIFF && supportsTIFF ? ["tif", "tiff"] : [])
    }

    func report(allowTIFF: Bool) -> [String: Any] {
        var fields: [String: Any] = ["profile": profile, "backend": "mac", "extensions": extensions(allowTIFF: allowTIFF)]
        if surface { fields["surface"] = true }
        return fields
    }
}

// One paired device. The serial caller owns all leases and the single model
// process, including the transient SAM selection for the most recent frame.
final class MacWorkerSession {
    typealias Packet = [String: Any]
    typealias Encode = (Data, Packet) throws -> Packet
    typealias Call = (String, Packet) throws -> Packet

    struct Outcome {
        let state: String
        var delay = 0.0
    }

    // The Python process alone owns short-lived, detached MHR tensors. The
    // parent remembers no input bytes, projections or guides between leases.
    private struct Selection {
        let lease, frame: String
        let deadline = DispatchTime.now() + 90
        var remaining: Int
    }
    private var retained: Selection?
    var selecting: Bool {
        guard let retained else { return false }
        return retained.remaining > 0 && .now() < retained.deadline
    }

    // The model watchdog runs off the session queue. A manual lease can
    // finish during browsing, but never overrides battery or user pause.
    private let leaseLock = NSLock()
    private var manual = false
    func interruption(_ pressure: String) -> String {
        pressure == "editing" && leaseLock.withLock({ manual }) ? "" : pressure
    }

    private let call: Call
    private struct Pending {
        let operation, profile, lease: String
        var pressure = ""
    }
    private var pending = [Pending]()
    // Only this pairing remembers the NAS copy revisions, never local paths.
    private var skipped = [Int: DispatchTime]()
    private var allowTIFF = true, allowFace = true

    init(call: @escaping Call) { self.call = call }

    // Negotiation belongs to this pairing. Retry the current protocol after
    // a manual restart (for example, when the NAS was just updated).
    func resetCompatibility() {
        skipped.removeAll()
        allowTIFF = true
        allowFace = true
    }

    var warning: String {
        allowTIFF ? "" : (allowFace ? "当前 NAS 不支持 TIFF。" : "当前 NAS 不支持 TIFF 和人脸任务。")
    }

    func reports(_ capabilities: [MacWorkerCapability]) -> [Packet] {
        capabilities.filter { $0.supported && (allowFace || $0.profile != MacWorkerCapability.faceProfile) }
            .map { $0.report(allowTIFF: allowTIFF) }
    }

    private func state(_ response: Packet, _ allowed: String...) throws -> String {
        guard let value = response["state"] as? String, allowed.contains(value) else {
            throw DeviceFailure.incompatible
        }
        return value
    }

    // Never store frames, paths or bytes in the recovery queue. A lost
    // response can be recovered on reconnect, an accepted result is final.
    func release(pressure: String) throws {
        if !pressure.isEmpty {
            // "unavailable" withdraws this model, so return the other leases
            // before sending that last signal.
            for index in pending.indices {
                pending[index].pressure = pressure == "unavailable" && index + 1 < pending.count ? "manual" : pressure
            }
        }
        while let current = pending.first {
            var fields = ["profile": current.profile, "lease": current.lease, "reason": "interrupted"]
            if !current.pressure.isEmpty { fields["pressure"] = current.pressure }
            _ = try state(call(current.operation, fields), "retry", "failed", "stale")
            pending.removeFirst()
        }
    }

    func poll(_ capabilities: [MacWorkerCapability], pressure: @escaping () -> String, accepted: () -> Void = {},
              warmup: (MacWorkerCapability) throws -> Encode) throws -> Outcome {
        var keep = false
        defer { if !keep { retained = nil } }
        let result = try request(capabilities, pressure: { [self] in interruption(pressure()) },
                                 accepted: accepted, warmup: warmup)
        keep = selecting && pressure().isEmpty && ["waiting", "accepted"].contains(result.state)
        return result
    }

    private func request(_ capabilities: [MacWorkerCapability], pressure: @escaping () -> String, accepted: () -> Void,
                         warmup: (MacWorkerCapability) throws -> Encode) throws -> Outcome {
        let busy = pressure()
        let waiting = busy.isEmpty && MacWorkerOriginal.waitingForOpen
        try release(pressure: busy)
        skipped = skipped.filter { $0.value > .now() }
        var response: Packet
        while true {
            let offered = reports(capabilities)
            guard !offered.isEmpty else { return Outcome(state: "incompatible") }
            var demand: Packet = ["capabilities": offered, "pressure": waiting ? "manual" : busy]
            if !skipped.isEmpty { demand["skip"] = Array(skipped.keys) }
            response = try call("jobs.demand", demand)
            // Only a lease-free, explicit refusal can narrow the feature set.
            guard response.count == 1, response["state"] as? String == "incompatible" else { break }
            if !skipped.isEmpty {
                skipped.removeAll() // NAS rollback
            } else if allowTIFF && capabilities.contains(where: \.supportsTIFF) {
                allowTIFF = false
            } else if allowFace && offered.count > 1 &&
                        capabilities.contains(where: { $0.profile == MacWorkerCapability.faceProfile }) {
                allowFace = false
            } else { break }
            if pressure() != busy { return Outcome(state: pressure()) }
        }
        if !busy.isEmpty { return Outcome(state: busy) }
        if waiting { return Outcome(state: "volume") }
        let demand = try state(response, "waiting", "paused", "disabled", "incompatible", "ready")
        guard demand == "ready" else { return Outcome(state: demand) }
        guard let capability = capabilities.first(where: { $0.supported && $0.profile == response["profile"] as? String }),
              allowFace || capability.profile != MacWorkerCapability.faceProfile,
              let requested = response["surface"] as? Bool, !requested || capability.surface
        else { throw DeviceFailure.incompatible }
        if !pressure().isEmpty { return Outcome(state: pressure()) }
        var request = capability.report(allowTIFF: allowTIFF)
        request["pressure"] = ""
        if !capability.surface { retained = nil }
        if !requested {
            var claim = request
            claim["batch"] = 4
            claim["direct"] = "smb-v1"
            if !skipped.isEmpty { claim["skip"] = Array(skipped.keys) }
            let job = try call("jobs.claim", claim)
            let status = try state(job, "waiting", "paused", "disabled", "stale", "retry", "failed", "leased")
            if status == "leased" {
                return try run(job, capability: capability, surface: false, pressure: pressure,
                               accepted: accepted, warmup: warmup)
            }
            guard status == "waiting", capability.surface, job["surface"] as? Bool == true
            else { return Outcome(state: status) }
        }
        // The transient selection expires in 20 s. Claim it before cold start.
        if !pressure().isEmpty { return Outcome(state: pressure()) }
        request.removeValue(forKey: "surface")
        let job = try call("surface.claim", request)
        let status = try state(job, "waiting", "paused", "disabled", "stale", "retry", "failed", "job")
        guard status == "job" else { return Outcome(state: status) }
        return try run(job, capability: capability, surface: true, pressure: pressure,
                       accepted: accepted, warmup: warmup)
    }

    private func run(_ first: Packet, capability: MacWorkerCapability, surface: Bool, pressure: @escaping () -> String,
                     accepted: () -> Void, warmup: (MacWorkerCapability) throws -> Encode) throws -> Outcome {
        let batch = !surface && first["batch"] != nil
        let extra = first["batch"] as? [Any] ?? []
        let jobs = [first] + extra.prefix(3).compactMap { $0 as? Packet }
        defer {
            if !pending.isEmpty {
                let reason = pressure()
                try? release(pressure: reason.isEmpty ? "manual" : reason)
            }
        }
        var seen = Set<UUID>()
        for job in jobs {
            guard let lease = job["lease"] as? String, let id = UUID(uuidString: lease),
                  seen.insert(id).inserted else { continue }
            pending.append(Pending(operation: surface ? "surface.fail" : "jobs.fail",
                                   profile: capability.profile, lease: lease))
        }
        guard pending.count == jobs.count, jobs.count == extra.count + 1,
              first["batch"] == nil || (batch && first["batch"] is [Any]),
              jobs.dropFirst().allSatisfy({ $0["state"] as? String == "leased" && $0["batch"] == nil }),
              jobs.allSatisfy({ job in
                  guard let delay = job["delay"] as? Double, delay.isFinite, delay >= 0 else { return false }
                  return job["profile"] as? String == capability.profile
              }) else {
            throw DeviceFailure.incompatible
        }
        leaseLock.withLock { manual = jobs.count == 1 && first["manual"] as? Bool == true }
        defer { leaseLock.withLock { manual = false } }
        var encoder: Encode?
        func prepare() throws -> Encode {
            if let encoder { return encoder }
            let loaded = try warmup(capability)
            encoder = loaded
            return loaded
        }
        let extensions = capability.extensions(allowTIFF: allowTIFF)
        let originals = jobs.map { surface ? nil : MacWorkerOriginal($0, extensions: extensions, pressure: pressure) }
        defer { originals.forEach { $0?.cancel() } }
        let gemma = batch && capability.profile == SemanticProfile.gemma560.remoteID
        var inputs = Inputs(originals: originals, gemma: gemma)
        var result = Outcome(state: "waiting")
        for (index, job) in jobs.enumerated() {
            result = try autoreleasepool {
                try process(job, capability: capability, surface: surface, batch: batch, pressure: pressure,
                            accepted: accepted, prepare: prepare, inputs: &inputs, index: index)
            }
            if result.state == "restricted" && !pending.isEmpty { continue }
            if gemma && ["retry", "failed", "stale"].contains(result.state) { continue }
            guard result.state == "accepted" else { break }
        }
        result.delay = first["delay"] as? Double ?? 0
        return result
    }

    // This buffer lives only for the current claim. Keep the original slot of
    // every result, even across unavailable, oversized or excluded copies.
    private struct Inputs {
        let originals: [MacWorkerOriginal?]
        let gemma: Bool
        var staged = [Int: MacWorkerOriginal.Input]()
        var results = [Int: (receipt: Packet, output: Packet)]()

        mutating func take(_ index: Int) -> MacWorkerOriginal.Input? {
            staged.removeValue(forKey: index) ?? originals[index]?.take()
        }

        mutating func embed(_ bytes: Data, at index: Int, pressure: () -> String, encode: Encode) throws -> Packet? {
            let limit = 32 << 20
            guard bytes.count <= limit else { return try encode(bytes, [:]) }
            let later = originals.indices.dropFirst(index + 1)
            for slot in later {
                guard pressure().isEmpty, originals[index]?.allowed == true else { return [:] }
                guard let original = originals[slot], original.size <= limit,
                      original.allowed, staged[slot] == nil, results[slot] == nil else { continue }
                staged[slot] = original.take()
                if case .waiting = staged[slot] { return nil }
            }
            var slots = [index], sizes = [bytes.count], data = bytes
            for slot in later {
                guard case let .verified(frame, _) = staged[slot], originals[slot]?.allowed == true else { continue }
                slots.append(slot)
                sizes.append(frame.count)
                data.append(frame)
            }
            guard pressure().isEmpty, originals[index]?.allowed == true else { return [:] }
            guard slots.count > 1, slots.dropFirst().allSatisfy({ originals[$0]?.allowed == true })
            else { return try encode(bytes, [:]) }
            let reply = try encode(data, ["sizes": sizes])
            guard reply.count == 1, let rows = reply["results"] as? [Packet], rows.count == slots.count
            else { throw MacWorkerProcess.Failure.engine }
            for (slot, row) in zip(slots.dropFirst(), rows.dropFirst()) {
                guard case let .verified(frame, digest) = staged.removeValue(forKey: slot)
                else { throw MacWorkerProcess.Failure.engine }
                results[slot] = (["digest": digest, "size": frame.count], row)
            }
            return rows[0]
        }
    }

    private func process(_ job: Packet, capability: MacWorkerCapability, surface: Bool, batch: Bool,
                         pressure: () -> String, accepted: () -> Void, prepare: () throws -> Encode,
                         inputs: inout Inputs, index: Int) throws -> Outcome {
        let original = inputs.originals[index]
        let next = index + 1 < inputs.originals.count ? inputs.originals[index + 1] : nil
        guard job["profile"] as? String == capability.profile,
              let lease = job["lease"] as? String, UUID(uuidString: lease) != nil,
              let delay = job["delay"] as? Double, delay.isFinite, delay >= 0 else {
            throw DeviceFailure.incompatible
        }
        let payload = ["profile": capability.profile, "lease": lease]
        let prefix = surface ? "surface." : "jobs."
        func message(_ op: String, _ fields: Packet) throws -> Packet {
            var fields = fields
            if batch && op == "submit" { fields["batch"] = true }
            let reply = try call(prefix + op, fields.merging(payload) { _, fixed in fixed })
            let status = reply["state"] as? String
            if op == "fail" || (op == "submit" && status == "accepted") || status == "stale" {
                pending.removeAll { $0.lease == lease }
            }
            if op == "submit" && status == "accepted" { accepted() }
            return reply
        }
        func fail(_ reason: String) throws -> Outcome {
            let response = try message("fail", ["reason": reason])
            return try Outcome(state: state(response, "retry", "failed", "stale"), delay: delay)
        }
        func restricted() throws -> Outcome {
            // An older NAS understands only the interrupted/manual fallback.
            let reply = try message("fail", ["reason": "interrupted", "pressure": "manual", "restricted": true])
            if try state(reply, "retry", "failed", "stale") == "retry",
               let revision = reply["revision"] as? Int, revision > 0, skipped.count < 512 {
                skipped[revision] = .now() + 120
            }
            return Outcome(state: "restricted")
        }
        func interrupted() throws -> Outcome? {
            let reason = pressure()
            guard !reason.isEmpty || original?.allowed == false else { return nil }
            if reason.isEmpty && original?.sourceChanged == false { return try restricted() }
            next?.cancel()
            try release(pressure: reason.isEmpty ? "manual" : reason)
            return Outcome(state: reason.isEmpty ? "restricted" : reason)
        }
        if let stopped = try interrupted() { return stopped }
        if !surface && job["direct"] != nil && original == nil { return try fail("digest") }
        guard let frame = job["frame"] as? String, let digest = frame.components(separatedBy: ".").last,
              Data(base64Encoded: digest)?.count == 32 else { return try fail("digest") }
        var options: Packet = [:]
        if surface {
            // Never forward the lease, frame id, reusable handle or any
            // server-supplied path or CLI option to the offline interpreter.
            for key in ["width", "height", "digest", "guide", "focal35"] { options[key] = job[key] }
            guard options["width"] != nil, options["height"] != nil,
                  options["digest"] != nil, options["guide"] != nil else { return try fail("digest") }
        } else if capability.surface && job["surfaceSession"] as? Bool == true {
            options["camera"] = true
        }
        let encode: Encode
        do { encode = try prepare() }
        catch {
            if let stopped = try interrupted() { return stopped }
            try? release(pressure: "unavailable")
            throw error
        }
        if let stopped = try interrupted() { return stopped }
        if surface, let selection = retained, selecting, selection.frame == frame,
           selection.lease == job["reuse"] as? String {
            var reuse = options
            reuse["reuse"] = true
            let reply: Packet
            do { reply = try encode(Data(), reuse) }
            catch {
                if let stopped = try interrupted() { return stopped }
                _ = try? fail("encode")
                throw error
            }
            if let stopped = try interrupted() { return stopped }
            // Only a missing/expired session permits a new authorized read.
            // A rejected selection is final and must never run SAM again.
            if reply["error"] as? String != "expired" {
                guard reply.count == 1, let mesh = reply["surface"] as? Packet else { return try fail("unmatched") }
                retained?.remaining -= 1
                let result = try message("submit", ["surface": mesh, "reuse": selection.lease])
                return try Outcome(state: state(result, "accepted", "stale"), delay: delay)
            }
        }
        retained = nil
        let cached = inputs.results.removeValue(forKey: index)
        var bytes = Data(), direct = cached?.receipt
        switch cached == nil ? inputs.take(index) : nil {
        case .verified(let data, let actual):
            guard actual == digest else { return try fail("digest") }
            bytes = data
            direct = ["digest": actual, "size": bytes.count]
        case .changed: return try fail("digest")
        case .waiting: return Outcome(state: "volume")
        case .blocked: return try interrupted() ?? restricted()
        case .unmounted, nil: break
        }
        if direct == nil {
            var total: Int?, ext: String?
            repeat {
                if let stopped = try interrupted() { return stopped }
                let part = try message("input", ["offset": bytes.count])
                if try state(part, "ok", "stale") == "stale" { return Outcome(state: "stale") }
                guard let size = part["size"] as? Int, (1...(512 << 20)).contains(size) else { return try fail("size") }
                guard let type = part["extension"] as? String, capability.extensions(allowTIFF: allowTIFF).contains(type),
                      (ext ?? type) == type, (total ?? size) == size, part["digest"] as? String == digest,
                      let encoded = part["data"] as? String, let chunk = Data(base64Encoded: encoded),
                      !chunk.isEmpty, bytes.count + chunk.count <= size else { return try fail("digest") }
                total = size
                ext = type
                bytes.append(chunk)
            } while bytes.count < total!
            if let stopped = try interrupted() { return stopped }
            guard Data(SHA256.hash(data: bytes)).base64EncodedString() == digest else { return try fail("digest") }
        }
        if let stopped = try interrupted() { return stopped }
        let output: Packet
        do {
            if let cached {
                output = cached.output
            } else if inputs.gemma && direct != nil {
                guard let vectors = try inputs.embed(bytes, at: index, pressure: pressure, encode: encode)
                else { return Outcome(state: "volume") }
                output = vectors
            } else {
                next?.start()
                output = try encode(bytes, options)
            }
        }
        catch {
            if let stopped = try interrupted() { return stopped }
            _ = try? fail("encode")
            throw error
        }
        if let stopped = try interrupted() { return stopped }
        if let error = output["error"] as? String {
            let allowed = surface ? ["decode", "unmatched", "digest"] : ["decode"]
            return try fail(allowed.contains(error) ? error : "encode")
        }
        if surface {
            guard output.count == 1, output["surface"] is Packet else { return try fail("encode") }
        } else if capability.profile == MacWorkerCapability.faceProfile {
            guard output.count == 1, let faces = output["faces"] as? Packet, MacWorkerCapability.validFaces(faces)
            else { return try fail("encode") }
        } else if capability.dimensions != nil {
            guard output.count == 1, let vector = output["vector"] as? String, capability.validVector(vector)
            else { return try fail("encode") }
        } else {
            let camera = options["camera"] != nil
            guard let pose = output["pose"] as? Packet,
                  Set(output.keys).isSubset(of: camera ? ["pose", "focal35", "retained"] : ["pose"])
            else { return try fail("encode") }
            if let lens = output["focal35"] {
                guard let number = lens as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
                      (1...65535).contains(number.doubleValue) else { return try fail("encode") }
            }
            if let flag = output["retained"] {
                let count = (pose["bodies"] as? [Packet] ?? []).filter { $0["guide"] != nil }.count
                guard flag as? Bool == true, count > 0 else { return try fail("encode") }
                retained = Selection(lease: lease, frame: frame, remaining: count)
            }
        }
        var submission = output
        submission["direct"] = direct
        let result = try message("submit", submission)
        // A repair with a different projection is a frame-level rejection.
        // Return this still-active lease without disabling other modules.
        if !surface && result["state"] as? String == "invalid" { return try fail("encode") }
        let status = try state(result, "accepted", "stale")
        let paused = batch && result["paused"] as? Bool == true
        if paused { next?.cancel() }
        if status == "accepted", !surface, let selection = retained, let cache = result["cache"],
           (cache as? [Any])?.isEmpty != true {
            // jobs.submit is terminal. The optional cache can never fail or
            // release that lease again, even when mesh delivery is interrupted.
            cacheMeshes(cache, output: output, selection: selection, encode: encode) {
                original?.allowed == false ? "manual" : pressure()
            }
        }
        if paused {
            // Returning the tail marks this module paused, which would
            // invalidate the current frame's authorized mesh submissions.
            try? release(pressure: "manual")
            return Outcome(state: "paused")
        }
        return Outcome(state: status, delay: delay)
    }

    private func cacheMeshes(_ cache: Any, output: Packet, selection: Selection,
                             encode: Encode, pressure: () -> String) {
        defer {
            // The child releases the last selection itself. A partial list
            // needs an explicit discard. A busy child is stopped by its gate.
            if selecting && pressure().isEmpty { _ = try? encode(Data(), ["discard": true]) }
            retained = nil
        }
        guard let targets = cache as? [Any], targets.count <= 64,
              let pose = output["pose"] as? Packet, let bodies = pose["bodies"] as? [Packet],
              let width = pose["width"] as? Int, let height = pose["height"] as? Int,
              let digest = pose["digest"] as? String else { return }
        let guides = bodies.compactMap { Self.guide($0["guide"]) }
        guard guides.count == selection.remaining else { return }
        var used = Set<Int>()
        for target in targets {
            guard pressure().isEmpty, selecting else { break }
            guard let guide = Self.guide(target), let index = guides.firstIndex(of: guide),
                  !used.contains(index), !guides.enumerated().contains(where: { other, candidate in
                      other != index && guide.allSatisfy { name, ray in
                          zip(ray, candidate[name]!).allSatisfy { abs($0 - $1) <= 1e-5 }
                      }
                  }) else { continue }
            used.insert(index)
            var view: Packet = ["width": width, "height": height, "digest": digest, "guide": guide, "reuse": true]
            view["focal35"] = output["focal35"]
            // The child receives only frame parameters and rays, never a lease
            // or a second copy of the source. Expiry is final for this request.
            guard let reply = try? encode(Data(), view), reply["error"] as? String != "expired" else { break }
            guard reply.count == 1, let mesh = reply["surface"] as? Packet else { continue }
            retained?.remaining -= 1
            guard pressure().isEmpty, .now() < selection.deadline else { break }
            guard let data = try? JSONSerialization.data(withJSONObject: mesh, options: .withoutEscapingSlashes),
                  let valid = try? RTMPose.decodeSurface(data, width: width, height: height) else { continue }
            let fields: Packet = ["profile": RTMPose.guidedModel, "lease": selection.lease, "guide": guide, "mesh": valid]
            guard pressure().isEmpty, .now() < selection.deadline,
                  let response = try? call("jobs.mesh", fields),
                  let state = response["state"] as? String, ["accepted", "invalid"].contains(state) else { break }
        }
    }

    private static let joints = Set(["nose"] + ["left", "right"].flatMap { side in
        ["Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"].map { side + $0 }
    })

    private static func guide(_ value: Any?) -> [String: [Double]]? {
        guard let raw = value as? [String: [NSNumber]], Set(raw.keys) == joints else { return nil }
        for ray in raw.values {
            guard ray.count == 3, ray.allSatisfy({ CFGetTypeID($0) == CFNumberGetTypeID() }) else { return nil }
        }
        // NSDecimalNumber.doubleValue can move a ray by one ULP. Decode the
        // same JSON sent by jobs.submit so jobs.mesh keeps the exact person key.
        guard let data = try? JSONSerialization.data(withJSONObject: raw),
              let result = try? JSONDecoder().decode([String: [Double]].self, from: data) else { return nil }
        for ray in result.values {
            guard (-3...4).contains(ray[0]), (-3...4).contains(ray[1]), (0.1...6).contains(ray[2]) else { return nil }
        }
        guard abs(result["leftHip"]![2] + result["rightHip"]![2] - 2) <= 1e-5 else { return nil }
        return result
    }
}
#endif
