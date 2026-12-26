#if LUMA2
import SwiftUI

struct TaskMatrix {
    struct Row: Identifiable {
        let id: String
        let photo: String?
        let items: [TaskQueue: [GalleryTask]]
    }
    let focus: TaskQueue?
    let columns: [TaskQueue]
    let rows: [Row]
    let photoCount: Int

    init(_ overview: TaskOverview, focus: TaskQueue?) {
        self.focus = focus
        // Keep library-wide operations separate from each other and from photo identities.
        let groups = Dictionary(grouping: overview.tasks) { $0.photo ?? "task:" + $0.id }
        rows = groups.keys.sorted().compactMap { key in
            guard let tasks = groups[key], focus.map({ queue in tasks.contains { $0.queue == queue } }) ?? true
            else { return nil }
            let items = Dictionary(grouping: tasks, by: \.queue)
            return Row(id: key, photo: tasks.first?.photo, items: items)
        }
        // Keep the focused queue next to the filename even in a narrow window.
        columns = (focus.map { [$0] } ?? []) + TaskQueue.allCases.filter { $0 != focus }
        photoCount = rows.lazy.filter { $0.photo != nil }.count
    }
}

extension TaskWorkspace {
    func stepPhoto(_ direction: Int) {
        guard let photo = previewPhoto, let rows = matrix?.rows,
              let index = rows.firstIndex(where: { $0.photo == photo }) else { return }
        var next = index + direction
        while rows.indices.contains(next) {
            if let id = rows[next].photo { previewPhoto = id; return }
            next += direction
        }
    }

    func prerequisite(_ task: GalleryTask) -> GalleryTask? {
        guard task.state == .original, let photo = task.photo else { return nil }
        return overview.queues[.upload]?.first { $0.photo == photo && $0.destination == browser?.root }
    }

    private func candidate(_ task: GalleryTask) -> Shot? {
        guard let browser, !browser.singlePhoto, !task.early, let photo = task.photo,
              NASDispatch.Module(rawValue: task.queue.rawValue) != nil else { return nil }
        switch task.state {
        case .original:
            // Pending originals are identified by their primary digest. A paired
            // JPEG still needs to be verified by runEarly before transmission.
            return browser.mac.managedPhotos.first { shot in
                guard let proof = browser.db.identities.cached[shot.id], proof.digest == photo else { return false }
                return shot.browseVersion?.primary.matches(proof) == true || shot.evidence == proof
            }
        case .selection, .waiting, .node:
            return browser.combined.copies(photo).first { $0.frameVersion == task.frame && $0.sharedRevision != nil }
        default: return nil
        }
    }

    func canRunEarly(_ task: GalleryTask) -> Bool { candidate(task) != nil }

    func runEarly(_ task: GalleryTask) {
        guard let module = NASDispatch.Module(rawValue: task.queue.rawValue),
              let shot = candidate(task) else { return }
        browser?.runEarly([shot], module: module)
    }
}

private extension GalleryTask.State {
    var indicator: (String, Color) {
        switch self {
        case .active: return ("play.circle.fill", Color(nsColor: accent))
        case .waiting: return ("list.bullet", .secondary)
        case .selection: return ("clock", .blue)
        case .original: return ("arrow.up.circle", .blue)
        case .network: return ("wifi.slash", .blue)
        case .node: return ("desktopcomputer", .blue)
        case .held: return ("pause.circle", .orange)
        case .review: return ("questionmark.diamond", .orange)
        case .failed: return ("exclamationmark.circle.fill", .red)
        case .completed: return ("checkmark.circle", .green)
        }
    }
}

struct TaskMatrixView: View {
    @ObservedObject var page: TaskWorkspace
    let matrix: TaskMatrix
    private let nameWidth: CGFloat = 188

    private func highlight(_ queue: TaskQueue) -> Color {
        queue == matrix.focus ? Color(nsColor: accent).opacity(0.14) : .clear
    }

