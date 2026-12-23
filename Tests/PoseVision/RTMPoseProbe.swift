import Foundation
import ImageIO
import CryptoKit

// LUMA_TESTING build only. Use a new temp root and an allowlisted public
// photograph. No production database, pairing, UI, private photo or synthetic image.
@main struct RTMPoseProbe {
    static func main() throws {
        guard CommandLine.arguments.count == 3 else { throw fault("需要公开测试样片与空目录") }
        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let allowed = ["83981537a7baeafbeb9c8cb67b3484dc26433f574b3685d021fa537e277e4726",
                       "10f9f678c8389a4d05c0d8a2eb3463fe4b96344dea07beb87aaf128594c7654c",
                       "62b0d6b2896560f85f8a071e13b497bbd9f815f43c0fb434b926fc2ead43b487"]
        let jpg = try Data(contentsOf: source)
        guard allowed.contains(SHA256.hash(data: jpg).map { String(format: "%02x", $0) }.joined())
        else { throw fault("测试样片不在允许清单") }
        let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true).standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let target = root.appendingPathComponent("public.jpg")
        try jpg.write(to: target, options: .withoutOverwriting)
        let db = try Ratings(root.appendingPathComponent("ratings.sqlite"))
        let shot = assemble([["", target.lastPathComponent]], root: root.path)[0].identified(nil)
        let access = AnalysisAccess(folders: [])
        let start = Date()
        let photo = try SemanticIndex.temporaryPoseComparison(on: shot, in: root, access: access, authorized: { true })
        let choices = try photo.choices(in: db, on: shot)
        guard photo.frame.model == RTMPose.guidedModel, !choices.isEmpty,
              choices.contains(where: { $0.message.guide != nil }),
              !SemanticIndex.exists(in: root), try db.people(on: shot).isEmpty
        else { throw fault("未获得独立的三维姿势引导") }
        for (i, choice) in choices.enumerated() {
            let data = try JSONEncoder().encode(choice.message)
            var payload = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            payload.removeValue(forKey: "jpeg")
            try JSONSerialization.data(withJSONObject: payload).write(
                to: root.appendingPathComponent("projection-\(i).json"), options: .withoutOverwriting)
        }
        print("PASS", photo.frame.model, "choices", choices.count, "guided",
              choices.filter { $0.message.guide != nil }.count, "elapsed", Date().timeIntervalSince(start))
    }
}
