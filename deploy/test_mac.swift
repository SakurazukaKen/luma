import Foundation

@main
enum TestMac {
    static func main() {
        let port = UInt16(CommandLine.arguments[1])!
        let code = readLine()!
        do {
            let device = try MacDevice.pair(host: "127.0.0.1", port: port, code: code, name: "Mac 测试")
            let status = try device.call("status")
            print(status["role"] as! String, status["id"] as! String)
            fflush(stdout)
            _ = readLine()
            _ = try device.call("status")
            exit(1)
        } catch {
            print(error.localizedDescription)
        }
    }
}
