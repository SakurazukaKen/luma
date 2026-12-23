import Foundation
import ImageIO

#if !LUMA_TESTING || !LUMA2
#error("Run with Tests/PoseVision/check_photo_session.sh in an isolated temporary home")
#endif

@main struct PhotoSessionTest {
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        guard let home = env["CFFIXED_USER_HOME"], home == env["HOME"], home.hasPrefix("/private/tmp/"),
              let temp = env["TMPDIR"], temp.hasPrefix("/private/tmp/") else { exit(2) }
        let empty = Data(#"{"width":512,"height":512,"bodies":[]}"#.utf8)
        let detections = try RTMPose.decodeDetections(empty, width: 512, height: 512, guided: true)
        precondition(detections.isEmpty)
        precondition((try? RTMPose.decodeDetections(empty, width: 511, height: 512, guided: true)) == nil)
        precondition((try? RTMPose.decodeSurface(empty, width: 512, height: 512)) == nil)
        print("PASS · 识别与网格共用画面尺寸校验")

        let root = URL(fileURLWithPath: temp).appendingPathComponent("runtime")
        let bin = root.appendingPathComponent(".venv/bin"), model = root.appendingPathComponent("model")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: model.appendingPathComponent("mhr"), withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: bin.appendingPathComponent("python"))
        let launches = model.appendingPathComponent("launches"), response = model.appendingPathComponent("response")
        try Data().write(to: launches)
        try Data("focal".utf8).write(to: response)
        let image = CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 2048,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        let (people, session) = try RTMPose.beginPhoto(image, runtime: root, focal35: 85, stop: StopFlag())
        precondition(people.count == 3 && session.available)
        let guide = people.last!.guide!
        let result = try session.surface(guide: guide, stop: StopFlag())
        let points = Data(base64Encoded: result!["vertices"] as! String)!
        precondition(points.withUnsafeBytes { $0.loadUnaligned(as: Float.self) } == 0.2)
        precondition(!session.available && (try? session.surface(guide: guide, stop: StopFlag())) == nil)
        let log = try String(contentsOf: launches, encoding: .utf8)
        precondition(log.hasPrefix("photo ") && log.split(separator: "\n").count == 1)
        print("PASS · 单次选人与 85 mm 识别共用进程，不继续等待")

        func waitForCleanup() throws {
            let text = try String(contentsOf: launches, encoding: .utf8)
            let path = String(text.split(separator: "\n").last!.split(separator: " ", maxSplits: 1).last!)
            let end = Date().addingTimeInterval(2)
            while fm.fileExists(atPath: path) {
                guard Date() < end else { print("FAIL · 隔离子进程未及时清理"); exit(1) }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        try waitForCleanup()
        try Data("pair".utf8).write(to: response)
        let group = try RTMPose.beginPhoto(image, runtime: root, focal35: nil, stop: StopFlag())
        let both = group.detections.compactMap(\.guide)
        precondition(both.count == 2)
        let first = try group.session.surface(guide: both[0], stop: StopFlag(), selectable: both)
        precondition(first?["format"] as? String == "mhr-lod1-v1" && first?["more"] == nil)
        precondition(group.session.canSelect(both[1]) && !group.session.canSelect(both[0]))
        group.session.stop()
        try waitForCleanup()
        print("PASS · 成功选人后只等待另一人，关闭时立即清理等待进程")

        for mode in ["wrong-token", "no-token", "badFace", "failed"] {
            try Data("pair".utf8).write(to: response)
            let request = try RTMPose.beginPhoto(image, runtime: root, focal35: nil, stop: StopFlag())
            try Data(mode.utf8).write(to: response)
            let invalid = try? request.session.surface(guide: both[1], stop: StopFlag(), selectable: both)
            precondition(invalid == nil && !request.session.available)
            try waitForCleanup()
        }
        print("PASS · 多人中途响应缺少标识、串用响应、网格无效或进程失败均立即释放")

        try Data("pair".utf8).write(to: response)
        let unlisted = try RTMPose.beginPhoto(image, runtime: root, focal35: nil, stop: StopFlag())
        var wrong = both[0]
        wrong["leftWrist"] = both[1]["leftWrist"]
        let mismatch = try? unlisted.session.surface(guide: wrong, stop: StopFlag(), selectable: both)
        precondition(mismatch == nil && !unlisted.session.available, "与候选不符应拒绝并释放进程")
        try waitForCleanup()
        print("PASS · 错选混入另一人的腕部，拒绝并终止进程")

        try Data("ignores-stop".utf8).write(to: response)
        let waiting = try RTMPose.beginPhoto(image, runtime: root, focal35: nil, stop: StopFlag()).session
        precondition(waiting.available)
        let before = Date()
        waiting.stop()
        waiting.stop()
        precondition(!waiting.available && Date().timeIntervalSince(before) < 0.3)
        try waitForCleanup()
        print("PASS · 选人前可立即停止，子进程不响应普通退出信号也会清理")

        func cancel(_ operation: (StopFlag) throws -> Bool) throws {
            let flag = StopFlag(), started = model.appendingPathComponent("started")
            if fm.fileExists(atPath: started.path) { try fm.removeItem(at: started) }
            let deadline = Date().addingTimeInterval(3)
            DispatchQueue.global().async {
                while !fm.fileExists(atPath: started.path) && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                flag.stop()
            }
            let delivered = try? operation(flag)
            precondition(flag.value && Date() < deadline && delivered != true && fm.fileExists(atPath: started.path))
            try waitForCleanup()
        }
        try Data("slow-detect".utf8).write(to: response)
        try cancel { flag in
            _ = try RTMPose.beginPhoto(image, runtime: root, focal35: nil, stop: flag)
            return true
        }
        try Data("pair".utf8).write(to: response)
        let pair = try RTMPose.beginPhoto(image, runtime: root, focal35: nil, stop: StopFlag())
        precondition(pair.detections.count == 2)
        try Data("slow".utf8).write(to: response)
        try cancel { flag in
            try pair.session.surface(guide: pair.detections[0].guide!, stop: flag) != nil
        }
        precondition(!pair.session.available)
        print("PASS · 首次识别和首次解码期间均能取消，不交付结果并清理")

        try Data("oversize".utf8).write(to: response)
        precondition((try? RTMPose.beginPhoto(image, runtime: root, focal35: nil, stop: StopFlag())) == nil)
        try waitForCleanup()
        for problem in ["extra-line", "nonfinite", "failed", "unavailable"] {
            try Data(problem.utf8).write(to: response)
            let invalid = try RTMPose.beginPhoto(image, runtime: root, focal35: nil, stop: StopFlag())
            precondition((try? invalid.session.surface(guide: guide, stop: StopFlag())) == nil)
            precondition(!invalid.session.available)
            try waitForCleanup()
        }
        print("PASS · 拒绝超长识别、多个响应、无效网格和失败状态")

        try Data("single".utf8).write(to: response)
        func abandon() throws {
            let one = try RTMPose.beginPhoto(image, runtime: root, focal35: nil, stop: StopFlag())
            precondition(one.detections.count == 1 && one.session.available)
        }
        try abandon()
        try waitForCleanup()
        let old = try RTMPose.detect(image, runtime: root, guided: true)
        let legacy = try RTMPose.surface(image, runtime: root, guide: old[0].guide!, stop: StopFlag())
        precondition(legacy?["format"] as? String == "mhr-lod1-v1")
        print("PASS · 窗口放弃会话会自动清理，旧的两条单次调用仍可用")
    }
}
