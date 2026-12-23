import Darwin

// Only inspect the open directory on stdin. Never print the mount source
// (which can include a login) or enumerate the machine's other mounts.
func string<T>(_ field: inout T) -> String {
    withUnsafeBytes(of: &field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

let args = CommandLine.arguments
var volume = statfs()
guard args.count == 3, fstatfs(STDIN_FILENO, &volume) == 0,
      volume.f_owner == geteuid(), volume.f_flags & UInt32(MNT_RDONLY) == 0,
      string(&volume.f_fstypename) == "smbfs",
      string(&volume.f_mntonname) == args[1] else { exit(1) }
let source = string(&volume.f_mntfromname)
guard source.hasPrefix("//"),
      source.dropFirst(2).split(separator: "@").last?.lowercased() == args[2].lowercased()
else { exit(1) }
