#if LUMA2
import SwiftUI

struct ComputeRouting: Decodable {
    struct Node: Identifiable, Decodable {
        let id, name: String
        let models: [TaskQueue]
        let online, paused: Bool
        let pressures: [String]
        let seen, seconds: Double?
        let recent: Int

        var status: String {
            let reasons = ["manual": "本机暂停", "game": "游戏中", "battery": "电池供电",
                           "editing": "正在选片", "foreground": "前台忙碌", "unavailable": "不可用"]
            var labels = [online ? "在线" : "离线"]
            if paused { labels.append("接单已暂停") }
            labels += pressures.map { reasons[$0] ?? "忙碌" }
            return labels.joined(separator: " · ")
        }
    }

    let modules: [TaskQueue]
    let preferred: [String: String]
    let nodes: [Node]

    func name(_ node: Node) -> String {
        dispatchNodeName(node.name, id: node.id, matching: nodes.filter { $0.name == node.name }.map(\.id))
    }
}

struct ComputeNodes: View {
    @ObservedObject var page: TaskWorkspace

    private func model(_ module: TaskQueue) -> String {
        switch module {
        case .pose: return "SAM 3D Body"
        case .gemma: return "EmbeddingGemma 2 · 560"
        case .face: return "SCRFD · LVFace"
        default: return module.title
        }
    }

    private func preferences(_ report: ComputeRouting) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("优先节点").font(.headline)
            ForEach(report.modules, id: \.self) { module in
                let current = report.preferred[module.rawValue] ?? ""
                HStack {
                    Label(module.title, systemImage: module.icon)
                    Spacer()
                    Picker(module.title, selection: Binding(get: { current }, set: {
                        page.prefer($0.isEmpty ? nil : $0, for: module)
                    })) {
                        Text("自动调度").tag("")
                        ForEach(report.nodes.filter { $0.id == current || $0.models.contains(module) }) { node in
                            Text(report.name(node)).tag(node.id)
                                .disabled(!node.online || !node.models.contains(module))
                        }
                    }.labelsHidden().frame(maxWidth: 280).disabled(page.sending)
                }
            }
            Text("优先节点忙碌、离线、暂停或不兼容时，其他兼容节点可接手。指定给单个节点的任务保留原指派。")
                .font(.callout).foregroundStyle(.secondary)
        }
        .padding(16).background(Color(nsColor: panelColor), in: RoundedRectangle(cornerRadius: 12))
    }

    private func card(_ node: ComputeRouting.Node, report: ComputeRouting) -> some View {
        let active = page.current(on: node)
        let models = node.models.map(model).joined(separator: "、")
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Circle().fill(node.online ? Color.green : .secondary).frame(width: 8, height: 8)
                Text(report.name(node)).font(.headline).lineLimit(1).truncationMode(.middle).help(node.id)
                Text(node.status).foregroundStyle(.secondary)
                Spacer()
                Button(node.paused ? "恢复接单" : "暂停接单") { page.setPaused(!node.paused, node: node) }
                    .disabled(page.sending)
                    .help("仅影响此节点的新任务，当前照片可继续完成")
            }
            Text(models.isEmpty ? "尚未报告可用模型" : (node.online ? "支持模型 · " : "上次报告 · ") + models)
            if active.isEmpty {
                Text("当前无任务").foregroundStyle(.secondary)
            } else {
                ForEach(active) { task in
                    let name = task.photo.flatMap { page.browser?.combined.copies($0).first?.main }
                    HStack {
                        Text(task.queue.title)
                        Text(name ?? task.frame ?? "未知照片").lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(task.detail)
                    }
                }
            }
            Divider()
            HStack {
                Text("近 24 小时完成 \(node.recent) 项")
                if let seconds = node.seconds {
                    Text("平均每项 \(seconds, specifier: "%.2f") 秒")
                }
                Spacer()
                if let seen = node.seen {
                    Text("最后在线 " + Date(timeIntervalSince1970: seen).formatted(date: .abbreviated, time: .standard))
                } else {
                    Text("尚未上线")
                }
            }.font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(16).background(Color(nsColor: panelColor), in: RoundedRectangle(cornerRadius: 12))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Button(action: page.showOverview) { Label("返回总览", systemImage: "chevron.left") }
                    Text("计算节点").font(.title2.bold())
                    Spacer()
                    Button("设备设置…") { page.browser?.settings(tab: 4) }
                    Button("刷新", action: page.refresh).disabled(page.sending)
                }
                Text("共享图库与计算节点独立配对。添加本机请在设备设置中选择「空闲计算节点」。")
                    .foregroundStyle(.secondary)
                if !page.message.isEmpty { Text(page.message) }
                if let report = page.shared?.routing {
                    preferences(report)
                    if report.nodes.isEmpty { Text("尚未配对计算节点") }
                    ForEach(report.nodes) { node in card(node, report: report) }
                } else {
                    Text(page.shared == nil ? page.connection : "NAS 暂不支持节点管理")
                }
            }.padding(24)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: bg))
    }
}
#endif
