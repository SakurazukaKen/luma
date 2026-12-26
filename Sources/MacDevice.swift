import CryptoKit
import Foundation
import Network
import Security

#if LUMA2
// A watch can stay open for seconds by design. Only short interactive calls
// should compete with bulk SMB traffic. Never replay a device operation.
final class NASWorkload {
    static let shared = NASWorkload()
    private let lock = NSLock()
    private var transfers = 0, interactive = 0
    var transferring: Bool { lock.withLock { transfers > 0 } }
    var shouldYield: Bool { lock.withLock { interactive > 0 } }

    func startTransfer() { lock.withLock { transfers += 1 } }
    func endTransfer() { lock.withLock { transfers -= 1 } }

    func request<T>(_ operation: String, send: (Int) throws -> T) rethrows -> T {
        if operation == "backup.verifyBatch" { return try send(60) }
        // Polling can span every page of a large library. Keep its longer
        // network timeout without treating the entire poll as a user gesture.
        let timeout = transferring ? 24 : 12
        if ["status", "protection.check", "jobs.overview", "ratings.sync"].contains(operation) {
            return try send(timeout)
        }
        guard operation == "faces.groups" || operation == "faces.portraits" else { return try send(12) }
        lock.withLock { interactive += 1 }
        defer { lock.withLock { interactive -= 1 } }
        return try send(timeout)
    }
}
#endif

enum DeviceFailure: LocalizedError {
    case code, workerCode, identity, incompatible, connection, unauthorized, forbidden, credential
    case localNetworkDenied

    var errorDescription: String? {
        switch self {
        case .code: return "请使用 Mac 专用的一次性配对码。"
        case .workerCode: return "请使用计算节点专用的一次性配对码。"
        case .identity: return "服务身份不匹配。请核对地址和配对码。"
        case .incompatible: return "设备服务响应不兼容，请核对服务与节点的版本。"
        case .connection: return "设备服务不可用，请检查地址和网络。"
        case .localNetworkDenied:
            #if LUMA_PREVIEW
            let app = "「Luma Preview」"
            #else
            let app = "当前应用"
            #endif
            return "尚未获准访问局域网。请在「系统设置 → 隐私与安全性 → 本地网络」中为\(app)开启权限，再回到应用重试。"
        case .unauthorized: return "配对码已失效或设备授权已撤销。"
        case .forbidden: return "当前设备无权执行此操作。"
        #if LUMA2 && !LUMA_PACKAGED_WORKER
        case .credential: return "无法读写本机配对凭据，请检查设备目录和文件权限。"
        #else
        case .credential: return "无法访问钥匙串中的设备凭据。"
        #endif
        }
    }
}

/// Direct calls block. Keep them off the main thread and out of offline startup.
struct MacDevice: Codable, Equatable {
    #if LUMA_PREVIEW
    static let previewHost = Bundle.main.infoDictionary?["LumaPreviewHost"] as? String ?? "127.0.0.1"
    static let service = "local.sakura.LumaSpec26Preview.devices"
    #elseif LUMA2 && !LUMA_PACKAGED_WORKER
    static let pairings = LocalPairings(parent: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
    #elseif LUMA2
    static let service = "local.sakura.Luma2.devices"
    #else
    static let service = "local.sakura.Luma.devices"
    #endif
    let host: String
    let port: UInt16
    let name: String
    var serviceID: String { pin }
    private let pin: String
    private let token: String

    enum Role: String { case mac, worker }

    #if LUMA2
    // The server pin alone identifies only the service. Scope the GUI's
    // opt-in to this pairing without putting the bearer token in defaults.
    var pairingID: String {
        Data(SHA256.hash(data: Data((pin + "\0" + token).utf8))).base64EncodedString()
    }
    #endif

    static func pair(host: String, port: UInt16, code: String, name: String, role: Role = .mac) throws -> MacDevice {
        let parts = code.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: ".")
        guard parts.count == 4, parts[0] == "luma1", parts[1] == role.rawValue,
            parts[2].count == 64, !parts[3].isEmpty else { throw role == .worker ? DeviceFailure.workerCode : DeviceFailure.code }
        let invitation = MacDevice(host: host, port: port, name: name, pin: parts[2], token: parts[3])
        let result = try invitation.call("pair", ["role": role.rawValue, "name": name])
        guard let token = result["token"] as? String else { throw DeviceFailure.incompatible }
        return MacDevice(host: host, port: port, name: name, pin: parts[2], token: token)
    }

