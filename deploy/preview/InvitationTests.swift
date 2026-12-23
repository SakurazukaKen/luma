import Foundation
import Network

@main
struct InvitationTests {
    static func main() {
        do { try test() } catch { print("FAIL", error); exit(1) }
    }

    static func test() throws {
        if let expectedHost = CommandLine.arguments.dropFirst().first {
            guard MacDevice.previewHost == expectedHost else { throw DeviceFailure.forbidden }
            print("PASS 试用版只使用构建时指定的主机")
            return
        }
        guard MacDevice.previewHost == "127.0.0.1" else { throw DeviceFailure.forbidden }
        print("PASS 独立试用版默认只连接本机")

        var request = DeviceRequest()
        guard request.update(.waiting(.posix(.ENETDOWN))) == .wait,
              request.update(.ready) == .send,
              request.update(.waiting(.posix(.ENETDOWN))) == .wait,
              request.update(.ready) == .wait else { throw DeviceFailure.connection }
        print("PASS 首次等待后可配对，网络恢复不会重发一次性邀请")

        var denied = DeviceRequest()
        guard denied.update(.waiting(.posix(.ENETDOWN)), reason: .localNetworkDenied) == .wait,
              denied.update(.waiting(.posix(.ENETDOWN))) == .wait,
              case .fail(let failure) = denied.update(.failed(.posix(.ENETDOWN)), reason: .notAvailable),
              failure.localizedDescription.contains("系统设置"),
              failure.localizedDescription.contains("隐私与安全"),
              failure.localizedDescription.contains("本地网络"),
              failure.localizedDescription.contains("Luma Preview"),
              failure.localizedDescription.contains("重试") else { throw DeviceFailure.connection }
        print("PASS 等待授权时保留连接，确认未获授权后指明本地网络设置和重试办法")

        var expired = DeviceRequest()
        let deadline = expired.deadline
        guard expired.update(.waiting(.posix(.ENETDOWN)), reason: .localNetworkDenied) == .wait,
              expired.update(.ready, now: deadline) == .fail(.localNetworkDenied) else {
            throw DeviceFailure.connection
        }
        print("PASS 等待不会刷新总截止时间，超时后不发送配对请求")

        var allowed = DeviceRequest()
        guard allowed.update(.waiting(.posix(.ENETDOWN)), reason: .localNetworkDenied) == .wait,
              allowed.update(.preparing) == .wait,
              allowed.update(.failed(.posix(.ECONNREFUSED))) == .fail(.connection) else {
            throw DeviceFailure.connection
        }
        print("PASS 授权后连接被拒绝时不会误报本地网络权限")

        var stopped = DeviceRequest()
        guard stopped.update(.waiting(.posix(.ECONNREFUSED))) == .fail(.connection) else {
            throw DeviceFailure.connection
        }
        print("PASS 服务已停并明确拒绝连接时立即返回，离线操作不必等待授权超时")

        let fm = FileManager.default
        let directory = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(".luma-preview-pair")
        let pin = String(repeating: "a", count: 64)
        let code = "luma1.mac." + pin + ".synthetic"
        try JSONEncoder().encode(["fingerprint": pin, "code": code]).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let invitation = try PreviewInvitation.read(in: directory)
        guard invitation?.code == code else { throw DeviceFailure.code }
        print("PASS 私有一次性邀请按 Mac 凭据格式读取")
        func rejects(_ message: String) throws {
            do {
                _ = try PreviewInvitation.read(in: directory)
            } catch is DeviceFailure {
                print("PASS", message)
                return
            }
            print("FAIL", message)
            exit(1)
        }
        try JSONEncoder().encode(["fingerprint": String(repeating: "b", count: 64), "code": code]).write(to: file)
        try rejects("拒绝指纹与配对码不符的邀请")
        try JSONEncoder().encode(["fingerprint": pin, "code": code]).write(to: file)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try rejects("拒绝其他用户可读的邀请")
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try rejects("拒绝非私有的交接目录")
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let original = directory.appendingPathComponent("original")
        try fm.moveItem(at: file, to: original)
        try fm.createSymbolicLink(at: file, withDestinationURL: original)
        try rejects("拒绝符号链接")
        try invitation?.consume()
        guard fm.fileExists(atPath: file.path) else { exit(1) }
        try fm.removeItem(at: file)
        try fm.moveItem(at: original, to: file)
        try PreviewInvitation.read(in: directory)?.consume()
        guard try PreviewInvitation.read(in: directory) == nil else { exit(1) }
        print("PASS 配对后仅删除已读的原始邀请，缺少邀请时保留手动配对入口")
    }
}
