import Foundation

#if !LUMA_TESTING || !LUMA2 || LUMA_PACKAGED_WORKER
#error("Run only in the isolated Luma 2 GUI test build")
#endif

let fm = FileManager.default
let env = ProcessInfo.processInfo.environment
guard let home = env["CFFIXED_USER_HOME"], env["HOME"] == home, home.hasPrefix("/private/tmp/"),
      env["TMPDIR"]?.hasPrefix("/private/tmp/") == true else { exit(2) }
let parent = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("Library/Application Support", isDirectory: true)
try fm.createDirectory(at: parent, withIntermediateDirectories: true)
let folder = parent.appendingPathComponent("Luma2-Devices", isDirectory: true)
func expect(_ condition: Bool, _ message: String) {
    guard condition else { print("FAIL · " + message); exit(1) }
}

func fixture(_ name: String) throws -> MacDevice {
    let json: [String: Any] = ["host": "example.invalid", "port": 7443, "pin": String(repeating: "0", count: 64),
                               "token": "fixture-" + name, "name": name]
    return try JSONDecoder().decode(MacDevice.self, from: JSONSerialization.data(withJSONObject: json))
}

let mac = try fixture("gallery")
let worker = try fixture("worker")
let store = LocalPairings(parent: parent)
expect(try store.saved(.mac) == nil && store.saved(.worker) == nil, "首次使用时两个角色均未配对")
try store.forget(.mac)
expect(!fm.fileExists(atPath: folder.path), "未配对时读取和忘记均不创建目录")
try store.save(mac, role: .mac)
try store.save(worker, role: .worker)
let nextBuild = LocalPairings(parent: parent)
expect(try nextBuild.saved(.mac) == mac && nextBuild.saved(.worker) == worker, "新版本按角色找回原配对")
try nextBuild.forget(.mac)
expect(try store.saved(.mac) == nil && store.saved(.worker) == worker, "忘记图库设备保留节点")
try store.forget(.worker)
print("PASS · 首次不落盘、换包可用、图库和节点独立")

func rejected(_ message: String, _ operation: () throws -> Void) throws {
    do { try operation(); expect(false, message) }
    catch DeviceFailure.credential { }
}
func mode(_ url: URL) throws -> Int {
    try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int ?? -1
}
let record = folder.appendingPathComponent("mac")
try store.save(mac, role: .mac)
expect(try mode(folder) == 0o700 && mode(record) == 0o600, "目录和文件只允许本用户访问")
try rejected("已配对时禁止覆盖") { try store.save(worker, role: .mac) }
expect(try store.saved(.mac) == mac && fm.contentsOfDirectory(atPath: folder.path).count == 1, "失败不留临时文件")
func refuseRecord(_ why: String) throws {
    try rejected(why + "不读取") { _ = try store.saved(.mac) }
    try rejected(why + "不删除") { try store.forget(.mac) }
    try rejected(why + "不覆盖") { try store.save(worker, role: .mac) }
}
for (url, openMode, privateMode) in [(folder, 0o755, 0o700), (record, 0o640, 0o600)] {
    try fm.setAttributes([.posixPermissions: openMode], ofItemAtPath: url.path)
    try refuseRecord("权限过宽时")
    try fm.setAttributes([.posixPermissions: privateMode], ofItemAtPath: url.path)
}
let link = parent.appendingPathComponent("linked")
try fm.linkItem(at: record, to: link)
try refuseRecord("多链接文件")
try fm.removeItem(at: link)
for url in [record, folder] {
    try fm.moveItem(at: url, to: link)
    try fm.createSymbolicLink(at: url, withDestinationURL: link)
    try refuseRecord("符号链接")
    try fm.removeItem(at: url)
    try fm.moveItem(at: link, to: url)
}
expect(try store.saved(.mac) == mac, "安全检查不会破坏原配对")
print("PASS · 私有权限、禁止覆盖、拒绝异常权限与链接")

// In /private/tmp the parent exclusion can mask the explicit backup flag.
let tag = "com.apple.metadata:com_apple_backup_excludeItem"
var bytes = [UInt8](repeating: 0, count: 256)
let count = getxattr(folder.path, tag, &bytes, bytes.count, 0, XATTR_NOFOLLOW)
expect(count > 0, "设备目录单独排除系统备份")
expect(try PropertyListSerialization.propertyList(from: Data(bytes.prefix(count)), format: nil) as? String == "com.apple.backupd", "使用系统备份排除标记")
let other = folder.appendingPathComponent("worker")
try fm.moveItem(at: record, to: other)
try rejected("交换文件不能借用另一角色授权") { _ = try store.saved(.worker) }
try store.forget(.worker)
try store.save(mac, role: .mac)
try Data("malformed".utf8).write(to: record)
try rejected("损坏的记录不外泄解析细节") { _ = try store.saved(.mac) }
try store.forget(.mac)
print("PASS · 排除系统备份、拒绝混用和损坏的记录")
