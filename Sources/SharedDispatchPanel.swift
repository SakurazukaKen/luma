#if LUMA2
import SwiftUI

extension Browser {
    func showNASDispatch(paired: (() throws -> MacRatingDevice?)? = nil) {
        guard !singlePhoto, inspectorMode == .tasks,
              workspace == nil, dispatchView == nil else { return }
        let session = NASDispatchSession(self, paired: paired ?? sharedDevice)
        let panel = NASDispatchPanel(session: session, rated: session.rated) { [weak self] in self?.closeNASDispatch() }
        let host = NSHostingView(rootView: panel.tint(Color(nsColor: accent)).background(Color(nsColor: panelColor)))
        host.sizingOptions = []
        host.frame = inspectorBody
        addSubview(host)
        dispatchSession = session
        dispatchView = host
        session.observeVisibility()
        needsDisplay = true
    }

    func closeNASDispatch() {
        guard let dispatchSession else { return }
        dispatchSession.stop()
        self.dispatchSession = nil
        dispatchView?.removeFromSuperview()
        dispatchView = nil
        needsDisplay = true
    }
}

extension NASDispatch.Report {
    func worker(_ id: String) -> String {
        guard let node = nodes.first(where: { $0.id == id }) else { return "节点 " + id.prefix(8) }
        return dispatchNodeName(node.name, id: id, matching: nodes.filter { $0.name == node.name }.map(\.id))
    }

    func progress(for task: Task) -> String {
        switch task.state {
        case .missing: return "尚未派单"
        case .waiting: return "等待领取 · " + (task.target.map(worker) ?? "自动")
        case .active:
            let name = task.device.map(worker) ?? "未知节点"
            if task.inputBytes > 0 && task.transferred < task.inputBytes {
                let percent = Int(100 * Double(task.transferred) / Double(task.inputBytes))
                return "\(name) · 读取 \(percent)%"
            }
            return name + " · 计算中"
        case .completed: return task.device.map { "完成 · " + worker($0) } ?? "已有结果"
        case .held: return "已暂停"
        case .failed: return "失败 · 请在 Web 核对"
        }
    }

    func availability(_ node: Node) -> String {
        if node.compatible == nil { return "未报到" }
        if !node.online { return "离线" }
        if node.compatible != true { return "模型不兼容" }
        switch node.pressure {
        case "editing": return "选片中 · 暂停"
        case "battery": return "电池供电 · 暂停"
        case "game": return "游戏中 · 暂停"
        case "manual": return "手动暂停"
        case "unavailable": return "暂不可用"
        default: return node.accepts(order.formats) ? "在线 · 兼容" : "格式不兼容"
        }
    }

    var pauseReason: String {
        switch schedule.reason {
        case "disk": return "NAS 磁盘繁忙"
        case "sample": return "试跑配额用完"
        case "hours": return "未到运行时段"
        default: return "管理员暂停"
        }
    }
}

private struct NASDispatchPanel: View {
    @ObservedObject var session: NASDispatchSession
    @ObservedObject var rated: NASRatedSession
    let close: () -> Void

    private func path(_ shot: Shot) -> String {
        String(shot.path(shot.main).dropFirst(session.source.count + 1))
    }

