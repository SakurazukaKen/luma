import Foundation

// A mounted drill receives only the already reserved directory descriptor.
@main
enum Outage {
    static func pause(_ phase: String) throws {
        print(phase)
        fflush(stdout)
        guard readLine() == "continue" else { throw fault("场景中断") }
    }

    static func main() {
        do { try run() }
        catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func runWorker(port: UInt16) throws {
        let worker = try MacDevice.pair(host: "127.0.0.1", port: port, code: readLine()!, name: "Mac", role: .worker)
        let loop = WorkerLoop(device: worker, profile: SemanticProfile.sharedID,
                              extensions: nil, pressure: { "" }, sleep: Thread.sleep(forTimeInterval:))
        try loop.run(.once) {
            return { bytes, ext in
                guard ext == "jpg", let input = try AnalysisAccess.decodeInput(
                    name: "input.jpg", verified: bytes, raw: false, jpeg: true),
                    input.image.width == 48, input.image.height == 32 else { return nil }
                // A fixed unit vector for the single red fixture. Never start an encoder.
                return .vector(Data([0, 0, 128, 63]) + Data(count: SemanticEncoder.bytes - 4))
            }
        }
    }

    static func run() throws {
        let args = CommandLine.arguments
        let base = dir(args[1]), root = base.appendingPathComponent("unmounted").path
        guard base.path.hasPrefix("/var/folders/"), base.lastPathComponent.hasPrefix("luma48-test."),
              home.resolvingSymlinksInPath() == base.resolvingSymlinksInPath(),
              !fm.fileExists(atPath: root) else { throw fault("测试目录未隔离") }
        if args.count == 4, args.last == "--worker" { return try runWorker(port: UInt16(args[2])!) }
        let mounted = args.count > 3 && args[3] == "--mounted-smb"
        let destination = try mounted ? mountedTarget(args, drill: "outage-core") : base.appendingPathComponent("transfer")
        let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
        let library = try SharedLibrary(db.url)
        let mac = try MacDevice.pair(host: "127.0.0.1", port: UInt16(args[2])!, code: readLine()!, name: "Swift")
        while !(try library.receive(mac, root: root)).complete {}
        guard let initial = try library.snapshot(root: root), initial.photos.map(\.stem) == ["red"]
        else { throw fault("初次同步异常") }
        try pause("synced")

        let source = base.appendingPathComponent("Mac")
        let shot = assemble([["", "blue.jpg", "blue.xmp"]], root: source.path)[0]
        if mounted {
            var info = stat()
            guard try mountedTarget(args, drill: "outage-core") == destination,
                  lstat(destination.appendingPathComponent("260105").path, &info) != 0, errno == ENOENT
            else { throw fault("需要空白 SMB 测试目标") }
        }
        let stage = try StagedGroup(BatchInput(photo: shot, rating: 0, catalogDate: "260105"),
                                    base: destination, nas: true, direct: true)
        try stage.write(editRating: false) { _, _ in }
        try pause("written")
        guard try stage.verify(traffic: { _, _ in }).count == 2 else { throw fault("整组回读失败") }
        try pause("verified")

        // Continuing a cursor first applies invalidations. A fresh full sync would
        // already be complete on this two-photo library.
        let delta = try library.receive(mac, root: root)
        guard !delta.complete, delta.total == 2, try library.snapshot(root: root)?.photos.map(\.id) ==
            initial.photos.map(\.id) else { throw fault("未沿用同步进度") }
        while !(try library.receive(mac, root: root)).complete {}
        guard let final = try library.snapshot(root: root), final.photos.map(\.stem).sorted() == ["blue", "red"]
        else { throw fault("增量同步结果异常") }
        if args.count == 3 || mounted {
            let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false,
                                    connected: false, filter: .all, search: PhotoSearch(include: [.filename("blue")]))
            guard let matches = scope.run(final.photos, keep: nil, flag: StopFlag()),
                  matches.photos.map(\.stem) == ["blue"], matches.counts.offline == 1
            else { throw fault("本地搜索未命中新增照片") }
            return
        }
        let service = SemanticService(directory: base, resources: dir(fm.currentDirectoryPath).deletingLastPathComponent())
        try service.configure(SemanticSettings(runtime: dir(args[3]), mirrorNAS: true))
        try library.syncSemantics(mac, snapshot: final, service: service, flag: StopFlag())
        let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false,
                                connected: false, filter: .all, search: PhotoSearch())
        let hits = try scope.semanticResults(final.photos, access: library.protection()!.access(local: []),
            index: SemanticIndex(directory: base), vector: service.query("红色画面"), keep: nil, flag: StopFlag())
        guard hits.photos.map(\.stem) == ["red", "blue"], hits.counts.coverage == 2,
              hits.counts.offline == 2 else { throw fault("本机搜索未命中两个节点的分析结果") }
    }
}
