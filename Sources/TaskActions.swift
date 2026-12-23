#if LUMA2
import SwiftUI

extension TaskWorkspace {
    func confirmGlobalChange() {
        let held = paused(nil)
        let names = TaskQueue.allCases.filter { paused($0) }.map(\.title)
        let panel = NSAlert()
        panel.messageText = held ? "恢复全部任务？" : "暂停全部任务？"
        let detail = held ? "只解除本机与共享 AI 的全局暂停。" :
            "本机后台任务和所有计算节点停止领单。仍可入队，正在处理的工作会在安全位置暂停。"
        let retained = names.isEmpty ? "" : "\n已单独暂停 · " + names.joined(separator: "、")
        panel.informativeText = detail + "\n评分和人工修改同步不受全局开关影响。单项、队列和节点的独立暂停都会保留。" +
            retained + (shared == nil ? "\nNAS 未连接，本次仅影响本机。" : "")
        panel.addButton(withTitle: held ? "恢复全部" : "暂停全部")
        panel.addButton(withTitle: "取消")
        if panel.runModal() == .alertFirstButtonReturn { perform(held ? .resume : .pause) }
    }

    var message: String { sending ? "正在等待 NAS 确认…" : feedback }
}

struct TaskActions: View {
    @ObservedObject var page: TaskWorkspace
    let queue: TaskQueue
    var item: GalleryTask?

    private func apply(_ action: TaskCommand) {
        if action == .rebuild || action == .clear || (item == nil && action == .rerun) {
            let panel = NSAlert()
            let label = action == .clear ? "删除分析成果" : action == .rebuild ? "重建分析" : "重新分析"
            panel.messageText = label + "？"
            let name = item?.photo.flatMap { page.browser?.combined.copies($0).first?.main } ?? item?.frame ?? "当前队列已完成项"
            panel.informativeText = queue.title + " · " + name + "\n" + (action == .rerun ?
                "继续使用原有成果，计算成功后替换。" :
                "将移除共享图库中该画面的已有分析成果，保留原片和评分。" + (action == .rebuild ? "随后重新排队。" : "此操作无法撤销。"))
            panel.addButton(withTitle: "取消")
            panel.addButton(withTitle: label)
            guard panel.runModal() == .alertSecondButtonReturn else { return }
        }
        page.perform(action, queue: queue, item: item)
    }

    var body: some View {
        let held = page.paused(queue, item: item)
        let items = item.map { [$0] } ?? page.overview.queues[queue] ?? []
        let analysis = queue.category == .analysis && queue != .cluster
        let transferable = queue.category == .files
        let pending = item == nil || (item?.state != .completed && item?.state.issue == false)
        let pausable = item == nil ? ![.metadata, .rebuild].contains(queue) :
            (queue.category == .analysis && item?.frame != nil) || transferable || item?.id.hasPrefix("rating:") == true
        if (pausable && pending) || items.contains(where: { ($0.state == .completed && queue != .cluster) || $0.state == .failed }) || held {
            Menu {
                if (pausable && pending) || held {
                    Button((held ? "恢复" : "暂停") + (item == nil ? "队列" : "此项")) {
                        apply(held ? .resume : .pause)
                    }
                }
                if items.contains(where: { $0.state == .failed }) {
                    Button(item == nil ? "重试失败项" : "重试此项") { apply(.retry) }
                }
                if analysis {
                    if item == nil, let module = NASDispatch.Module(rawValue: queue.rawValue) {
                        Button("提前执行等待项") { page.browser?.runWaitingEarly(module) }
                    }
                    if item == nil || item?.state == .held { Button("补齐缺项") { apply(.missing) } }
                    if items.contains(where: { $0.early }) {
                        Button("取消待执行请求") { apply(.cancel) }
                    }
                    if items.contains(where: { $0.state == .completed }) {
                        Button("重新分析…") { apply(.rerun) }
                    }
                }
                if queue != .cluster && items.contains(where: { $0.state == .completed }) {
                    Button("清除完成历史") { apply(.history) }
                }
                if analysis && item?.state == .completed {
                    Menu("高级操作") {
                        Button("重建分析…") { apply(.rebuild) }
                        Button("删除分析成果…", role: .destructive) { apply(.clear) }
                    }
                }
            } label: {
                Image(systemName: held ? "pause.circle.fill" : "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel(queue.title + (item == nil ? "队列操作" : "单项操作"))
            .disabled(page.sending)
        }
    }
}
#endif
