import Foundation

// Only the versions actually observed by this gesture leave the Mac. Its old
// values, paths and the session's undo stack never enter the request.
private struct SharedSetEdit: Encodable {
    let id: UUID
    let undoOf: UUID?
    let automatic: Bool?
    let at: Int64
    let offset: Int64?
    let moved: [String]
    let following: [String: UUID]?
    let base: [String: UUID]
    let after: PhotoSetRecords

    init(_ edit: PhotoSetOperation) {
        id = edit.id
        undoOf = edit.undoOf
        automatic = edit.automatic
        at = edit.at
        offset = edit.offset
        moved = edit.moved.sorted()
        following = edit.following
        base = edit.before.links?.mapValues(\.version) ??
            edit.before.members.mapValues(\.version).merging(edit.before.sets.mapValues(\.version)) { first, _ in first }
        after = edit.after
    }
}

private struct SharedSetPage: Decodable {
    struct Event: Decodable {
        let id: UUID
        let records: PhotoSetRecords
    }
    let events: [Event]
    let reset, complete: Bool
    let cursor: UUID?
    let status: String?
}

extension Ratings {
    func photoSetCursor(_ library: String) throws -> UUID? {
        try payloads(UUID.self, "SELECT json_quote(cursor) FROM photo_set_sync WHERE library=? AND cursor IS NOT NULL",
                     [library]).first
    }

    private func pendingSets(_ library: String) throws -> [PhotoSetOperation] {
        try payloads(PhotoSetOperation.self, """
            SELECT payload FROM photo_set_operation WHERE library=? AND pending=1 ORDER BY seq
            """, [library])
    }

    private func nextSetEdit(_ library: String, matching photos: Set<String>, purged: Set<String>,
                             deferred: Set<UUID>) throws -> SharedSetEdit? {
        var waiting = deferred
        for operation in try pendingSets(library) {
            let edit = SharedSetEdit(operation)
            let covers = edit.after.sets.values.compactMap { $0.value?.cover }
            guard !waiting.contains(edit.id), waiting.isDisjoint(with: edit.base.values),
                  edit.undoOf.map({ !waiting.contains($0) }) ?? true,
                  operation.requiredLinks?.allSatisfy({ !waiting.contains($0.key) && photos.contains($0.value) }) != false,
                  edit.after.members.allSatisfy({ photo, member in
                      photos.contains(photo) || (edit.automatic == true && member.value == nil && purged.contains(photo))
                  }), photos.isSuperset(of: covers),
                  edit.after.links?.allSatisfy({ key, revision in
                      photos.contains(key) && revision.value.map { photos.contains($0.source) } == true
                  }) != false, photos.isSuperset(of: edit.moved) else {
                waiting.insert(edit.id)
                continue
            }
            return edit
        }
        return nil
    }

    private func applySets(_ page: SharedSetPage, library: String, cursor: UUID?) throws {
        guard !page.events.isEmpty || page.reset && cursor != nil else { return }
        try peopleTransaction {
            guard try photoSetCursor(library) == cursor else { throw CancellationError() }
            func save<T: Encodable>(_ record: T, kind: String, key: String, confirmed: Bool) throws {
                let table = confirmed ? "photo_set_confirmed" : "photo_set_record"
                let json = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
                try peopleSQL("INSERT OR REPLACE INTO \(table) VALUES(?,?,?,?)", [library, kind, key, json])
            }
            func write(_ records: PhotoSetRecords, confirmed: Bool) throws {
                for (key, record) in records.links ?? [:] { try save(record, kind: "link", key: key, confirmed: confirmed) }
                for (key, record) in records.members { try save(record, kind: "member", key: key, confirmed: confirmed) }
                for (key, record) in records.sets { try save(record, kind: "set", key: key, confirmed: confirmed) }
            }
            if page.reset { try peopleSQL("DELETE FROM photo_set_confirmed WHERE library=?", [library]) }
            for event in page.events {
                try write(event.records, confirmed: true)
                try peopleSQL("UPDATE photo_set_operation SET pending=0 WHERE library=? AND id=?",
                              [library, event.id.uuidString])
            }
            // Rebuild the projection from accepted outcomes and still-offline
            // gestures. In particular a rejected undo must disappear in full.
            try peopleSQL("DELETE FROM photo_set_record WHERE library=?", [library])
            try peopleSQL("INSERT INTO photo_set_record SELECT * FROM photo_set_confirmed WHERE library=?", [library])
            for edit in try pendingSets(library) { try write(edit.after, confirmed: false) }
            try peopleSQL("""
                INSERT INTO photo_set_sync VALUES(?,?,1) ON CONFLICT(library)
                DO UPDATE SET cursor=excluded.cursor, revision=revision+1
                """, [library, page.cursor?.uuidString])
        }
    }

