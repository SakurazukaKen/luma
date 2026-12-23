#if LUMA2
import SwiftUI

struct PathPlanView: View {
    @ObservedObject var preview: PathPreview
    private var batch: PathBatch? { preview.history.first { $0.id == preview.selectedBatch } ?? preview.history.first }
    let close: () -> Void

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "选择扫描范围"
        if panel.runModal() == .OK, let url = panel.url { preview.scope = .folder(url) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button(action: close) { Label("系统维护", systemImage: "chevron.left") }
                Text("路径整理").font(.title2.bold())
                Spacer()
                Text("扫描只生成建议，原文件保持不变。").foregroundStyle(.secondary)
            }
            HStack {
                Picker("扫描范围", selection: $preview.scope) {
                    Text("Mac 图库").tag(PathScope.mac)
                    Text("NAS 图库").tag(PathScope.nas)
                    Text("全部受管理图库").tag(PathScope.all)
                    if case .folder(let url) = preview.scope { Text(url.lastPathComponent).tag(preview.scope) }
                }.frame(width: 245).disabled(preview.running)
                Button("指定文件夹…", action: choose).disabled(preview.running)
                Spacer()
                if preview.running {
                    ProgressView().controlSize(.small)
                    Button(preview.executing ? "暂停整理" : "停止扫描") { preview.cancel() }
                } else if preview.scope == .nas {
                    Button("打开 NAS Web") { preview.openNAS() }.buttonStyle(.borderedProminent)
                } else {
                    Button("扫描预览") {
                        preview.start(preview.scope, options: VideoArchive(timeZone: TimeZone(identifier: preview.zone), fallbackDay: preview.fallback))
                    }.buttonStyle(.borderedProminent).disabled(!preview.fallback.isEmpty && canonicalDate(preview.fallback) != preview.fallback)
                }
            }
            if case .folder(let url) = preview.scope { Text(url.path).textSelection(.enabled) }
            else if preview.scope != .nas { Text("包含旧版“图片”目录下的 Luma 和 Luma 2 文件夹。").foregroundStyle(.secondary) }
            if preview.scope == .nas {
                Text("在「任务 → 路径整理」中提交。NAS 在原盘改名，关闭 Mac 后仍会继续。")
            } else {
                HStack {
                    Picker("仅 UTC 视频的拍摄时区", selection: $preview.zone) {
                        Text("未指定").tag("")
                        ForEach(["UTC"] + TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" }, id: \.self) { Text($0) }
                    }.frame(maxWidth: 380)
                    Text("缺时间时批量指定归档日")
                    TextField("YYYY-MM-DD", text: $preview.fallback).frame(width: 120)
                }.disabled(preview.running)
            }
            if preview.scope != .nas && (preview.scope == .all || preview.notice.contains("NAS Web")) {
                HStack {
                    Text("共享目录由 NAS 在原盘整理。").foregroundStyle(.secondary)
                    Button("打开 NAS Web") { preview.openNAS() }
                }
            }
            Divider()
            if preview.executing, let p = preview.progress {
                ProgressView(p.summary, value: Double(p.processed), total: Double(max(1, p.total)))
            }
            if let batch, !preview.executing {
                HStack {
                    Picker("整理记录", selection: Binding(get: { batch.id }, set: { preview.selectedBatch = $0 })) {
                        ForEach(preview.history) { Text($0.summary).tag($0.id) }
                    }
                    Button("继续") { preview.resume(batch) }.disabled(!batch.canResume)
                    Button("撤销本批") { preview.undo(batch) }.disabled(!batch.canUndo)
                }.disabled(preview.running)
                let issues = batch.moves.filter { $0.issue != nil }
                if !issues.isEmpty {
                    DisclosureGroup("待核对 \(issues.count) 组") {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(issues, id: \.token) { move in
                                    Text(move.issue?.contains("跨越排除规则") == true
                                        ? "旧批次未迁移文件夹保护规则。请重新扫描，可按原有 AI 或保留副本设置整理。"
                                        : move.issue ?? "").foregroundStyle(.orange)
                                    Text(move.shot.folder + "/" + move.shot.main + " → " + move.destination.path)
                                        .font(.caption).textSelection(.enabled)
                                }
                            }
                        }.frame(maxHeight: 180)
                    }
                }
            }
            if !preview.notice.isEmpty { Text(preview.notice).lineLimit(2).foregroundStyle(.orange) }
            HStack {
                Picker("分类", selection: $preview.filter) {
                    Text("全部").tag(PathSuggestion.Category?.none)
                    ForEach(PathSuggestion.Category.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                }.frame(width: 210)
                Text("共 \(preview.visible.count) 项 · 已选 \(preview.selected.count)").monospacedDigit()
                Spacer()
                Button(preview.filter == nil ? "选择全部安全项" : "选择本类安全项") { preview.selectSafe() }
                Button("清空选择") { preview.clearSelection() }.disabled(preview.selected.isEmpty)
                Button("整理所选项") { preview.execute() }
                    .buttonStyle(.borderedProminent).disabled(preview.selected.isEmpty)
            }.disabled(preview.running)
            List(preview.visible) { item in
                HStack(alignment: .top, spacing: 12) {
                    Toggle(item.category.rawValue, isOn: Binding(
                        get: { preview.selected.contains(item.id) },
                        set: { preview.set(item, selected: $0) }
                    )).toggleStyle(.checkbox).disabled(!item.safe).frame(width: 142, alignment: .leading)
                    VStack(alignment: .leading, spacing: 5) {
                        if let rules = item.rules { Text("随组保留 · " + rules.label).foregroundStyle(.orange) }
                        let targets = item.targets
                        ForEach(item.files.indices, id: \.self) { index in
                            Text(item.files[index].path)
                            if targets.indices.contains(index) {
                                Text("→ " + targets[index].path).foregroundStyle(.secondary)
                            }
                        }
                    }.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }.padding(.vertical, 6)
            }.disabled(preview.running)
        }.padding(24)
    }
}
#endif
