import AppKit

func checkScopedAnalysis(_ base: URL, encoder: SemanticEncoder) throws {
    let first = base.appendingPathComponent("Mac")
    let second = base.appendingPathComponent("NAS")
    var copies = [Shot]()
    for folder in [first, second] {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("same RAW".utf8).write(to: folder.appendingPathComponent("one.arw"))
        let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: folder == first ? 0 : 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let image = folder.appendingPathComponent("one.jpg")
        let writer = CGImageDestinationCreateWithURL(image as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(writer, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(writer))
        copies.append(assemble([["", "one.arw", "one.jpg"]], root: folder.path)[0].identified(nil))
    }
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    try db.index(copies, receipts: [:])
    let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: true, connected: true,
                            filter: .all, search: PhotoSearch())
    let policy = AnalysisAccess(folders: [])
    let lifecycle = AnalysisLifecycle(directory: base)
    let preview = try policy.input(copies[0])
    _ = try preview.record(for: copies[0], in: lifecycle.versions)
    try lifecycle.reconcile([], access: AnalysisAccess(folders: [first.path]))
    let previous = try preview.record(for: copies[0], in: lifecycle.versions)
    precondition(previous == nil, "Excluding an old source must clear its preview before model setup")
    let index = try SemanticIndex(directory: base)
    try index.analyze(copies[1], access: policy, encoder: encoder, authorized: { true })
    for query in [try encoder.text("红色"), nil] {
        let results = try scope.semanticResults(copies, access: policy, index: index, vector: query,
                                                keep: nil, flag: StopFlag())
        precondition(results.counts.coverage == 1 && results.counts.eligible == 1)
        precondition(results.photos.map(\.id) == (query == nil ? [] : [copies[1].id]))
    }
    let archive = second.appendingPathComponent("private")
    try fm.createDirectory(at: archive, withIntermediateDirectories: true)
    for name in copies[1].files {
        try fm.moveItem(at: second.appendingPathComponent(name), to: archive.appendingPathComponent(name))
    }
    let rows = try scan(second.path, progress: { _ in }, cancelled: { false })
    let moved = assemble(rows, root: second.path).map { $0.identified(nil) }
    try lifecycle.reconcile(moved, access: AnalysisAccess(folders: [archive.path]), scanned: [second.path])
    let remaining = try index.rank(moved, query: nil, flag: StopFlag())
    precondition(remaining.coverage == 0, "The fully rescanned old path cannot keep an excluded frame")
    print("PASS · search and pending coverage consider both paired JPEGs before merging the identity")
}
