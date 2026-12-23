#if LUMA2
import CryptoKit
import Foundation

// Each operation belongs to one lease. Only file I/O and hashing cross to
// this serial queue. Device calls and the Python process stay on the owner.
final class MacWorkerOriginal {
    enum Input {
        case verified(Data, String)
        case unmounted
        case waiting
        case blocked
        case changed
    }

    private static let io = DispatchQueue(label: "Luma2.idleWorker.original", qos: .utility)
    // Network volume consent can block open even with O_NONBLOCK. Share the
    // gate with the serial I/O queue, including across pause and re-enable.
    private static let opening = DispatchGroup()
    static var waitingForOpen: Bool { opening.wait(timeout: .now()) == .timedOut }
    private var openDeadline = DispatchTime.distantFuture
    private let root, path, digest: String
    let size: Int
    private let pressure: () -> String
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var cancelled = false
    private var started = false
    private var result = Input.blocked

    init?(_ job: MacWorkerSession.Packet, extensions: [String], pressure: @escaping () -> String) {
        guard let direct = job["direct"] as? MacWorkerSession.Packet,
              let path = direct["path"] as? String, Self.valid(path),
              let dot = path.lastIndex(of: "."), extensions.contains(path[path.index(after: dot)...].lowercased()),
              let number = direct["size"] as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(number), (1...(512 << 20)).contains(number.intValue),
              let frame = job["frame"] as? String, let digest = frame.components(separatedBy: ".").last,
              digest.utf8.count == 44, Data(base64Encoded: digest)?.count == 32 else { return nil }
        let settings = LibrarySettings()
        root = settings.browseByFolder ? settings.source : ""
        self.path = path
        self.digest = digest
        self.size = number.intValue
        self.pressure = pressure
    }

    private static func valid(_ path: String) -> Bool {
        !path.isEmpty && path.utf8.count < MAXPATHLEN && !path.contains("\\") && !path.contains(":") &&
            path.rangeOfCharacter(from: .controlCharacters) == nil && !isRecyclePath(path) &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && !$0.hasPrefix(".")
            }
    }

    // Recheck the selected folder and AI exclusions before using a prefetched
    // frame. A changed grant must not turn into a second read over TLS.
    var sourceChanged: Bool {
        !root.isEmpty && (prefs.string(forKey: "selectedPhoto")?.isEmpty == false ||
                         prefs.string(forKey: "root") != root)
    }

    var allowed: Bool {
        guard !root.isEmpty else { return true }
        guard !sourceChanged else { return false }
        let excluded = prefs.stringArray(forKey: "aiExcludedFolders") ?? []
        return AnalysisAccess(folders: Set(excluded)).exclusion(root + "/" + path) == nil
    }

    private var stopped: Bool { lock.withLock { cancelled } || !pressure().isEmpty }

    func cancel() { lock.withLock { cancelled = true } }

    func start() {
        guard !started else { return }
        started = true
        guard !root.isEmpty else {
            result = .unmounted
            ready.signal()
            return
        }
        openDeadline = .now() + 12
        #if LUMA_TESTING
        if prefs.object(forKey: "testShareOpen") != nil { openDeadline = .now() + .milliseconds(100) }
        #endif
        Self.io.async { [self] in
            result = autoreleasepool { read() }
            ready.signal()
        }
    }

    func take() -> Input {
        start()
        while ready.wait(timeout: .now() + .milliseconds(30)) != .success {
            if stopped { cancel(); return .blocked }
            if .now() >= openDeadline && Self.waitingForOpen { cancel(); return .waiting }
        }
        defer { result = .blocked } // don't hold earlier frames through the batch
        return stopped || !allowed ? .blocked : result
    }

    // Checking a path with statfs can trigger an automount. First inspect
    // only the kernel's existing mount table, without refreshing any volume.
    private func mountedShare() -> fsid_t? {
        guard root.hasPrefix("/"), Self.valid(String(root.dropFirst())) else { return nil }
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return nil }
        var volumes = Array(repeating: statfs(), count: Int(count) + 8)
        let bytes = Int32(volumes.count * MemoryLayout<statfs>.stride)
        let found = getfsstat(&volumes, bytes, MNT_NOWAIT)
        guard found > 0 else { return nil }
        for var volume in volumes.prefix(Int(found)) where volume.f_flags & UInt32(MNT_LOCAL) == 0 {
            let smb = withUnsafeBytes(of: &volume.f_fstypename) {
                $0.prefix { $0 != 0 }.elementsEqual("smbfs".utf8)
            }
            guard smb else { continue }
            let path = withUnsafeBytes(of: &volume.f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if !path.isEmpty && (root == path || root.hasPrefix(path + "/")) { return volume.f_fsid }
        }
        return nil
    }

    private func read() -> Input {
        guard !stopped, allowed else { return .blocked }
        #if LUMA_TESTING
        // Exercise the complete read and digest checks in an isolated local
        // fixture. Test binaries never consult or open an actual share.
        guard root == prefs.string(forKey: "testShare") else { return .unmounted }
        #else
        guard let share = mountedShare() else { return .unmounted }
        #endif
        Self.opening.enter()
        var opened = false
        defer { if !opened { Self.opening.leave() } }
        #if LUMA_TESTING
        (prefs.object(forKey: "testShareOpen") as? (String) -> Void)?(path)
        #endif
        let flags = O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK
        let folder = open(root, flags | O_DIRECTORY)
        guard folder >= 0 else { return openFailure() }
        defer { close(folder) }
        guard !stopped, allowed else { return .blocked }
        var volume = statfs(), directory = stat()
        guard fstatfs(folder, &volume) == 0, fstat(folder, &directory) == 0,
              !stopped, allowed else { return .blocked }
        #if LUMA_TESTING
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return .blocked }
        #else
        guard volume.f_fsid.val == share.val, volume.f_flags & UInt32(MNT_LOCAL) == 0 else { return .blocked }
        #endif
        let file = openat(folder, path, flags)
        guard file >= 0 else { return openFailure() }
        defer { close(file) }
        opened = true
        Self.opening.leave() // reading and hashing a large file have no open deadline
        guard !stopped, allowed else { return .blocked }
        func matches() -> Bool {
            var info = stat(), name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            return fstat(file, &info) == 0 && info.st_dev == directory.st_dev &&
                info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && info.st_size == size &&
                fcntl(file, F_GETPATH, &name) == 0 && String(cString: name) == root + "/" + path
        }
        guard matches() else { return .changed }
        var data = Data(count: size), hash = SHA256()
        let complete = data.withUnsafeMutableBytes { buffer -> Bool in
            var offset = 0
            while offset < size {
                guard !stopped, allowed else { return false }
                let n = Darwin.read(file, buffer.baseAddress! + offset, min(size - offset, 2 << 20))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + n)]))
                offset += n
            }
            return true
        }
        guard !stopped, allowed else { return .blocked }
        let actual = Data(hash.finalize()).base64EncodedString()
        guard complete, matches(), actual == digest else { return .changed }
        return .verified(data, actual)
    }

    private func openFailure() -> Input {
        switch errno {
        case ENOENT, ENXIO, ESTALE, ENOTCONN, EIO: return .unmounted
        default: return .blocked
        }
    }
}
#endif
