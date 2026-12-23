import Foundation

extension CosEntry {
    // Keep the explicitly shared fields identical for send and receive.
    // In particular, authorization for local use never uploads an image.
    private var shared: CosEntry {
        CosEntry(id: id.precomposedStringWithCanonicalMapping, type: type, name: name,
                 links: links?.map { $0.precomposedStringWithCanonicalMapping }, style: style,
                 aliases: aliases, traits: traits, alternatives: alternatives)
    }

    func shareable() throws -> CosEntry {
        let fields = [id, name] + (links ?? []) + (aliases ?? []) + (traits ?? []) + (alternatives ?? [])
        guard id.unicodeScalars.count <= 128,
              fields.allSatisfy({ $0.unicodeScalars.count <= 256 &&
                  $0.range(of: #"(?:^|\s|[~:：])\/|(?:^|\s)\.{1,2}\/|\\"#, options: .regularExpression) == nil }) else {
            throw fault("角色资料含路径或文字过长，未同步。请核对编号和文字字段。")
        }
        return shared
    }
}

private struct CosPage: Decodable {
    let cursor: Int64?
    let entries: [CosEntry]
}

extension CosLibrary {
    // Check the whole snapshot for ID collisions before linking any people.
    // Append on the editor queue, preserving local references and concurrent adds.
    private func merge(_ remote: [String: CosEntry]) throws -> [CosEntry] {
        let local = try entries().map { try $0.shareable() }
        for entry in local {
            if let known = remote[entry.id], known != entry {
                throw fault("角色资料编号冲突（\(entry.id)），已保留双方原记录")
            }
        }
        let ids = Set(local.map(\.id))
        let additions = remote.values.filter { !ids.contains($0.id) }
        if !additions.isEmpty { try append(additions) }
        // A batch may only reference IDs published in this or an earlier batch.
        let missing = local.filter { remote[$0.id] == nil }
        return CosEntry.Kind.allCases.flatMap { type in missing.filter { $0.type == type } }
    }

    func exchange(_ device: LibraryDevice, flag: StopFlag) throws -> [CosEntry] {
        var remote = [String: CosEntry]()
        var cursor: Int64 = 0
        repeat {
            if flag.value { return [] }
            let result = try device.call("cos.sync", ["cursor": cursor])
            let page = try JSONDecoder().decode(CosPage.self, from: JSONSerialization.data(withJSONObject: result))
            for entry in page.entries { remote[entry.id] = try entry.shareable() }
            guard let next = page.cursor else { break }
            cursor = next
        } while true

        let pending = try Thread.isMainThread ? merge(remote) : DispatchQueue.main.sync { try merge(remote) }
        for offset in stride(from: 0, to: pending.count, by: 64) {
            if flag.value { return [] }
            let batch = pending[offset..<min(pending.count, offset + 64)]
            let data = try JSONEncoder().encode(Array(batch))
            let result = try device.call("cos.sync", ["entries": JSONSerialization.jsonObject(with: data)])
            guard result["accepted"] as? Bool == true else {
                throw fault("共享角色资料编号冲突或格式错误，已保留本机记录")
            }
        }
        return Array(remote.values) + pending
    }
}
