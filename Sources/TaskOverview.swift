#if LUMA2
import Foundation

enum TaskCategory: String, CaseIterable {
    case files = "文件传输", sync = "数据同步", library = "图库维护", analysis = "AI 分析", system = "系统维护"
}

enum TaskQueue: String, CaseIterable, Decodable {
    case card, upload, download, historical, archive
    case ratings, manual, people, semanticSync
    case scan, metadata, thumbnail, preview
    case pose, gemma, face, cluster
    case verify, rebuild, paths

    var description: (TaskCategory, String, String) {
        switch self {
        case .card: return (.files, "存储卡导入", "sdcard")
        case .upload: return (.files, "同步至 NAS", "arrow.up.circle")
        case .download: return (.files, "同步至 Mac", "arrow.down.circle")
        case .archive: return (.files, "回收本机副本", "trash")
        case .historical: return (.files, "历史补齐", "clock.arrow.circlepath")
        case .ratings: return (.sync, "评分同步", "star")
        case .manual: return (.sync, "人工修改同步", "pencil")
        case .people: return (.sync, "人脸数据", "person.2")
        case .semanticSync: return (.sync, "语义索引同步", "arrow.triangle.2.circlepath")
        case .scan: return (.library, "文件扫描", "folder")
        case .metadata: return (.library, "元数据", "info.circle")
        case .thumbnail: return (.library, "缩略图", "square.grid.3x3")
        case .preview: return (.library, "预览缓存", "photo.on.rectangle")
        case .pose: return (.analysis, "三维人体白模", "figure.stand")
        case .gemma: return (.analysis, "语义分析 · Gemma", "sparkles")
        case .face: return (.analysis, "人脸检测", "face.dashed")
        case .cluster: return (.analysis, "人脸聚类", "person.3")
        case .verify: return (.system, "数据核验", "checkmark.shield")
        case .rebuild: return (.system, "索引重建", "arrow.clockwise")
        case .paths: return (.system, "路径整理", "folder.badge.gearshape")
        }
    }
    var category: TaskCategory { description.0 }
    var title: String { description.1 }
    var icon: String { description.2 }
}

struct GalleryTask: Identifiable, Equatable {
    enum State: String, Decodable {
        case active, waiting, selection, original, network, node, held, review, failed, completed
        var issue: Bool { self == .failed || self == .review }
        var title: String {
            switch self {
            case .active: return "运行中"
            case .waiting: return "排队中"
            case .selection: return "等待选片结束"
            case .original: return "等待原片同步"
            case .network: return "等待网络"
            case .node: return "等待节点"
            case .held: return "已暂停"
            case .review: return "待核对"
            case .failed: return "失败"
            case .completed: return "完成"
            }
        }
    }
    let id: String
    let queue: TaskQueue
    var state: State
    var photo: String?
    var frame: String?
    var node: String?
    var device: String?
    var detail = ""
    var early = false
    var selectionUntil: Date?
    var transferID: UUID?
    var destination: String?
    var filename: String?
    var independentPause = false
}

struct TaskOverview {
    let tasks: [GalleryTask]
    let queues: [TaskQueue: [GalleryTask]]
    let photos, running, issues, completed, paused: Int
    var waiting: Int { tasks.count - running - issues - completed - paused }

    func cards(in group: TaskCategory, issuesOnly: Bool) -> [TaskQueue] {
        TaskQueue.allCases.filter { queue in
            queue.category == group && (!issuesOnly || queues[queue]?.contains { $0.state.issue } == true)
        }
    }

    init(_ tasks: [GalleryTask]) {
        self.tasks = tasks
        queues = Dictionary(grouping: tasks, by: \.queue)
        photos = Set(tasks.compactMap(\.photo)).count
        running = tasks.lazy.filter { $0.state == .active }.count
        issues = tasks.lazy.filter { $0.state.issue }.count
        completed = tasks.lazy.filter { $0.state == .completed }.count
        paused = tasks.lazy.filter { $0.state == .held }.count
    }
}

struct NASOverview: Decodable {
    struct Row: Decodable {
        let frame: String
        let queue: TaskQueue
        let state: GalleryTask.State
        let node, device, reason: String?
        let transferred, inputBytes: Int?
        let early, paused: Bool?
    }
    let policy: String
    let tasks: [Row]
    let after: String?
    let selectionWait: Int
    let paused: [String]?
    let routing: ComputeRouting?

    struct Snapshot {
        var tasks: [GalleryTask]
        var policy: String
        var paused: Set<String>
        var pairing: String
        var routing: ComputeRouting?
    }

    static func read(_ device: MacRatingDevice, flag: StopFlag) throws -> Snapshot {
        var cursor: String?, policy: String?, routing: ComputeRouting?
        var result = [GalleryTask]()
        var keys = Set<String>(), holds = Set<String>()
        repeat {
            try flag.checkpoint()
            let response = try device.call("jobs.overview", cursor.map { ["after": $0] } ?? [:])
            try SharedResultFailure.requireOK(response)
            let page = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: response))
            guard policy == nil || page.policy == policy else { throw SharedResultFailure.changed }
            if cursor == nil { routing = page.routing }
            policy = page.policy
            holds = Set(page.paused ?? [])
            let until = Date().addingTimeInterval(Double(page.selectionWait))
            for row in page.tasks {
                let parts = row.frame.components(separatedBy: ".")
                let key = row.queue.rawValue + ":" + row.frame
                guard row.queue.category == .analysis, keys.insert(key).inserted,
                      parts.count <= 2, parts.allSatisfy({ Data(base64Encoded: $0)?.count == 32 }) else {
                    throw SharedResultFailure.incompatible
                }
                let reasons = ["timeout": "节点超时", "decode": "无法解码原片", "encode": "编码失败",
                               "size": "原片超出大小限制", "digest": "摘要不符", "mesh": "网格未补齐",
                               "read": "读取失败", "cleared": "成果已删除，可补齐", "interrupted": "节点中断", "disk": "磁盘繁忙", "manual": "手动暂停", "hours": "未到运行时段", "sample": "试跑配额用完"]
                var detail = row.reason.map { reasons[$0] ?? $0 } ?? ""
                if row.state == .selection { detail = "选片等待 \(page.selectionWait) 秒" }
                if let bytes = row.inputBytes, bytes > 0, let sent = row.transferred {
                    guard (0...bytes).contains(sent) else { throw SharedResultFailure.incompatible }
                    detail = "读取 \(Int(Double(sent) / Double(bytes) * 100))%"
                }
                result.append(GalleryTask(id: key, queue: row.queue, state: row.state, photo: parts[0],
                                          frame: row.frame, node: row.node ?? row.device, device: row.device, detail: detail,
                                          early: row.early == true, selectionUntil: row.state == .selection ? until : nil,
                                          independentPause: row.paused == true))
            }
            guard page.after == nil || (!page.tasks.isEmpty && page.after != cursor) else {
                throw SharedResultFailure.incompatible
            }
            cursor = page.after
        } while cursor != nil
        return Snapshot(tasks: result, policy: policy ?? "", paused: holds, pairing: device.pairingID, routing: routing)
    }
}
#endif
