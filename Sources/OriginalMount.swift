#if LUMA2
import Foundation

enum OriginalMount: Equatable {
    case local
    case smb(host: String, root: String, endpoint: String? = nil)

    // Finder can mount a Bonjour service while the paired device declares an
    // IP address. Use the kernel's active primary connection for this mount,
    // never a fresh DNS lookup, a display name or another share's connection.
    static func primaryAddress(_ data: Data, mount: String) -> String? {
        guard let report = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]],
              let channels = report[mount]?["multi_channel_status"] as? [String: [String: Any]]
        else { return nil }
        let main = channels.values.filter { ($0["flags"] as? [String])?.contains("main") == true }
        guard main.count == 1, let channel = main.first, channel["state"] as? String == "session active",
              channel["port"] as? String == "445", let ip = channel["server_inet"] as? String else { return nil }
        var address = in_addr(), address6 = in6_addr()
        guard inet_pton(AF_INET, ip, &address) == 1 || inet_pton(AF_INET6, ip, &address6) == 1 else { return nil }
        return ip.lowercased()
    }

    private static func primaryAddress(mount: String) -> String? {
        let task = Process(), output = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/smbutil")
        task.arguments = ["multichannel", "-m", mount, "-x", "-f", "json"]
        task.standardInput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.standardOutput = output
        do { try task.run() } catch { return nil }
        let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
        let seconds = NASWorkload.shared.transferring ? 8 : 3
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(seconds), execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        return primaryAddress(data, mount: mount)
    }

    // Never infer a server or share from the Finder display name. macOS can
    // reuse that name or append a numeric suffix on every reconnect.
    static func read(_ path: String) -> Self? {
        let fd = open(BrowseDirectory.pinnedPath(path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0 else { return nil }
        if volume.f_flags & UInt32(MNT_LOCAL) != 0 { return .local }
        func string<T>(_ value: inout T) -> String {
            withUnsafeBytes(of: &value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        guard string(&volume.f_fstypename) == "smbfs" else { return nil }
        let mount = string(&volume.f_mntonname)
        let source = string(&volume.f_mntfromname)
        guard !mount.isEmpty, path == mount || path.hasPrefix(mount + "/"), source.hasPrefix("//"),
              let url = URLComponents(string: "smb:" + source), let host = url.host,
              url.query == nil, url.fragment == nil, (url.port ?? 445) == 445 else { return nil }
        let share = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !share.isEmpty else { return nil }
        let name = host.lowercased()
        var endpoint: String?
        if name.hasSuffix("._smb._tcp.local") || name.hasSuffix("._smb._tcp.local.") {
            endpoint = primaryAddress(mount: mount)
            var current = statfs()
            guard statfs(mount, &current) == 0, current.f_fsid.val == volume.f_fsid.val else { return nil }
        }
        return .smb(host: name, root: share + path.dropFirst(mount.count), endpoint: endpoint)
    }

    static func key(_ service: String, path: String) -> String {
        "pairedSMB." + hashName(service + "\0" + path)
    }

    static func verified(_ device: MacRatingDevice, path: String) throws -> Self? {
        guard let host = device.smbHost, !host.isEmpty,
              let root = try device.call("status", ["originals": true])["smbRoot"] as? String,
              root.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." })
        else { return nil }
        return .smb(host: host.lowercased(), root: root)
    }

    var identifier: String {
        switch self {
        case .local: return "local"
        case let .smb(host, root, _): return hashName(host + "\0" + root)
        }
    }

    func matchesPin(_ pin: String) -> Bool {
        if identifier == pin { return true }
        guard case let .smb(_, root, endpoint?) = self else { return false }
        return Self.smb(host: endpoint, root: root).identifier == pin
    }

    static func matches(_ mount: Self?, service: String?, path: String) -> Bool {
        guard let mount else { return false }
        guard let service else { return mount == .local && !path.hasPrefix("/Volumes/") }
        if let pinned = prefs.string(forKey: key(service, path: path)) { return mount.matchesPin(pinned) }
        return mount == .local && !path.hasPrefix("/Volumes/")
    }
}
#endif