    private var heading: some View {
        let busy = session.manual ? session.busy : rated.busy
        return VStack(spacing: 8) {
            HStack {
                Button(action: close) { Label("全部任务", systemImage: "chevron.left") }.buttonStyle(.plain)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button {
                    if session.manual { session.refresh() } else { rated.refresh() }
                } label: { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel("刷新进度").help("刷新进度").disabled(busy)
            }
            .overlay(Text("NAS 分析").font(.headline))
            Picker("任务范围", selection: Binding(get: { session.manual }, set: session.showManual)) {
                Text("已评分照片").tag(false)
                Text("手动派单").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            .disabled(session.syncing || session.sending || rated.changing)
        }
        .padding(12)
    }

    private var selection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("勾选 NAS 照片组").fontWeight(.medium)
                Spacer()
                if !session.checked.isEmpty {
                    Button("清空 \(session.checked.count) 组") { session.clearSelection() }
                }
            }
            Text("从当前照片起列出 12 组中的可用副本。勾选后只派所选版本，最多 100 组。")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(session.options, id: \.id) { copy in
                let checked = session.checked.contains { $0.id == copy.id }
                Toggle(isOn: Binding(get: { checked }, set: { _ in session.toggle(copy) })) {
                    HStack {
                        Text(path(copy)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text("v\(copy.sharedRevision ?? 0)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .help(path(copy))
                .disabled(!checked && session.checked.count >= NASDispatch.limit)
            }
            if session.options.isEmpty && !session.busy {
                Text("此处没有版本一致且允许分析的 NAS 副本。").foregroundStyle(.secondary)
            }
        }
        .disabled(session.sending)
    }

    @ViewBuilder private func controls(_ report: NASDispatch.Report) -> some View {
        Picker("节点", selection: Binding(get: { session.target }, set: session.assign)) {
            Text("自动 · 空闲节点领取").tag(nil as String?)
            ForEach(report.nodes, id: \.id) { node in
                Text(report.worker(node.id)).tag(Optional(node.id))
                    .disabled(!node.accepts(report.order.formats))
            }
            if let id = session.target, !report.nodes.contains(where: { $0.id == id }) {
                Text("原节点不可用").tag(Optional(id)).disabled(true)
            }
        }.disabled(session.sending)
        if report.schedule.paused {
            Text("队列暂停 · \(report.pauseReason)。仍可排队。").foregroundStyle(.orange)
        } else if let id = report.schedule.node, session.target == nil {
            Text("管理员优先节点 · \(report.worker(id))").font(.caption)
        }
        if let issue = report.formatIssue {
            Text(issue).foregroundStyle(.orange)
        } else if !report.order.formats.isDisjoint(with: ["tif", "tiff"]) {
            Text("TIFF 仅支持单页图像。").font(.caption).foregroundStyle(.secondary)
        }
        let count = report.tasks.filter { $0.state == .missing || $0.state == .waiting }.count
        if count > 0 {
            Button { session.enqueue() } label: {
                Text(session.sending ? "派单中…" : "派发或改派 \(count) 组").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).disabled(!session.canEnqueue)
            Text("仅 NAS 向领取节点发送整图。已领取的任务继续由原节点执行。")
                .font(.caption).foregroundStyle(.secondary)
        }
        if report.nodes.isEmpty {
            Text("尚无配对节点，可先自动排队。").foregroundStyle(.secondary)
        }
        ForEach(report.nodes, id: \.id) { node in
            HStack {
                Text(report.worker(node.id)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(report.availability(node)).foregroundStyle(node.accepts(report.order.formats) ? Color.green : Color.secondary)
            }.font(.callout)
        }
    }

    @ViewBuilder private var progress: some View {
        if !session.selected.isEmpty {
            HStack {
                Text(session.checked.isEmpty ? "当前照片" : "所选任务").fontWeight(.medium)
                Spacer()
                if let report = session.report {
                    let done = report.tasks.filter { $0.state == .completed }.count
                    Text("完成 \(done)/\(report.tasks.count)").foregroundStyle(.secondary).monospacedDigit()
                }
            }
            ForEach(session.selected, id: \.id) { copy in
                HStack {
                    Text(path(copy)).lineLimit(1).truncationMode(.middle).help(path(copy))
                    Spacer(minLength: 2)
                    if let report = session.report,
                       let task = report.tasks.first(where: { $0.revision == String(copy.sharedRevision ?? 0) }) {
                        Text(report.progress(for: task)).font(.caption.monospacedDigit())
                            .lineLimit(2).multilineTextAlignment(.trailing).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private var inventory: some View {
        if session.standalone {
            Text("仅 AI 清单").fontWeight(.medium)
            Text("请核对以下目录与 NAS 原片根目录对应。只更新授权和索引，不同步评分或上传结果。")
            Text(session.source).textSelection(.enabled).foregroundStyle(.secondary)
            Button(session.catalogReady ? "更新 AI 清单" : "仅更新 AI 清单") { session.syncInventory() }
                .disabled(session.busy)
        } else {
            Text("使用共享图库的 NAS 清单。需要续传时请打开「共享图库」。").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var manual: some View {
        Picker("分析模块", selection: Binding(get: { session.module }, set: session.choose)) {
            Text("Large").tag(NASDispatch.Module.semantic)
            Text("Gemma").tag(NASDispatch.Module.gemma)
            Text("SAM v4").tag(NASDispatch.Module.pose)
            Text("人脸").tag(NASDispatch.Module.face)
        }.pickerStyle(.segmented).labelsHidden().disabled(session.syncing || session.sending)
        if !session.message.isEmpty {
            Text(session.message).fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(session.syncing ? Color.secondary : Color.orange)
        }
        if let report = session.report { controls(report) }
        if session.catalogReady {
            Divider()
            progress
            selection
            Divider()
        }
        if !session.source.isEmpty { inventory }
    }

    var body: some View {
        VStack(spacing: 0) {
            heading
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if session.manual { manual }
                    else { NASDispatchProgress(session: rated, pair: session.showPairing) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .id(session.manual)
        }
    }
}
#endif
