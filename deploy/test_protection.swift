import AppKit

func testProtection(_ args: [String]) throws {
    let base = dir(args[1]), root = args[2], credential = base.appendingPathComponent("client")
    if args[3] == "protect-fixture" {
        let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let url = file(root + "/私密2/a.jpg")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(dest))
        try Data(contentsOf: url).write(to: file(root + "/私密/day/a.jpg"))
        return
    }
    let db = try Ratings(base.appendingPathComponent("offline.sqlite"))
    let library = try SharedLibrary(db.url)
    let device: MacDevice
    if args[3] == "protect-start" {
        device = try MacDevice.pair(host: "127.0.0.1", port: UInt16(args[4])!, code: readLine()!, name: "Swift")
        try JSONEncoder().encode(device).write(to: credential)
    } else {
        device = try JSONDecoder().decode(MacDevice.self, from: Data(contentsOf: credential))
    }
    let previous = try library.snapshot(root: root)
    let priorPolicy = try library.protection()?.access(local: [], device: device) ?? AnalysisAccess(folders: [])
    if args[3] == "protect-exclude" || args[3] == "protect-revoked" {
        let old = args[3] == "protect-exclude" ? previous!.photos.first { $0.folder.hasSuffix("day") }! :
            assemble([["私密2", "a.jpg"]], root: root)[0].identified(nil)
        precondition((try? priorPolicy.input(old)) == nil, "Shared input must check live permissions before the first poll")
        precondition((try? priorPolicy.reference(file(old.path(old.main)))) == nil)
    }
    if args[3] == "protect-restore" {
        let bin = base.appendingPathComponent("Recycle")
        try BinEntry.history(in: bin).first!.restore(in: bin)
    }
    if args[3] == "protect-delete" {
        let shot = previous!.photos.first { $0.folder.hasSuffix("私密2") }!
        let entry = try BinEntry.deletion([shot], expected: [:])
        try entry.store(in: base.appendingPathComponent("Recycle"))
    }
    do {
        while !(try library.receive(device, root: root)).complete {}
        precondition(args[3] != "protect-revoked")
    } catch {
        guard args[3] == "protect-revoked", error.localizedDescription.contains("撤销") else { throw error }
        let policy = try library.protection()?.access(local: [], device: device) ?? AnalysisAccess(folders: [])
        precondition(policy.exclusion(root) != nil)
        return
    }
    if args[3] == "protect-restore" { return }
    let snapshot = try library.snapshot(root: root)!
    try db.index([], receipts: [:])
    let first = snapshot.photos.first { $0.folder.hasSuffix("day") }!
    let other = file(root + "/私密2/a.jpg")
    let policy = try library.protection()?.access(local: [], device: device) ?? AnalysisAccess(folders: [])
    if args[3] == "protect-start" {
        try db.set(first, 4)
        try db.mark(first, "album:保留", true)
        _ = try db.savePerson(Occurrence(frame: first.annotationVersion!, box: [0.2,0.2,0.6,0.6], role: .primary), on: first)
        try SemanticService(directory: base).configure(SemanticSettings(runtime: base))
        if let runtime = ProcessInfo.processInfo.environment["SEMANTIC_RUNTIME"] {
            let encoder = SemanticEncoder(runtime: dir(runtime), resources: dir(fm.currentDirectoryPath).deletingLastPathComponent())
            let index = try SemanticIndex(directory: base)
            try index.analyze(first, access: policy, encoder: encoder, authorized: { true })
        }
        return
    }
    let people = try db.people(on: first)
    precondition(db.value(first) == 4 && db.collections(first) == ["album:保留"] && people.count == 1)
    let index = try SemanticIndex(directory: base)
    let coverage = try index.rank(snapshot.photos, query: nil, flag: StopFlag()).coverage
    if args[3] == "protect-exclude", let runtime = ProcessInfo.processInfo.environment["SEMANTIC_RUNTIME"] {
        let encoder = SemanticEncoder(runtime: dir(runtime), resources: dir(fm.currentDirectoryPath).deletingLastPathComponent())
        do {
            try index.analyze(first, access: priorPolicy, encoder: encoder, authorized: { true })
            preconditionFailure("A stale job must not reopen or reuse a now-excluded frame")
        } catch {}
    }
    if args[3] == "protect-exclude" {
        let remount = base.appendingPathComponent("remounted")
        try fm.copyItem(at: dir(root), to: remount)
        let alternate = try library.protection()!.access(local: [], device: device, currentRoot: remount.path)
        let copy = assemble([["私密/day", "a.jpg"]], root: remount.path)[0].identified(nil)
        precondition(!alternate.allows(copy))
        precondition((try? alternate.reference(file(copy.path(copy.main)))) == nil)
    }
    if args[3] == "protect-clear" {
        precondition(coverage == 0 && SemanticService(directory: base).settings?.paused == true)
    } else {
        precondition((try? policy.reference(file(first.path(first.main)))) == nil)
        precondition((try? policy.input(first)) == nil)
        if args[3] == "protect-delete" {
            precondition(snapshot.photos.count == 1 && (try? policy.reference(other)) == nil)
        } else {
            precondition(snapshot.photos.count == 2 && (try? policy.reference(other)) != nil)
            if ProcessInfo.processInfo.environment["SEMANTIC_RUNTIME"] != nil { precondition(coverage == 2) }
        }
    }
}
