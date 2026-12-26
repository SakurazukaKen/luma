import AppKit

extension Browser {
    func saveCorrection(_ message: String, work: () throws -> Void) {
        do {
            try work()
            toast(message)
        } catch { alert("未更改关联", error.localizedDescription) }
    }

    func showEvidence(_ shot: Shot) {
        guard let digest = shot.evidence?.digest else { return }
        let identity = db.identity(shot)
        let panel = NSAlert()
        panel.messageText = "关联依据与历史"
        panel.informativeText = "同一主照片 SHA-256 默认合并。人工拆分优先于相同摘要，仅在本机生效。"
        var lines = ["照片身份   " + identity, "主照片 SHA-256   " + digest]
        for s in copies(of: shot) {
            lines.append("\n" + s.path(s.main))
            if let jpg = s.pairedDigest { lines.append("配对 JPG SHA-256   " + jpg) }
            if let reason = reviewReason(s) { lines.append("待复核 · " + reason) }
        }
        lines.append("\n纠正记录 · 最新在前")
        let library = photoSetLibraryID
        let legacy = db.identities.corrections.allowsLegacyLinks(in: library)
        for event in db.identities.corrections.events.reversed() {
            if let owner = event.library, owner != library { continue }
            let detail: String
            switch event.action {
            case .link(let edit, let source, let path):
                guard event.library != nil || legacy, edit == identity || source == identity else { continue }
                detail = "关联成片 → " + path
            case .unlink(let edit, let source):
                guard event.library != nil || legacy, edit == identity || source == identity else { continue }
                detail = "解除成片关联"
            default:
                guard event.copy.digest == digest else { continue }
                switch event.action {
                case .split(let key): detail = "拆分为 " + key
                case .undo(let key): detail = "撤销拆分 " + key
                case .replaced(let previous, let version):
                    detail = "重配 JPG · 原摘要 " + (previous ?? "无记录") + "\n新画面 " + version
                case .reviewed(let version, let reason): detail = "已复核 · " + reason + "\n画面 " + version
                default: continue
                }
            }
            lines.append("\n" + event.date.formatted() + "   " + detail + "\n" + event.copy.path)
        }
        let scroll = NSScrollView(frame: R(x: 0, y: 0, width: 520, height: 300))
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        text.font = .systemFont(ofSize: 12)
        text.string = lines.joined(separator: "\n")
        scroll.documentView = text
        panel.accessoryView = scroll
        panel.runModal()
    }

    func reviewPair(_ shot: Shot) {
        guard let raw = shot.raw, let reason = reviewReason(shot), shot.frameVersion != nil else { return }
        let dialog = NSAlert()
        dialog.messageText = reason + " · 请核对画面"
        dialog.informativeText = "正在核验原片…"
        dialog.addButton(withTitle: "稍后复核")
        let accept = dialog.addButton(withTitle: "已核对")
        accept.isEnabled = false
        let names = [raw, shot.jpg].compactMap { $0 }
        let views = names.map { _ in NSImageView() }
        for view in views {
            view.imageScaling = .scaleProportionallyUpOrDown
            view.widthAnchor.constraint(equalToConstant: 300).isActive = true
            view.heightAnchor.constraint(equalToConstant: 240).isActive = true
        }
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.setFrameSize(stack.fittingSize)
        dialog.accessoryView = stack
        DispatchQueue.global(qos: .userInitiated).async {
            let photos = names.compactMap { name -> CGImage? in
                let url = file(shot.path(name))
                let expected = name == raw ? shot.evidence?.digest : shot.pairedDigest
                guard let before = try? FileStamp.read(url), let expected,
                      (try? streamHash(url).base64EncodedString()) == expected,
                      let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1200
                      ] as CFDictionary), (try? FileStamp.read(url)) == before else { return nil }
                return image
            }
            DispatchQueue.main.async {
                guard photos.count == views.count else {
                    dialog.informativeText = "原片已变化或不可读，请连接来源并刷新。"
                    return
                }
                for (view, image) in zip(views, photos) { view.image = NSImage(cgImage: image, size: .zero) }
                dialog.informativeText = names.joined(separator: "    ·    ") + "\n仅确认当前画面版本，不转移旧坐标。"
                accept.isEnabled = true
            }
        }
        guard dialog.runModal() == .alertSecondButtonReturn else { return }
        saveCorrection("已核对当前画面") { try confirmPair(shot) }
    }
}
