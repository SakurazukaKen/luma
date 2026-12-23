import SwiftUI
import UniformTypeIdentifiers

final class CatalogPanel: ObservableObject {
    @Published var review: CatalogReview
    init(_ review: CatalogReview) { self.review = review }

    var dialog: NSAlert {
        let dialog = NSAlert()
        dialog.messageText = "Lightroom 主照片 · 首次评分核对"
        dialog.informativeText = "仅更新本机评分库。相同值和单侧正星会合并，未选择的冲突与清除保留待核对。不会写入 Lightroom。"
        let host = NSHostingView(rootView: CatalogDifferences(panel: self))
        host.setFrameSize(host.fittingSize)
        dialog.accessoryView = host
        dialog.addButton(withTitle: "取消")
        dialog.addButton(withTitle: "合并到 Luma")
        return dialog
    }
}

private struct CatalogDifferences: View {
    @ObservedObject var panel: CatalogPanel
    @State private var filter: CatalogRow.Status?
    @State private var query = ""

    private func label(_ stars: Int?) -> String {
        guard let stars else { return "未知" }
        return stars > 0 ? "\(stars) 星" : "未评分"
    }

    var body: some View {
        let review = panel.review
        let counts = review.rows.reduce(into: [CatalogRow.Status: Int]()) { $0[$1.status, default: 0] += 1 }
        VStack(alignment: .leading, spacing: 10) {
            Text(review.catalog.path).lineLimit(1).truncationMode(.middle).help(review.catalog.path)
            HStack {
                TextField("搜索文件名或路径", text: $query)
                Picker("范围", selection: $filter) {
                    Text("全部 · \(review.rows.count)").tag(CatalogRow.Status?.none)
                    ForEach(CatalogRow.Status.allCases, id: \.self) { status in
                        Text("\(status.rawValue) · \(counts[status, default: 0])").tag(Optional(status))
                    }
                }.frame(width: 270)
            }
            HStack {
                Text("全部正星冲突 · \(counts[.conflict, default: 0])")
                Button("选 Luma") { panel.review.chooseConflicts(.luma) }
                Button("选 Lightroom") { panel.review.chooseConflicts(.lightroom) }
                Button("选最高分") { panel.review.chooseConflicts(.highest) }
                Spacer()
                Text("待逐张核对清除 · \(counts[.clear, default: 0])")
            }
            List(review.rows.filter {
                (filter == nil || $0.status == filter) && (query.isEmpty || $0.path.localizedCaseInsensitiveContains(query))
            }) { row in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.path).lineLimit(1).truncationMode(.middle).help(row.path)
                        let local = row.local?.conflict == nil ? label(row.local?.stars) : "冲突"
                        Text("Luma \(local)    Lightroom \(label(row.lightroom))    ·    \(row.status.rawValue)")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if row.status == .clear || row.status == .conflict {
                        Picker("合并选择", selection: Binding(
                            get: { panel.review.choices[row.id] },
                            set: { panel.review.choose($0, for: row) }
                        )) {
                            Text("稍后核对").tag(CatalogReview.Choice?.none)
                            Text("Luma · \(label(row.local?.stars))").tag(Optional(CatalogReview.Choice.luma))
                            Text("Lightroom · \(label(row.lightroom))").tag(Optional(CatalogReview.Choice.lightroom))
                            if row.status == .conflict {
                                Text("最高分").tag(Optional(CatalogReview.Choice.highest))
                            }
                        }.labelsHidden().frame(width: 160)
                    }
                }.padding(.vertical, 3)
            }
        }.frame(width: 660, height: 370)
    }
}

extension Browser {
    func reviewCatalogRatings() {
        guard !catalogSync.running else { toast("请等待本次评分同步结束"); return }
        let picker = NSOpenPanel()
        picker.title = "指定 Lightroom 评分目录"
        picker.prompt = "指定并核对"
        picker.allowedContentTypes = [UTType(filenameExtension: "lrcat") ?? .data]
        let previous = Lightroom.selectedCatalog()
        picker.directoryURL = previous?.deletingLastPathComponent()
        guard picker.runModal() == .OK, let url = picker.url, ext(url.path) == "lrcat" else { return }
        loadMac(catalog: url, reviewCatalog: true) { [self] in
            var accepted = false
            defer {
                if !accepted && url != previous { loadMac(catalog: previous) }
            }
            do {
                let panel = try CatalogPanel(catalogReview())
                guard panel.dialog.runModal() == .alertSecondButtonReturn else { return }
                try acceptCatalog(panel.review)
                Lightroom.selectCatalog(url)
                accepted = true
                toast("首次评分核对已完成 · 双向同步" + catalogSync.mode.rawValue)
            } catch { alert("评分未合并", error.localizedDescription) }
        }
    }
}
