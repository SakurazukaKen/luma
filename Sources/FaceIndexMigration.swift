import Foundation
import SQLite3

// Also used by the standalone upgrade tool. It opens no other database and
// never needs an original, a Python environment or a device credential.
enum FaceIndexMigration {
    static let version = "SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2"

    private static var failure: NSError {
        NSError(domain: "Luma", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "人脸索引升级失败，已停止使用。请关闭旧版后重试。"])
    }

    static func scalar(_ db: OpaquePointer, _ sql: String) throws -> Int64 {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw failure }
        return sqlite3_column_int64(statement, 0)
    }

    @discardableResult
    static func upgrade(_ db: OpaquePointer, counting: Bool = false) throws -> (before: Int64, after: Int64) {
        func execute(_ sql: String) throws {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
        }
        func count() throws -> Int64 {
            counting ? try scalar(db, "SELECT count(*) FROM face_frame") : 0
        }
        // SemanticIndex is also opened for individual previews. The guards
        // and purge commit together, so subsequent opens need no frame scan.
        if !counting, try scalar(db, """
            SELECT count(*) FROM sqlite_master WHERE type='trigger' AND tbl_name='face_frame'
                AND name IN ('face_v2_insert','face_v2_update') AND instr(sql, quote('\(version)'))>0
            """) == 2 { return (0, 0) }
        try execute("BEGIN IMMEDIATE")
        do {
            let before = try count()
            // Payloads were UTF-8 JSON stored as BLOBs. Explicit TEXT avoids
            // relying on the SQLite version's implicit JSON/BLOB conversion.
            try execute("""
                DELETE FROM face_frame WHERE
                    CASE WHEN json_valid(CAST(payload AS TEXT))
                         THEN json_extract(CAST(payload AS TEXT), '$.model') END IS NOT '\(version)';
                """)
            // Replace stale guards in the same transaction as the purge.
            // A running older client cannot REPLACE a newer model's row.
            for event in ["INSERT", "UPDATE"] {
                try execute("""
                    DROP TRIGGER IF EXISTS face_v2_\(event.lowercased());
                    CREATE TRIGGER face_v2_\(event.lowercased())
                    BEFORE \(event) ON face_frame
                    WHEN json_extract(CAST(NEW.payload AS TEXT), '$.model') IS NOT '\(version)'
                    BEGIN SELECT RAISE(ABORT,'Incompatible face model'); END;
                    """)
            }
            let after = try count()
            try execute("COMMIT")
            return (before, after)
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
