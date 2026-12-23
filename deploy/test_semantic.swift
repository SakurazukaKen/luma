import Foundation

@main
enum OfflineSearch {
    static func checkDraft() throws {
        var draft = SearchDraft(PhotoSearch())
        let query = try draft.parse("2024年2月、四星以上、35至85mm、设备 Sony A7、排除路径 花絮、逆光仰拍",
                                    parser: file("web/conditions.js"))
        guard query == "逆光仰拍", draft.rows.count == 5 else { throw fault("条件解析错误") }
        draft.rows[2].upper = "70"
        let expected = PhotoSearch(include: [.day("2024-02-01", "2024-02-29"), .stars(4, nil),
                                            .focalLength(35, 70), .camera("Sony A7")], exclude: [.path("花絮")])
        guard try draft.search() == expected else { throw fault("编辑条件错误") }
    }

    static func main() {
        do { try run() }
        catch { print(error.localizedDescription); exit(1) }
    }

    static func run() throws {
        let args = CommandLine.arguments
        if args[1] == "--parse" {
            try checkDraft()
            return
        }
        try checkDraft()
        let base = dir(args[1]), root = base.appendingPathComponent("disconnected").path
        guard base.lastPathComponent.hasPrefix("luma48-test."),
              home.resolvingSymlinksInPath() == base.resolvingSymlinksInPath(),
              !fm.fileExists(atPath: root) else { throw fault("测试目录未隔离") }
        let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
        let library = try SharedLibrary(db.url)
        let service = SemanticService(directory: base, resources: dir(fm.currentDirectoryPath).deletingLastPathComponent())
        if args.count > 2 {
            let device = try MacDevice.pair(host: "127.0.0.1", port: UInt16(args[2])!, code: readLine()!, name: "Swift")
            while !(try library.receive(device, root: root)).complete {}
            var runtime = dir(args[3])
            if ProcessInfo.processInfo.environment["LUMA_TEST_FETCH"] == "1" {
                let empty = base.appendingPathComponent("empty")
                try fm.createDirectory(at: empty, withIntermediateDirectories: false)
                try fm.createSymbolicLink(at: empty.appendingPathComponent(".venv"),
                                          withDestinationURL: runtime.appendingPathComponent(".venv"))
                try SemanticEncoder.installModel(device.call, runtime: empty, resources: service.resources)
                runtime = empty
            }
            try service.configure(SemanticSettings(runtime: runtime, mirrorNAS: true))
            try library.syncSemantics(device, snapshot: library.snapshot(root: root)!, service: service, flag: StopFlag())
            return
        }
        let policy = try library.protection()!.access(local: [])
        let shots = try library.snapshot(root: root)!.photos
        let index = try SemanticIndex(directory: base)
        let vector = try service.query("红色画面")
        guard vector.profile == .gemma560, vector.bytes.count == 3072,
              try index.mirrorState()?.profile == "semantic/EmbeddingGemma2-f9972ac2-v560-sRGB2560-v1" else {
            throw fault("共享索引与本机模型没有使用相同的 Gemma 2 · 560 版本")
        }
        func find(_ search: PhotoSearch, pending: Bool = false) throws -> SearchScope.Results {
            let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false,
                                    connected: false, filter: .all, search: search)
            return try scope.semanticResults(shots, access: policy, index: index,
                vector: pending ? nil : vector, keep: nil, flag: StopFlag())
        }
        let hits = try find(PhotoSearch())
        guard hits.photos.map(\.stem) == ["a", "c"], hits.photos[0].folder.hasSuffix("/allowed"),
              hits.counts.offline == 2, hits.counts.coverage == 2, hits.counts.eligible == 3,
              try index.mirrorState()?.lastSync != nil else { throw fault("离线语义搜索异常") }
        var metadata = SearchDraft(PhotoSearch())
        _ = try metadata.parse("2024年2月、35至85mm、未评分、排除设备 Nikon", parser: file("web/conditions.js"))
        let filteredMetadata = try find(metadata.search())
        guard filteredMetadata.photos.map(\.stem) == ["c"], filteredMetadata.counts.coverage == 1,
              filteredMetadata.counts.eligible == 1 else { throw fault("严格条件越界") }
        let localPrefix = try find(PhotoSearch(include: [.path("disconnected")]))
        guard localPrefix.counts.eligible == 0 else { throw fault("共享路径越界") }
        let query = SemanticQuery.reference(id: hits.photos[1].id, frame: hits.photos[1].frameVersion!)
        let reference = try query.vector(in: shots, service: service, access: policy, index: index)
        var draft = SearchDraft(PhotoSearch())
        _ = try draft.parse("文件名 a.jpg 或 文件名 b.jpg", parser: file("web/conditions.js"))
        let filtered = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false,
                                   connected: false, filter: .all, search: try draft.search())
        let selected = try filtered.semanticResults(shots, access: policy, index: index,
            vector: reference, keep: nil, flag: StopFlag())
        guard selected.photos.map(\.stem) == ["a"], selected.counts.coverage == 1,
              selected.counts.eligible == 2 else { throw fault("图库参考图越界") }
        let screenshot = base.appendingPathComponent("external.png")
        let temporary = SemanticQuery.temporary(screenshot)
        let blocked = try library.protection()!.access(local: [screenshot.deletingLastPathComponent().path])
        guard (try? temporary.vector(in: shots, service: service, access: blocked, index: index)) == nil else {
            throw fault("排除文件夹中的截图不应分析")
        }
        let image = try temporary.vector(in: shots, service: service, access: policy, index: index)
        let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: false,
                                connected: false, filter: .all, search: PhotoSearch())
        let result = try scope.semanticResults(shots, access: policy, index: index,
            vector: image, keep: nil, flag: StopFlag())
        guard result.photos.map(\.stem) == ["c", "a"], result.counts.coverage == 2,
              result.counts.eligible == 3, try db.savedViews().isEmpty else { throw fault("临时参考异常") }
        let strict = try find(PhotoSearch(include: [.filename("b.jpg")]))
        let pending = try find(PhotoSearch(), pending: true)
        precondition(strict.photos.isEmpty && strict.counts.eligible == 1 && pending.photos.map(\.stem) == ["b"])
        print("PASS · offline cold start, coverage, pending and strict filters")
    }
}
