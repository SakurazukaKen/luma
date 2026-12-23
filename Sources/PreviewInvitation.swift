#if LUMA_PREVIEW
import Foundation

// Only the explicit pairing command may open this file. Pin the directory,
// reject links and verify the two supplied fingerprints before any request.
final class PreviewInvitation {
    private struct Entry: Decodable {
        let fingerprint: String
        let code: String
    }

    private static let name = ".luma-preview-pair"
    private let folder: FileHandle
    private let stamp: stat
    let code: String

    private init(_ folder: FileHandle, _ stamp: stat, _ code: String) {
        self.folder = folder
        self.stamp = stamp
        self.code = code
    }

    static func read(in directory: URL) throws -> PreviewInvitation? {
        // Foundation abbreviates the two system aliases even after resolution.
        let short = directory.path
        let path = short.hasPrefix("/tmp/") || short.hasPrefix("/var/folders/") ? "/private" + short : short
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard descriptor >= 0 else { throw DeviceFailure.credential }
        let folder = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var parent = stat(), item = stat()
        guard fstatat(descriptor, name, &item, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw DeviceFailure.credential
        }
        guard fstat(descriptor, &parent) == 0, parent.st_uid == geteuid(), parent.st_mode & 0o7777 == 0o700,
              item.st_mode & S_IFMT == S_IFREG else { throw DeviceFailure.credential }
        let fd = openat(descriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw DeviceFailure.credential }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var held = stat()
        guard fstat(fd, &held) == 0, held.st_dev == item.st_dev, held.st_ino == item.st_ino,
              held.st_uid == geteuid(), held.st_nlink == 1, held.st_mode & 0o7777 == 0o600,
              held.st_size > 0, held.st_size <= 4096 else { throw DeviceFailure.credential }
        guard let data = try? file.read(upToCount: 4097), data.count == held.st_size,
              let invite = try? JSONDecoder().decode(Entry.self, from: data) else { throw DeviceFailure.code }
        let parts = invite.code.components(separatedBy: ".")
        guard parts.count == 4, parts[0] == "luma1", parts[1] == "mac", !parts[3].isEmpty,
              invite.fingerprint.utf8.count == 64, invite.fingerprint.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }), parts[2] == invite.fingerprint else { throw DeviceFailure.identity }
        return PreviewInvitation(folder, held, invite.code)
    }

    func consume() throws {
        var current = stat()
        let fd = folder.fileDescriptor
        guard fstatat(fd, Self.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == stamp.st_dev, current.st_ino == stamp.st_ino,
              current.st_ctimespec.tv_sec == stamp.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == stamp.st_ctimespec.tv_nsec else { return }
        guard unlinkat(fd, Self.name, 0) == 0 else { throw DeviceFailure.credential }
    }
}
#endif