    func call(_ operation: String, _ payload: [String: Any] = [:]) throws -> [String: Any] {
        #if LUMA_PREVIEW
        guard host == Self.previewHost, port == 7443, operation != "protection.clear" else { throw DeviceFailure.forbidden }
        #endif
        let request: [String: Any] = ["op": operation, "token": token, "payload": payload]
        var bytes = Data("LUMA1 ".utf8)
        bytes.append(try JSONSerialization.data(withJSONObject: request))
        bytes.append(10)
        #if LUMA2
        let data = try NASWorkload.shared.request(operation) { seconds in
            try DeviceExchange(seconds: seconds).send(bytes, to: self, pin: pin)
        }
        #else
        let data = try DeviceExchange().send(bytes, to: self, pin: pin)
        #endif
        guard let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw DeviceFailure.incompatible }
        switch response["error"] as? String {
        case "unauthorized": throw DeviceFailure.unauthorized
        case "forbidden": throw DeviceFailure.forbidden
        default: break
        }
        guard let result = response["result"] as? [String: Any] else { throw DeviceFailure.incompatible }
        return result
    }
}

/// Network.framework may resume a waiting connection when the user grants access.
struct DeviceRequest {
    enum Action: Equatable { case wait, send, fail(DeviceFailure) }
    let deadline: DispatchTime
    init(seconds: Int = 12) { deadline = .now() + .seconds(seconds) }
    private var submitted = false
    private var waitingFailure = DeviceFailure.connection

    func failure(_ reason: NWPath.UnsatisfiedReason?) -> DeviceFailure {
        guard !submitted else { return .connection }
        switch reason {
        case .localNetworkDenied: return .localNetworkDenied
        case nil, .notAvailable: return waitingFailure
        default: return .connection
        }
    }

    mutating func update(_ state: NWConnection.State, reason: NWPath.UnsatisfiedReason? = nil,
                         now: DispatchTime = .now()) -> Action {
        guard now < deadline else { return .fail(failure(reason)) }
        switch state {
        case .waiting(.posix(.ECONNREFUSED)):
            // A stopped service can report refusal as waiting, even on loopback.
            return .fail(.connection)
        case .waiting:
            waitingFailure = failure(reason)
            return .wait
        case .preparing:
            waitingFailure = .connection
            return .wait
        case .ready where !submitted:
            submitted = true
            return .send
        case .failed, .cancelled: return .fail(failure(reason))
        default: return .wait
        }
    }
}

/// One authenticated request per connection. All callbacks run on the same queue.
private final class DeviceExchange {
    private let queue = DispatchQueue(label: "local.sakura.Luma.device")
    private let done = DispatchSemaphore(value: 0)
    private var result: Result<Data, Error>?
    private var response = Data()
    // The timeout runs off the callback queue and must never wait for that queue to drain.
    private let requestLock = NSLock()
    private var request: DeviceRequest
    init(seconds: Int = 12) { request = DeviceRequest(seconds: seconds) }
    private let limit = 4 * 1024 * 1024

    private func finish(_ value: Result<Data, Error>) {
        guard result == nil else { return }
        result = value
        done.signal()
    }

    func send(_ bytes: Data, to device: MacDevice, pin: String) throws -> Data {
        guard !device.host.isEmpty, device.port > 0, let port = NWEndpoint.Port(rawValue: device.port),
              bytes.count <= limit else { throw DeviceFailure.connection }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let peer = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(peer) as? [SecCertificate],
                  let leaf = chain.first else {
                self.finish(.failure(DeviceFailure.identity))
                complete(false)
                return
            }
            let actual = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
                .map { String(format: "%02x", $0) }.joined()
            if actual != pin { self.finish(.failure(DeviceFailure.identity)) }
            complete(actual == pin)
        }, queue)
        let connection = NWConnection(host: NWEndpoint.Host(device.host), port: port,
                                      using: NWParameters(tls: tls))
        connection.stateUpdateHandler = { [weak connection] state in
            guard self.result == nil else { return }
            let reason = connection?.currentPath?.unsatisfiedReason
            let action = self.requestLock.withLock { self.request.update(state, reason: reason) }
            switch action {
            case .send:
                connection?.send(content: bytes, completion: .contentProcessed { [weak connection] error in
                    if let connection, error == nil {
                        self.receive(connection)
                    } else {
                        self.finish(.failure(DeviceFailure.connection))
                    }
                })
            case .fail(let error): self.finish(.failure(error))
            case .wait: break
            }
        }
        let deadline = request.deadline
        connection.start(queue: queue)
        defer { connection.cancel() }
        guard done.wait(timeout: deadline) == .success, let result else {
            let reason = connection.currentPath?.unsatisfiedReason
            throw requestLock.withLock { request.failure(reason) }
        }
        return try result.get()
    }

    private func receive(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: limit - response.count) {
            data, _, ended, error in
            if let data { self.response.append(data) }
            if self.response.last == 10 {
                self.finish(.success(self.response))
            } else if self.response.count >= self.limit {
                self.finish(.failure(DeviceFailure.incompatible))
            } else if ended || error != nil {
                self.finish(.failure(DeviceFailure.connection))
            } else {
                self.receive(connection)
            }
        }
    }
}

