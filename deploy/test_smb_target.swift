import Foundation

// Validate the inherited directory descriptor independently in each Swift process.
func mountedTarget(_ args: [String], drill: String) throws -> URL {
    let invalid = fault("SMB 测试目录或标记无效")
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    var held = stat(), current = stat(), volume = statfs()
    guard let option = args.firstIndex(of: "--mounted-smb"), args.count == option + 3,
          let fd = Int32(args[option + 1]), fd > 2,
          fcntl(fd, F_GETPATH, &path) == 0, fstat(fd, &held) == 0,
          held.st_uid == geteuid(), fstatfs(fd, &volume) == 0,
          withUnsafeBytes(of: &volume.f_fstypename, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == "smbfs"
    else { throw invalid }
    let target = dir(String(cString: path))
    guard target.path.hasPrefix("/Volumes/"), target.lastPathComponent == drill,
          target.deletingLastPathComponent().lastPathComponent.range(
            of: #"^\.luma-smb-[0-9a-f]{32}$"#, options: .regularExpression) != nil,
          target.resolvingSymlinksInPath().path == target.path,
          lstat(target.path, &current) == 0, current.st_dev == held.st_dev, current.st_ino == held.st_ino
    else { throw invalid }
    let marker = target.deletingLastPathComponent().appendingPathComponent(".luma-owner")
    let input = open(marker.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard input >= 0 else { throw invalid }
    defer { close(input) }
    var info = stat()
    guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == 33,
          info.st_uid == geteuid(), info.st_nlink == 1, info.st_dev == held.st_dev,
          try FileHandle(fileDescriptor: input).read(upToCount: 34) == Data((args[option + 2] + "\n").utf8)
    else { throw invalid }
    return target
}
