#if LUMA2
import SwiftUI

extension Browser {
    // Capture the selection at the click. Navigation can change while the
    // primary and paired JPEG are being identified on the background queue.
    func runEarly(_ photos: [Shot], module: NASDispatch.Module, cancel: Bool = false) {
        guard (1...NASDispatch.limit).contains(photos.count) else { toast("请选择 1 至 100 组照片"); return }
        requestEarly(photos: photos, module: module.rawValue, cancel: cancel)
    }

    func runWaitingEarly(_ module: NASDispatch.Module? = nil, cancel: Bool = false) {
        requestEarly(photos: [], module: module?.rawValue ?? "all", cancel: cancel)
    }

    private func requestEarly(photos: [Shot], module: String, cancel: Bool) {
        guard !singlePhoto, !root.isEmpty, sharedCheckpoint?.revoked != true else {
            toast("请先连接配对图库")
            return
        }
        let path = root, peer = ratingPeer, read = analysisAccessReader(), snapshot = RatingSnapshot(db)
        let managed = Set(mac.managedPhotos.map(\.id))
        let exclusions = effectiveExclusions
        if !cancel && photos.contains(where: { $0.sharedRevision == nil && exclusions.excludesAutomatic($0, into: path) }) {
            toast("所选照片已排除自动传输，不能提前上传原片")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let access = try read()
                guard let device = try peer(), device.serviceID == access.shared?.service,
                      access.shared?.root == path, let token = access.token else { throw DeviceFailure.identity }
                var fields: [String: Any] = ["module": module, "token": token]
                if cancel { fields["cancel"] = true }
                if !photos.isEmpty {
                    let selected = try photos.map { photo -> Shot in
                        guard access.allows(photo), photo.sharedRevision != nil || managed.contains(photo.id) else {
                            throw fault("照片不在可分析的图库范围内")
                        }
                        return try photo.identifiedForAction(previous: snapshot)
                    }
                    fields["frames"] = try db.owner { () throws -> [String] in
                        guard root == path, !singlePhoto else { throw SharedResultFailure.changed }
                        let latest = try currentAnalysisAccess()
                        guard latest.token == token else { throw SharedResultFailure.changed }
                        let frames = try selected.map { photo -> String in
                            if !cancel && photo.sharedRevision == nil &&
                                effectiveExclusions.excludesAutomatic(photo, into: path, catalogDate: mac.catalogData[photo.id]?.main(photo)?.date) {
                                throw fault("所选照片已排除自动传输，不能提前上传原片")
                            }
                            guard latest.allows(photo), db.identities.corrections.sharedDigest(photo) != nil,
                                  let frame = photo.frameVersion else { throw SharedResultFailure.inventory }
                            return frame
                        }
                        try db.index(selected.filter { managed.contains($0.id) }, receipts: photoReceipts(transfers.jobs))
                        return Array(Set(frames)).sorted()
                    }
                }
                guard try peer()?.pairingID == device.pairingID else { throw DeviceFailure.identity }
                let reply = try device.call("jobs.early", fields)
                if reply["state"] as? String == "unavailable" {
                    throw fault("所选照片的画面版本、AI 排除或文件格式不允许分析")
                }
                try SharedResultFailure.requireOK(reply)
                DispatchQueue.main.async { [self] in
                    guard root == path else { return }
                    let count = (reply["changed"] as? Int).map { " · \($0) 项" } ?? ""
                    toast((cancel ? "已撤销提前执行" : "已请求提前执行，仍需核验原片并满足运行条件") + count)
                    (workspace?.tool as? TaskWorkspace)?.refresh()
                    if checkingProtection { pendingRatingCheck = true }
                    else { pollPairedLibrary() }
                }
            } catch { DispatchQueue.main.async { [self] in toast(error.localizedDescription) } }
        }
    }
}

private final class EarlySelection: ObservableObject {
    @Published var module = NASDispatch.Module.pose
    @Published var scope = 0
}

private struct EarlyOptions: View {
    @ObservedObject var selection: EarlySelection
    let current: Shot?
    let selected: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("范围", selection: $selection.scope) {
                if let current { Text("当前照片 · \(current.main)").tag(0) }
                if selected > 0 { Text("勾选的 \(selected) 组照片").tag(1) }
                Text("指定模块的选片等待项").tag(2)
                Text("全部选片等待项").tag(3)
            }
            Picker("分析模块", selection: $selection.module) {
                Text("SAM 白模").tag(NASDispatch.Module.pose)
                Text("Gemma 2 · 560").tag(NASDispatch.Module.gemma)
                Text("人脸识别").tag(NASDispatch.Module.face)
            }.disabled(selection.scope == 3)
            Text(selection.scope >= 2 ? "只处理当前选片等待项，后续新增的任务仍需等待。" : "一次最多可选择 100 组照片。")
                .font(.caption).foregroundStyle(.secondary)
        }.frame(width: 360, height: 98)
    }
}

extension Browser {
    func showEarlyAnalysis() {
        let selection = EarlySelection()
        let photo = current
        let photos = batchSelection
        selection.scope = !photos.isEmpty ? 1 : photo != nil ? 0 : 2
        let panel = NSAlert()
        panel.messageText = "提前执行分析"
        panel.informativeText = "仅跳过选片等待。所选照片缺少 NAS 原片时先上传并核验，保留本机原片。暂停和 AI 排除仍生效。"
        let options = NSHostingView(rootView: EarlyOptions(selection: selection, current: photo, selected: photos.count))
        options.setFrameSize(options.fittingSize)
        panel.accessoryView = options
        panel.addButton(withTitle: "提前执行")
        panel.addButton(withTitle: "取消")
        panel.addButton(withTitle: "撤销提前执行")
        let result = panel.runModal()
        guard result == .alertFirstButtonReturn || result == .alertThirdButtonReturn else { return }
        let cancel = result == .alertThirdButtonReturn
        switch selection.scope {
        case 0: if let photo { runEarly([photo], module: selection.module, cancel: cancel) }
        case 1: runEarly(photos, module: selection.module, cancel: cancel)
        case 2: runWaitingEarly(selection.module, cancel: cancel)
        case 3: runWaitingEarly(cancel: cancel)
        default: break
        }
    }
}
#endif
