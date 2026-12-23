#if LUMA2
import Foundation

extension Browser {
    func liveTasks() -> [GalleryTask] {
        var tasks = [GalleryTask]()
        func add(_ queue: TaskQueue, _ detail: String = "", _ state: GalleryTask.State = .active,
                 photo: String? = nil, frame: String? = nil) {
            tasks.append(GalleryTask(id: "local:\(queue.rawValue):" + (frame ?? photo ?? detail),
                                     queue: queue, state: state, photo: photo, frame: frame, node: "Mac", detail: detail))
        }
        if scanning != nil || macLoading || (sharedSync != nil && sharedSync !== resultSync) {
            add(.scan, job)
        }
        if warming != nil { add(.preview, warmStatus) }
        if localThumbnails != nil { add(.thumbnail, "生成本机缩略图") }
        if !offlineThumbnails.progress.isEmpty {
            add(.thumbnail, offlineThumbnails.progress, offlineThumbnails.running ? .active : .waiting)
        }
        if semanticTask != nil && semantic.computing { add(.gemma, "本机语义分析") }
        if convertingPose { add(.pose, current?.main ?? "", photo: current.map(db.identities.corrections.identity)) }
        if clearingAnalysis || clearingPoseCache { add(.rebuild, "清理本机缓存") }
        if copyCheck != nil || backupTask != nil { add(.verify, "核对副本") }
        if ratingExchange != nil || syncingRatings != nil { add(.ratings, sharedRatingMessage) }
        if faceSync != nil { add(.people, "交换人脸特征与归属") }
        if indexSync != nil { add(.semanticSync, resultProgress) }
        else if resultSync != nil { add(.verify, resultProgress) }
        if let shot = current, pipe.loadingMetadata {
            add(.metadata, shot.main, photo: db.identities.corrections.identity(shot))
        }
        for request in pipe.workingRequests {
            add(request.quality == .tile ? .thumbnail : .preview, request.shot.main,
                photo: db.identities.corrections.identity(request.shot))
        }
        return tasks
    }

    func localTasks() -> [GalleryTask] {
        var tasks = liveTasks()
        for photo in combined.sharedConflicts {
            tasks.append(GalleryTask(id: "review:" + photo, queue: .ratings, state: .review, photo: photo, detail: "评分冲突"))
        }
        if sharedRatingMode != .off, ratingExchange == nil, syncingRatings == nil {
            for photo in db.identities.pendingLocal.keys where !combined.sharedConflicts.contains(photo) {
                tasks.append(GalleryTask(id: "rating:" + photo, queue: .ratings,
                                         state: pairedRetry == nil ? .waiting : .network, photo: photo,
                                         detail: "等待同步评分与人工修改"))
            }
        }
        if faceSync == nil, let exchange = faceExchange, exchange.root == root, sharedCheckpoint?.revoked != true {
            for frame in exchange.frames.union(exchange.review) {
                let review = exchange.review.contains(frame)
                tasks.append(GalleryTask(id: "people:" + frame, queue: .people, state: review ? .review : .completed,
                                         photo: String(frame.prefix { $0 != "." }), frame: frame, node: "Mac",
                                         detail: review ? "人脸归属待核对" : "人脸数据已同步"))
            }
        }
        if indexSync == nil, let exchange = indexExchange, exchange.root == root, sharedCheckpoint?.revoked != true {
            for frame in exchange.report.exchanged.union(exchange.report.unconfirmed) {
                let review = exchange.report.unconfirmed.contains(frame)
                tasks.append(GalleryTask(id: "index:" + frame, queue: .semanticSync, state: review ? .review : .completed,
                                         photo: String(frame.prefix { $0 != "." }), frame: frame, node: "Mac",
                                         detail: review ? "部分回执待核对" : "已有向量已同步"))
            }
        }
        tasks += transferTasks()
        return tasks
    }

    private func transferTasks() -> [GalleryTask] {
        let manager = transfers
        let queued = Set(manager.waiting.map(\.id))
        var result = [GalleryTask]()
        for job in manager.jobs where job.ratingWithdrawn != true && !job.cleared {
            let queue: TaskQueue = job.route == .backup ? .upload : job.route == .card ? .card :
                job.historical == true ? .historical : .download
            let running = manager.active == job.id
            let retry = job.resumePending == true && manager.retries[job.id, default: 0] < 3
            var active = running && !manager.paused
            for path in job.reviewFiles ?? [] {
                result.append(GalleryTask(id: job.id.uuidString + ":review:" + path, queue: queue, state: .review,
                                          node: "Mac", detail: "伴随文件归属待核对 · " + path))
            }
            for item in job.items {
                let shot = item.photo
                let evidence = running ? manager.verifiedPhotos[shot.id] :
                    queued.contains(job.id) ? nil : job.transferProof(for: shot)?.digest.base64EncodedString()
                let issue = running ? manager.groupErrors[shot.id] : queued.contains(job.id) ? nil : job.failures[shot.id]
                let state: GalleryTask.State
                if evidence != nil { state = .completed }
                else if let issue { state = issue.contains("核对") ? .review : .failed }
                else if running && manager.paused { state = .held }
                else if active && (manager.activePhoto.isEmpty || manager.activePhoto == shot.id) {
                    state = .active
                    active = false
                } else if running || queued.contains(job.id) || retry {
                    state = !online && job.route != .card ? .network : .waiting
                } else { state = .failed }
                if shot.isVideo {
                    result.append(GalleryTask(id: job.id.uuidString + ":" + shot.id, queue: queue, state: state,
                                              node: "Mac", detail: issue ?? shot.main))
                    continue
                }
                let identity = db.identities.corrections.identity(shot)
                let photo = identity == shot.id || identity == shot.browseID ? evidence ?? identity : identity
                result.append(GalleryTask(id: job.id.uuidString + ":" + shot.id, queue: queue, state: state,
                                          photo: photo, frame: shot.frameVersion, node: "Mac",
                                          detail: issue ?? (state == .failed ? "未核验 · 请重试" : shot.main),
                                          transferID: job.id, destination: job.destination, filename: shot.main))
            }
        }
        let scheduled = Set(result.filter { $0.queue == .upload && $0.destination == root }.compactMap(\.photo))
        let now = manager.clock()
        for (photo, request) in manager.uploadHeads where !scheduled.contains(photo) {
            result.append(GalleryTask(id: "upload:" + photo, queue: .upload, state: online ? .waiting : .network,
                                      photo: photo, detail: request.ready > now ? "等待评分稳定" : "等待上传", destination: root))
        }
        let downloads = manager.rated
        if downloads.cursor != nil, sharedCheckpoint?.revoked != true {
            let known = Set(result.lazy.filter { $0.queue == .download || $0.queue == .historical }.compactMap(\.photo))
            for (photo, request) in downloads.requests where !known.contains(photo) {
                let reason = downloads.spaceRequired.map { "空间不足 · 需保留 \($0) GB" }
                let state: GalleryTask.State = !online ? .network : reason == nil ? .waiting : .held
                result.append(GalleryTask(id: "download:" + photo, queue: request.historical ? .historical : .download,
                                          state: state, photo: photo,
                                          detail: reason ?? (request.ready > now ? "等待评分稳定" : "等待接收")))
            }
        }
        return result
    }
}
#endif