    func exchangeSets(_ device: LibraryDevice, snapshot: SharedSnapshot, photos: Set<String>,
                      policy: ProtectionPage, flag: StopFlag, validate: () throws -> Void) throws {
        guard snapshot.state.complete, snapshot.state.ratingService == device.serviceID,
              let id = owner({ identities.ratingLibrary }) else { return }
        let library = Self.sharedSetLibrary(service: device.serviceID, id: id)
        let purged = policy.purgedPhotos
        var pull = true, waiting = Set<UUID>()
        while !flag.value {
            try validate()
            let (cursor, edit) = try owner { () -> (UUID?, SharedSetEdit?) in
                guard try identities.ratingService() == device.serviceID, identities.ratingLibrary == id else {
                    throw DeviceFailure.identity
                }
                let edit = try pull ? nil : nextSetEdit(library, matching: photos, purged: purged, deferred: waiting)
                return try (photoSetCursor(library), edit)
            }
            if !pull && edit == nil { return }
            var request: [String: Any] = ["library": id.uuidString.lowercased(), "inventory": snapshot.state.cursor,
                                          "protection": policy.stamp, "sentAt": RatingChange.now]
            request["cursor"] = cursor?.uuidString
            if let edit {
                request["edit"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(edit))
            }
            let reply = try device.call("sets.sync", request)
            try flag.checkpoint()
            try validate()
            if reply["state"] as? String == "changed" { throw RatingExchangeInterrupted.protection }
            guard reply["library"] as? String == id.uuidString.lowercased() else { throw DeviceFailure.identity }
            let page = try JSONDecoder().decode(SharedSetPage.self, from: JSONSerialization.data(withJSONObject: reply))
            if let edit {
                guard ["accepted", "stale", "missing", "unavailable"].contains(page.status) else {
                    throw fault("套图调整待核对")
                }
                if page.status == "missing" || page.status == "unavailable" { waiting.insert(edit.id) }
            }
            try owner { try applySets(page, library: library, cursor: cursor) }
            pull = !page.complete
        }
    }

    static func sharedSetLibrary(service: String, id: UUID) -> String {
        "shared:" + service + ":" + id.uuidString
    }
}

extension Browser {
    func syncPhotoSets(_ device: LibraryDevice, snapshot: SharedSnapshot, photos: Set<String>,
                       flag: StopFlag, validate: () throws -> Void = {}) throws {
        guard let saved = try SharedLibrary(db.url).protection(), !saved.pending, let page = saved.page,
              saved.service == device.serviceID, saved.root == snapshot.state.root else { return }
        let correctionCount = db.owner { db.identities.corrections.events.count }
        let library = db.owner { photoSetLibraryID }
        let prior = try db.owner { try db.photoSetCursor(library) }
        defer {
            db.owner {
                guard !flag.value, (try? db.photoSetCursor(library)) != prior else { return }
                needsDisplay = true
                let session = (workspace?.tool ?? setPicker?.covers.tool) as? PhotoSetSession
                try? session?.refreshSharedSets(library)
            }
        }
        do {
            try db.exchangeSets(device, snapshot: snapshot, photos: photos, policy: page, flag: flag) {
                try validate()
                try db.owner {
                    guard root == snapshot.state.root, db.identities.corrections.events.count == correctionCount
                    else { throw CancellationError() }
                    #if LUMA2
                    if holds.holds(.manual) { throw CancellationError() }
                    #endif
                }
            }
        } catch DeviceFailure.forbidden {
            // Older libraries don't yet advertise this Mac-only operation.
        }
    }
}
