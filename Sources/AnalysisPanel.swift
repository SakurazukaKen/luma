import AppKit

extension Browser {
    func previewAnalysis() {
        guard let selected = current else { toast("请先选择一张照片"); return }
        do {
            let access = try currentAnalysisAccess()
            let choices = copies(of: selected)
            let locations = NSPopUpButton(frame: R(x: 0, y: 0, width: 475, height: 27))
            locations.autoenablesItems = false
            for shot in choices {
                let allowed = access.allows(shot)
                locations.addItem(withTitle: (allowed ? "" : "AI 已排除 · ") + shot.path(shot.jpg ?? shot.main))
                locations.lastItem?.isEnabled = allowed
                locations.lastItem?.toolTip = shot.folder
            }
            guard let first = choices.firstIndex(where: { access.allows($0) }) else {
                alert("这些副本均已排除 AI", "在「图库 → AI 排除文件夹」中核对目录。")
                return
            }
            let start = choices.firstIndex(where: { $0.id == selected.id && access.allows($0) })
            locations.selectItem(at: start ?? first)
            let panel = NSAlert()
            panel.messageText = "选择分析输入所在目录"
            panel.informativeText = "仅读取所选副本。有配对 JPG 时只分析 JPG。单独的 RAW 优先使用内嵌预览，预览过小时解码原片。"
            panel.accessoryView = locations
            panel.addButton(withTitle: "预览")
            panel.addButton(withTitle: "取消")
            guard panel.runModal() == .alertFirstButtonReturn, choices.indices.contains(locations.indexOfSelectedItem) else { return }
            let shot = choices[locations.indexOfSelectedItem]
            let policy = try currentAnalysisAccess()
            let generation = analysisGeneration
            toast("正在读取分析画面…")
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try policy.input(shot) }
                DispatchQueue.main.async { [self] in
                    do {
                        let input = try result.get()
                        guard generation == analysisGeneration, try currentAnalysisAccess() == policy else {
                            throw fault("AI 排除范围已变化，请重新选择")
                        }
                        let previous = try input.record(for: shot, in: db.directory.appendingPathComponent("AnalysisVersions"))
                        let version = input.version
                        let view = NSImageView(frame: R(x: 0, y: 0, width: 475, height: 310))
                        view.image = NSImage(cgImage: input.image, size: .zero)
                        view.imageScaling = .scaleProportionallyUpOrDown
                        let preview = NSAlert()
                        preview.messageText = "分析输入 · " + version.source.rawValue
                        preview.informativeText = """
                            \(shot.path(input.fileName))
                            \(version.width) × \(version.height) · 已校正方向 · \(version.preprocessing)
                            画面摘要  \(version.digest.prefix(16))
                            """
                        if let previous, previous != version {
                            preview.informativeText += "\n画面版本已更新，旧坐标已失效。请重新核对人物绑定。"
                        }
                        preview.accessoryView = view
                        preview.addButton(withTitle: "关闭")
                        preview.runModal()
                    } catch { alert("无法预览分析输入", error.localizedDescription) }
                }
            }
        } catch { alert("无法读取 AI 排除范围", error.localizedDescription) }
    }
}
