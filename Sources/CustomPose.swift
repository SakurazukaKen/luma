import Foundation
import simd

// A custom pose is an immutable manual work. Store only the normalized
// mannequin, never a photo identity, path, preview or measured body size.
struct CustomPose: Codable, Equatable {
    struct Evidence: Codable, Equatable {
        let visibility: String?
        let depth: String?
        let confidence: Double?
    }

    struct Snapshot: Codable, Equatable {
        let initial, body: [String: [Double]]
        let sources: [String: String]
        let evidence: [String: Evidence]
        let manual: [String]
        let mirrored: Bool
    }

    var id = UUID()
    let name: String
    let snapshot: Snapshot

    private func validGeometry(_ points: [String: [Double]]) -> Bool {
        let vectors = points.mapValues { SIMD3<Double>($0) }
        func bone(_ a: String, _ b: String, _ length: Double) -> Bool {
            abs(simd_distance(vectors[a]!, vectors[b]!) - length) < 1e-6
        }
        let neck = vectors["centerShoulder"]!
        let forward = simd_cross(vectors["leftShoulder"]! - vectors["rightShoulder"]!, neck)
        guard bone("root", "centerShoulder", 0.52), bone("centerShoulder", "centerHead", 0.195),
              bone("leftShoulder", "rightShoulder", 0.36), bone("leftHip", "rightHip", 0.21),
              simd_length(forward) > 1e-6,
              simd_length(simd_cross(forward, vectors["centerHead"]! - neck)) > 1e-6 else { return false }
        for side in ["left", "right"] {
            guard bone("centerShoulder", side+"Shoulder", 0.18), bone("root", side+"Hip", 0.105),
                  bone(side+"Shoulder", side+"Elbow", 0.30), bone(side+"Elbow", side+"Wrist", 0.26),
                  bone(side+"Hip", side+"Knee", 0.425), bone(side+"Knee", side+"Ankle", 0.42)
            else { return false }
        }
        return true
    }

    func encoded() throws -> String {
        let joints = Set(["root", "centerShoulder", "centerHead"] + ["left", "right"].flatMap { side in
            ["Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"].map { side + $0 }
        })
        let points = [snapshot.initial, snapshot.body]
        guard PhotoCollection.validText(name, limit: 60),
              Set(snapshot.sources.keys) == joints, Set(snapshot.manual).isSubset(of: joints),
              snapshot.manual.count <= joints.count,
              Set(snapshot.sources.values).isSubset(of: ["original", "inferred", "demo"]),
              Set(snapshot.evidence.keys).isSubset(of: joints),
              snapshot.evidence.values.allSatisfy({
                  ["visible", "missing", "occluded", "unknown"].contains($0.visibility ?? "unknown") &&
                  ["reliable", "uncertain", "unknown"].contains($0.depth ?? "unknown") &&
                  (0...1).contains($0.confidence ?? 0)
              }),
              points.allSatisfy({ pose in
                  Set(pose.keys) == joints && pose["root"] == [0,0,0] &&
                  pose.values.allSatisfy { $0.count == 3 && $0.allSatisfy { abs($0) <= 2 } } && validGeometry(pose)
              }) else { throw fault("自定义姿势无效") }
        return String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}

private struct PosePage: VersionPage {
    struct Row: Decodable {
        let seq: Int
        let item: CustomPose
    }
    let rows: [Row]
    let reset, complete: Bool
}

extension Ratings {
    func preparePoses() throws {
        try payloads(CustomPose.self, """
            CREATE TABLE IF NOT EXISTS custom_pose(
                id TEXT PRIMARY KEY, service TEXT, remote INTEGER, payload TEXT NOT NULL)
            """)
        try payloads(CustomPose.self, """
            CREATE TABLE IF NOT EXISTS pose_service(id INTEGER PRIMARY KEY, service TEXT NOT NULL)
            """)
    }

    func savePose(_ item: CustomPose) throws {
        try payloads(CustomPose.self, """
            INSERT INTO custom_pose(id,service,payload)
            VALUES(?, (SELECT service FROM pose_service WHERE id=1), ?) ON CONFLICT(id) DO NOTHING
            """, [item.id.uuidString, try item.encoded()])
        guard try payloads(CustomPose.self, "SELECT payload FROM custom_pose WHERE id=?",
                           [item.id.uuidString]).first == item else {
            throw fault("无法覆盖已有自定义姿势")
        }
    }

    func customPoses() throws -> [CustomPose] {
        try payloads(CustomPose.self, """
            SELECT payload FROM custom_pose ORDER BY remote IS NULL DESC,remote DESC,rowid DESC
            """)
    }

    func exchangePoses(_ device: LibraryDevice, flag: StopFlag = StopFlag()) throws {
        let service = device.serviceID
        let cursor = try owner {
            try payloads(CustomPose.self, "INSERT OR REPLACE INTO pose_service VALUES(1,?)", [service])
            try payloads(CustomPose.self, "UPDATE custom_pose SET service=? WHERE service IS NULL", [service])
            return try payloads(CustomPose.self, """
                SELECT payload FROM custom_pose WHERE service=? AND remote>0 ORDER BY remote DESC LIMIT 1
                """, [service]).first?.id.uuidString
        }
        try exchangeVersions(device, operation: "poses.sync", flag: flag, cursor: cursor, pending: {
            return try payloads(CustomPose.self, """
                    SELECT payload FROM custom_pose WHERE service=? AND remote IS NULL ORDER BY rowid LIMIT 32
                    """, [service])
        }, apply: { (page: PosePage) in
            if page.reset {
                // A restored server's sequence numbers may have changed.
                try payloads(CustomPose.self, "UPDATE custom_pose SET remote=NULL WHERE service=? AND remote IS NOT NULL", [service])
            }
            for row in page.rows {
                try payloads(CustomPose.self, """
                    INSERT INTO custom_pose(id,service,remote,payload) VALUES(?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET remote=excluded.remote
                    """, [row.item.id.uuidString, service, String(row.seq), try row.item.encoded()])
            }
            return page.rows.last?.item.id.uuidString
        })
    }
}
