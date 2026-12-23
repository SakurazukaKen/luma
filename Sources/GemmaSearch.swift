#if LUMA2
import Foundation

// One submission, including automatic refreshes. In particular, never
// disclose a previously encoded description when local settings change.
final class SubmittedGemma {
    private let lock = NSLock()
    private var textVector: (vector: SemanticVector, byNAS: Bool)?

    func resolve(_ query: SemanticQuery, remote: GemmaSearch?, local: () throws -> SemanticVector?) throws
        -> (vector: SemanticVector?, byNAS: Bool) {
        guard case .similar(let text) = query else { return (try local(), false) }
        return try lock.withLock {
            if let textVector { return (textVector.vector, textVector.byNAS) }
            do {
                guard let vector = try local() else { throw DeviceFailure.incompatible }
                textVector = (vector, false)
                return (vector, false)
            } catch {
                guard let remote else { throw error }
                let vector = try remote.encode(text)
                textVector = (vector, true)
                return (vector, true)
            }
        }
    }
}

// Only a paired device with the current library, policy and inventory may
// receive a query. The peer cannot receive a SemanticQuery, URL or Shot.
struct GemmaSearch {
    let state: LibraryCheckpoint
    let peer: () throws -> MacRatingDevice?
    let token: String
    let flag: StopFlag

    init?(state: LibraryCheckpoint?, peer: @escaping () throws -> MacRatingDevice?,
          root: String, access: AnalysisAccess, flag: StopFlag) {
        guard let state, state.root == root, state.complete, state.protected == true, state.revoked != true,
              let service = state.ratingService, access.shared == SharedRead(root: root, service: service),
              let token = access.token, access.exclusion(root) == nil else { return nil }
        self.state = state
        self.peer = peer
        self.token = token
        self.flag = flag
    }

    private func request(_ operation: String, _ fields: [String: Any] = [:]) throws -> [String: Any] {
        try flag.checkpoint()
        guard let device = try peer(), device.serviceID == state.ratingService else { throw DeviceFailure.connection }
        var payload: [String: Any] = ["profile": SemanticProfile.sharedID, "dimensions": SemanticProfile.shared.dimensions,
                                      "token": token, "inventory": state.cursor]
        payload.merge(fields) { existing, _ in existing }
        let response = try device.call(operation, payload)
        try flag.checkpoint()
        try SharedResultFailure.requireOK(response)
        guard response["profile"] as? String == SemanticProfile.sharedID, response["version"] == nil,
              response["dimensions"] as? Int == SemanticProfile.shared.dimensions, response["token"] as? String == token
        else { throw DeviceFailure.incompatible }
        return response
    }

    func encode(_ text: String) throws -> SemanticVector {
        guard !text.isEmpty, text.utf8.count <= 4096 else { throw fault("请输入较短的画面描述") }
        _ = try request("semantic.encoder")
        let reply = try request("semantic.encode", ["text": text])
        guard let value = reply["vector"] as? String, let bytes = Data(base64Encoded: value),
              SemanticProfile.shared.validUnitVector(bytes) else { throw DeviceFailure.incompatible }
        return SemanticVector(profile: .shared, bytes: bytes)
    }

    private struct Hit: Decodable {
        let revision, photo, frame: String
        let score: Float
    }

    func scores(_ vector: SemanticVector, in photos: [Shot], strict: [Int]) throws -> [String: Float] {
        guard vector.profile == .shared, vector.profile.validUnitVector(vector.bytes) else { throw DeviceFailure.incompatible }
        let encoded = vector.bytes.base64EncodedString()
        var result = [String: Float]()
        var selected = [String: Int]()
        func fetch() throws {
            let response = try request("semantic.search", ["vector": encoded, "revisions": Array(selected.keys)])
            guard let rows = response["hits"] as? [[String: Any]], rows.count <= selected.count,
                  let eligible = response["eligible"] as? Int, (0...selected.count).contains(eligible),
                  let coverage = response["coverage"] as? Int, (0...eligible).contains(coverage)
            else { throw DeviceFailure.incompatible }
            let hits = try JSONDecoder().decode([Hit].self, from: JSONSerialization.data(withJSONObject: rows))
            for hit in hits {
                guard let i = selected.removeValue(forKey: hit.revision),
                      photos[i].evidence?.digest == hit.photo, photos[i].frameVersion == hit.frame,
                      (-1.002...1.002).contains(hit.score) else { throw DeviceFailure.incompatible }
                result[hit.frame] = hit.score
            }
            selected.removeAll(keepingCapacity: true)
        }
        for i in strict {
            guard let revision = photos[i].sharedRevision else { continue }
            selected[String(revision)] = i
            if selected.count == 4096 { try fetch() }
        }
        if !selected.isEmpty { try fetch() }
        return result
    }
}
#endif