    private func header(_ columnWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            Text("照片组").padding(.leading, 12).frame(width: nameWidth, alignment: .leading)
            ForEach(matrix.columns, id: \.self) { queue in
                Button(queue.title) { page.showPhotos(queue) }
                    .buttonStyle(.plain)
                    .foregroundStyle(queue == matrix.focus ? Color(nsColor: accent) : Color.primary)
                    .frame(width: columnWidth, height: 42)
                    .background(highlight(queue))
            }
        }.font(.callout.bold()).background(Color(nsColor: panelColor))
    }

    private func cell(_ item: GalleryTask) -> some View {
        let (icon, color) = item.state.indicator
        return Button { page.inspect(item) } label: {
            VStack(spacing: 3) {
                Label(item.state.title, systemImage: icon).foregroundStyle(color)
                if let until = item.selectionUntil {
                    TimelineView(.periodic(from: .now, by: 1)) { tick in
                        Text("\(max(0, Int(ceil(until.timeIntervalSince(tick.date))))) 秒")
                            .font(.caption.monospacedDigit())
                    }
                } else if let node = item.node {
                    Text(node).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(6).frame(maxWidth: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).help(item.queue.title + " · " + item.state.title + " " + item.detail)
    }

    private func detail(_ task: GalleryTask, name: String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(task.queue.title + " · " + name).bold()
                let location = task.node ?? (task.state == .failed || task.state == .completed ? "未记录" : "尚未分配")
                Text("完成 \(task.state == .completed ? 1 : 0)/1　执行位置 · " + location)
                Text([task.state.title, task.selectionUntil == nil ? task.detail : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundStyle(task.state.indicator.1)
            }
            Spacer()
            if task.queue == .people, task.state == .review, let frame = task.frame, let browser = page.browser {
                FaceCheckButton(browser: browser, target: frame)
            }
            if let upload = page.prerequisite(task) {
                Button("查看前置同步 · " + upload.state.title) { page.inspect(upload) }
            }
            if let id = task.transferID, let manager = page.browser?.transfers {
                Button("传输记录") {
                    manager.selected = id
                    manager.show()
                }
            }
            if task.early {
                Label("已请求提前执行", systemImage: "forward.fill")
            } else if page.canRunEarly(task) {
                Button("提前执行") { page.runEarly(task) }
            }
            TaskActions(page: page, queue: task.queue, item: task)
            Button { page.inspect(task) } label: { Image(systemName: "xmark") }.help("收起详情")
        }.padding(12).background(Color(nsColor: panelColor))
    }

    private func row(_ row: TaskMatrix.Row, selected: GalleryTask?, columnWidth: CGFloat) -> some View {
        let title = row.photo.map { photo in
            page.browser?.combined.copies(photo).first?.main ??
                matrix.columns.lazy.compactMap { row.items[$0]?.first?.filename }.first ?? String(photo.prefix(16))
        } ?? "其他任务"
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Group {
                    if let photo = row.photo {
                        Button { page.previewPhoto = photo } label: {
                            Label(title, systemImage: "photo")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(Color(nsColor: accent))
                        .accessibilityLabel("查看照片 " + title).help("查看照片 " + title)
                    } else { Text(title) }
                }
                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 12)
                .frame(width: nameWidth, alignment: .leading)
                ForEach(matrix.columns, id: \.self) { queue in
                    VStack(spacing: 0) {
                        if let items = row.items[queue] {
                            ForEach(items) { item in cell(item) }
                        } else { Text("·").foregroundStyle(.secondary).accessibilityHidden(true) }
                    }
                    .frame(width: columnWidth).frame(minHeight: 54, maxHeight: .infinity)
                    .background(highlight(queue))
                }
            }
            if let selected, row.items[selected.queue]?.contains(where: { $0.id == selected.id }) == true {
                detail(selected, name: title)
            }
            Divider()
        }.frame(width: nameWidth + CGFloat(matrix.columns.count) * columnWidth)
    }

    var body: some View {
        let selected = page.inspected
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button(action: page.showOverview) { Label("返回总览", systemImage: "chevron.left") }
                Text("照片明细").font(.title2.bold())
                Text("\(matrix.photoCount) 组照片").foregroundStyle(.secondary)
                Spacer()
                if let focus = matrix.focus {
                    Text(focus.title).foregroundStyle(Color(nsColor: accent))
                    Button("全部照片") { page.showPhotos() }
                }
                Button("刷新") { page.refresh() }
            }
            Text([page.connection, page.message].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
            if matrix.rows.isEmpty {
                ContentUnavailableView("暂无任务", systemImage: "tray")
            } else {
                GeometryReader { area in
                    let width = max(136, (area.size.width - nameWidth) / CGFloat(max(1, matrix.columns.count)))
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Section {
                                ForEach(matrix.rows) { item in row(item, selected: selected, columnWidth: width) }
                            } header: { header(width) }
                        }
                    }.defaultScrollAnchor(.topLeading)
                }
            }
        }.font(.callout).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: bg))
    }
}
#endif