extension MacDevice {
    #if LUMA_TESTING
    // Only the isolated loopback scenario has a pairing. No test reads credentials from disk.
    static var loopbackPairing: MacDevice?
    static func saved(role: Role = .mac) throws -> MacDevice? {
        guard role == .mac, loopbackPairing?.host == "127.0.0.1" else { return nil }
        return loopbackPairing
    }
    func save(role: Role = .mac) throws { throw DeviceFailure.credential }
    static func forget(role: Role = .mac) throws { throw DeviceFailure.credential }
    #elseif LUMA2 && !LUMA_PACKAGED_WORKER
    static func saved(role: Role = .mac) throws -> MacDevice? { try pairings.saved(role) }
    func save(role: Role = .mac) throws { try Self.pairings.save(self, role: role) }
    static func forget(role: Role = .mac) throws { try pairings.forget(role) }
    #else
    private static func keychainItem(_ role: Role) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: role.rawValue,
            kSecAttrSynchronizable as String: false,
        ]
    }

    static func saved(role: Role = .mac) throws -> MacDevice? {
        var query = keychainItem(role)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw DeviceFailure.credential }
        return try JSONDecoder().decode(MacDevice.self, from: data)
    }

    func save(role: Role = .mac) throws {
        var item = Self.keychainItem(role)
        item[kSecValueData as String] = try JSONEncoder().encode(self)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else {
            throw DeviceFailure.credential
        }
    }

    static func forget(role: Role = .mac) throws {
        let status = SecItemDelete(keychainItem(role) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DeviceFailure.credential
        }
    }
    #endif
}

#if LUMA2 && !LUMA_PACKAGED_WORKER
// Keep GUI credentials outside the library's backup and export tree.
struct LocalPairings {
    let parent: URL
    private let name = "Luma2-Devices"
    private let failure = DeviceFailure.credential
    private let limit = 16 * 1024
    private struct Entry: Codable {
        let role: String
        let device: MacDevice
    }

    private func directory(create: Bool = false) throws -> FileHandle? {
        // Foundation can abbreviate /private/tmp in isolated homes.
        let path = parent.path.hasPrefix("/tmp/") ? "/private" + parent.path : parent.path
        let base = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if base < 0, !create, errno == ENOENT { return nil }
        guard base >= 0 else { throw failure }
        defer { close(base) }
        var root = stat(), volume = statfs()
        guard fstat(base, &root) == 0, root.st_uid == geteuid(), root.st_mode & 0o022 == 0,
              fstatfs(base, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw failure }
        if create, mkdirat(base, name, 0o700) != 0, errno != EEXIST { throw failure }
        let fd = openat(base, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, !create, errno == ENOENT { return nil }
        guard fd >= 0 else { throw failure }
        let folder = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == root.st_dev,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else { throw failure }
        if create {
            var url = parent.appendingPathComponent(name, isDirectory: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            do { try url.setResourceValues(values) } catch { throw failure }
        }
        return folder
    }

    private func isPrivate(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o7777 == 0o600 &&
            info.st_uid == geteuid() && info.st_nlink == 1
    }

    func saved(_ role: MacDevice.Role) throws -> MacDevice? {
        guard let folder = try directory() else { return nil }
        defer { try? folder.close() }
        let fd = openat(folder.fileDescriptor, role.rawValue, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw failure }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, isPrivate(info), info.st_size > 0, info.st_size <= limit,
              let data = try? file.read(upToCount: limit + 1), data.count == info.st_size,
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              entry.role == role.rawValue else { throw failure }
        return entry.device
    }

    func save(_ device: MacDevice, role: MacDevice.Role) throws {
        guard let data = try? PropertyListEncoder().encode(Entry(role: role.rawValue, device: device)),
              data.count <= limit, let folder = try directory(create: true) else { throw failure }
        defer { try? folder.close() }
        let dir = folder.fileDescriptor
        let tmp = UUID().uuidString
        let fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, isPrivate(info),
              data.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == data.count,
              fsync(fd) == 0, renameatx_np(dir, tmp, dir, role.rawValue, UInt32(RENAME_EXCL)) == 0 else {
            unlinkat(dir, tmp, 0)
            throw failure
        }
    }

    func forget(_ role: MacDevice.Role) throws {
        guard let folder = try directory() else { return }
        defer { try? folder.close() }
        var info = stat()
        if fstatat(folder.fileDescriptor, role.rawValue, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw failure
        }
        guard isPrivate(info), unlinkat(folder.fileDescriptor, role.rawValue, 0) == 0 else { throw failure }
    }
}
#endif
