#if LUMA2
import Foundation

enum OriginalMount: Equatable {
    case local
    case smb(host: String, root: String)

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
        return .smb(host: host.lowercased(), root: share + path.dropFirst(mount.count))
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
        case let .smb(host, root): return hashName(host + "\0" + root)
        }
    }

    static func matches(_ mount: Self?, service: String?, path: String) -> Bool {
        guard let mount else { return false }
        guard let service else { return mount == .local && !path.hasPrefix("/Volumes/") }
        if let pinned = prefs.string(forKey: key(service, path: path)) { return pinned == mount.identifier }
        return mount == .local && !path.hasPrefix("/Volumes/")
    }
}
#endif
