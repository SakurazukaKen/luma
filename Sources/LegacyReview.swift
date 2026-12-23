import SwiftUI

private struct LegacyRatingList: View {
    let rows: [(key: String, value: Int)]
    let select: (String?) -> Void
    @State private var query = ""
    @State private var selection: String?

    var body: some View {
        VStack {
            TextField("搜索旧路径或文件主名", text: $query)
                .onChange(of: query) { _, _ in selection = nil }
            List(rows.filter { query.isEmpty || $0.key.localizedCaseInsensitiveContains(query) },
                 id: \.key, selection: $selection) { row in
                HStack(alignment: .top) {
                    Text("\(row.value) 星").bold()
                    Text(row.key).fixedSize(horizontal: false, vertical: true)
                }
            }
            .onChange(of: selection) { _, id in select(id) }
        }
        .frame(width: 520, height: 280)
    }
}

extension Browser {
    func reviewLegacyRatings() {
        let pending = db.legacy.unmatched
        if !pending.isEmpty, let current, current.needsIdentity {
            withIdentified([current]) { [weak self] _ in self?.reviewLegacyRatings() }
            return
        }
        let shot = current
        let dialog = NSAlert()
        dialog.messageText = "未匹配旧评分 · \(pending.count) 条"
        dialog.addButton(withTitle: "取消")
        let apply = dialog.addButton(withTitle: "关联到当前照片")
        apply.isEnabled = false
        if let shot, shot.evidence != nil {
            dialog.informativeText = "仅在确认是同一张照片后关联。当前照片及其副本将共享评分。\n" + shot.path(shot.main)
        } else {
            dialog.informativeText = "请先在图库选中可确认身份的照片，再关联旧评分。"
        }
        var selected: String?
        let picker = LegacyRatingList(rows: pending.sorted { $0.key < $1.key }) { [weak apply] id in
            selected = id
            apply?.isEnabled = id != nil && shot?.evidence != nil
        }
        let host = NSHostingView(rootView: picker)
        host.setFrameSize(host.fittingSize)
        dialog.accessoryView = host
        guard dialog.runModal() == .alertSecondButtonReturn, let selected, let shot else { return }
        do {
            try matchLegacyRating(selected, to: shot)
            toast(db.conflict(shot) == nil ? "已关联旧评分" : "评分冲突，请核对各位置原值后重新打分")
        } catch { alert("旧评分未关联", error.localizedDescription) }
    }
}
