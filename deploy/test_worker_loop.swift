import Foundation

// Run the shipping loop with a fixed unit vector and synthetic power changes.
@main enum TestWorker {
    static func main() throws {
        let device = try MacDevice.pair(host: "127.0.0.1", port: UInt16(CommandLine.arguments[1])!,
                                        code: readLine()!, name: "Mac", role: .worker)
        if CommandLine.arguments.count == 3 {
            return try power(device, CommandLine.arguments[2])
        }
        var pauses = 0
        let worker = WorkerLoop(device: device, profile: "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1",
            extensions: nil, pressure: { pauses == 1 ? "battery" : "" }, sleep: { _ in pauses += 1 })
        do {
            try worker.run(.serve) {
                precondition(pauses == 2, "Warmup must wait for power and scheduling")
                return { _, _ in .vector(Data([0, 0, 128, 63]) + Data(count: 3068)) }
            }
            fatalError("The server ends each scenario with an incompatible reply")
        } catch DeviceFailure.incompatible {
            print("stopped")
        }
    }

    // The Web scenario supplies power changes using observed transfer progress.
    static func power(_ device: MacDevice, _ profile: String) throws {
        let pose = profile.hasPrefix("pose/")
        let worker = WorkerLoop(device: device, profile: profile, extensions: pose ? ["jpg", "jpeg", "png"] : nil,
            pressure: {
                print("pressure")
                fflush(stdout)
                return readLine()!
            }, sleep: { seconds in print("sleep", seconds) })
        try worker.run(.run) {
            return { _, _ in
                if pose {
                    return .pose(["width": 1024, "height": 1024,
                                  "digest": Data(count: 32).base64EncodedString(), "bodies": []])
                }
                return .vector(Data([0, 0, 128, 63]) + Data(count: 3068))
            }
        }
    }
}
