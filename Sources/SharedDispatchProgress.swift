#if LUMA2
import SwiftUI

// Prefer the same short suffix as the Web panel, but never conflate two
// active devices with the same name and abbreviated identifier.
func dispatchNodeName(_ name: String, id: String, matching ids: [String]) -> String {
    guard ids.count > 1 else { return name }
    let suffix = id.suffix(8)
    if ids.contains(where: { $0 != id && $0.hasSuffix(suffix) }) { return name + " · " + id }
    return name + " · " + suffix
}

extension NASRatedQueue.Progress {
    var outputSummary: String? {
        guard completed > 0, let outputs, (0...completed).contains(outputs) else { return nil }
        switch module {
        case .pose: return "有网格 \(outputs) 张 · 未生成 \(completed - outputs) 张"
        case .face: return "已有人脸结果 \(outputs) 张"
        case .gemma: return nil
        }
    }

    var title: String {
        switch module {
        case .pose: return "SAM 白模"
        case .gemma: return "Gemma 2 · 560"
        case .face: return "人脸识别"
        }
    }

    func name(of worker: NASRatedQueue.Worker) -> String {
        dispatchNodeName(worker.name, id: worker.id, matching: workers.filter { $0.name == worker.name }.map(\.id))
    }
}

extension NASRatedQueue.Worker {
    func status(paused: Bool) -> String {
        var reason: String?
        if !online { reason = "离线" }
        else if !compatible { reason = "不兼容" }
        else {
            switch pressure {
            case "editing": reason = "正在选片"
            case "battery": reason = "电池供电"
            case "game": reason = "游戏中"
            case "foreground": reason = "前台忙碌"
            case "manual": reason = "手动暂停"
            case "unavailable": reason = "不可用"
            case "", nil: break
            default: reason = "忙碌"
            }
        }
        if active > 0 { return "处理中 \(active)" + (reason.map { " · " + $0 } ?? "") }
        return reason ?? (paused ? "暂停领取" : "在线")
    }
}

struct NASDispatchProgress: View {
    @ObservedObject var session: NASRatedSession
    let pair: () -> Void

    private func summary(_ queue: NASRatedQueue) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("1–5 星").foregroundStyle(.secondary)
                Text("\(queue.rated) 张").font(.headline.monospacedDigit())
                Spacer(minLength: 0)
                Button { session.toggle(queue) } label: {
                    Label(queue.paused ? "继续全部" : "暂停全部", systemImage: queue.paused ? "play.fill" : "pause.fill")
                }
                .disabled(session.busy)
                .help("控制全部 NAS 分析任务，保留各模块原有的运行设置")
            }
            if let paused = queue.backfillPaused {
                Button(paused ? "继续全库语义补齐" : "暂停全库语义补齐") { session.toggle(queue, backfill: true) }
                    .disabled(session.busy)
                    .help("只补齐已在 NAS 整组核验入库的 Gemma 缺项，暂停不影响评分、手动请求和已有向量同步")
            }
            if session.changing {
                Text("正在更新队列设置…")
            } else if queue.paused {
                Text("已暂停领取，当前这张仍可完成。").foregroundStyle(.orange)
            } else if let wait = queue.selectionWait, wait > 0, let updated = session.updated {
                TimelineView(.periodic(from: updated, by: 1)) { tick in
                    let seconds = max(0, wait - Int(tick.date.timeIntervalSince(updated)))
                    Text("等待选片结束 · 还需 \(seconds) 秒").monospacedDigit().foregroundStyle(.secondary)
                }
            } else {
                Text("空闲节点自动领取。暂停后可完成当前这张。").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func counts(_ row: NASRatedQueue.Progress) -> some View {
        let waiting = Text("等待 \(row.waiting)")
        let active = Text("处理中 \(row.active)")
            .foregroundStyle(row.active > 0 ? Color.primary : .secondary)
        let failed = Text("失败 \(row.failed)")
            .foregroundStyle(row.failed > 0 ? Color.orange : .secondary)
        let held = Text("搁置 \(row.held)")
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { waiting; Spacer(); active; Spacer(); failed; Spacer(); held }
            Grid(alignment: .leading) {
                GridRow { waiting; active }
                GridRow { failed; held }
            }
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }

    @ViewBuilder private func workers(_ row: NASRatedQueue.Progress, paused: Bool) -> some View {
        let nodes = row.workers.sorted { $0.active > $1.active }
        let unlisted = row.active - nodes.reduce(0) { $0 + $1.active }
        if unlisted > 0 {
            Text("未列出节点 · 处理中 \(unlisted)").font(.callout)
        } else if nodes.isEmpty {
            Text("尚无计算节点").font(.caption).foregroundStyle(.secondary)
        }
        ForEach(nodes) { worker in
            let name = row.name(of: worker)
            HStack(spacing: 5) {
                Image(systemName: worker.active > 0 ? "cpu.fill" : "cpu").accessibilityHidden(true)
                Text(name).lineLimit(1).truncationMode(.middle).help(name)
                Spacer(minLength: 0)
                Text(worker.status(paused: paused)).layoutPriority(1)
            }
            .font(.callout.monospacedDigit())
            .foregroundStyle(worker.active > 0 ? Color.primary : .secondary)
            .accessibilityElement(children: .combine)
        }
    }

    private func progress(_ row: NASRatedQueue.Progress, paused: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(row.title).fontWeight(.semibold)
                Spacer(minLength: 4)
                Group {
                    if !row.enabled { Text("未启用") }
                    else if row.total == 0 { Text("暂无任务") }
                    else { Text("处理完成 \(row.completed) / \(row.total)") }
                }
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            if row.enabled {
                if row.total > 0 {
                    ProgressView(value: Double(row.completed), total: Double(row.total))
                        .accessibilityLabel(row.title + "进度")
                    counts(row)
                    if let pending = row.originals, let verified = row.originalsVerified {
                        Text("等待原片同步 · 已核验 \(verified) / \(verified + pending) 组")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if let summary = row.outputSummary {
                        Text(summary).font(.caption.monospacedDigit())
                            .foregroundStyle(row.module == .pose && row.outputs != row.completed ? Color.orange : .secondary)
                    }
                }
                workers(row, paused: paused)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !session.message.isEmpty {
                Text(session.message).foregroundStyle(session.needsPairing ? Color.secondary : .orange)
            }
            if session.needsPairing {
                Button("打开设备设置…", action: pair)
            } else if let queue = session.report {
                summary(queue)
                ForEach(queue.modules, id: \.module) { row in
                    Divider()
                    progress(row, paused: queue.paused)
                }
                if let updated = session.updated {
                    HStack {
                        Text("按画面版本统计任务")
                        Spacer()
                        Text("更新于 \(updated.formatted(date: .omitted, time: .standard))").monospacedDigit()
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            } else if session.busy {
                Text("正在读取 NAS 任务…").foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
