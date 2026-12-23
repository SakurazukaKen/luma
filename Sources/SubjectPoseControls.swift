import SwiftUI

struct SubjectPoseControls: View {
    let browser: Browser
    let shot: Shot
    let edit: PeopleEdit
    @Binding var pending: String?
    let sharedEdit: (PeopleEdit) -> Void
    @State private var result: SubjectPose?
    @State private var local: [String]?
    @State private var tags = ""
    @State private var busy = false
    @State private var message = ""
    @State private var stop = StopFlag()

    private var active: Bool {
        guard let editor = browser.peopleEditor else { return false }
        return editor.active && editor.shot.cacheID == shot.cacheID && editor.prior == edit
    }

    private func load() throws {
        let policy = try? browser.currentAnalysisAccess()
        let generation = browser.analysisGeneration
        let directory = browser.db.directory
        guard let policy, policy.allows(shot), SemanticIndex.exists(in: directory) else {
            try show(nil)
            if policy?.allows(shot) != true { message = "副本已排除或授权待核对，仅显示人工标注。" }
            return
        }
        let flag = StopFlag()
        stop = flag
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let work = Result { try SemanticIndex(directory: directory).poseFrame(on: shot, access: policy) }
            DispatchQueue.main.async {
                guard !flag.value, active else { return }
                busy = false
                do {
                    guard generation == browser.analysisGeneration, try browser.currentAnalysisAccess() == policy
                    else { throw fault("授权或图库已变化，请重新打开核对") }
                    try show(work.get())
                } catch {
                    try? show(nil)
                    message = error.localizedDescription
                }
            }
        }
    }

    private func show(_ frame: PoseFrame?) throws {
        let poses = try browser.db.subjectPoses(on: shot, verified: frame)
        guard active, try browser.db.people(on: shot).contains(edit),
              let pose = poses.first(where: { $0.id == edit.id && $0.box == edit.person?.box }) else {
            result = nil
            throw fault("人物已变化，请重新打开核对")
        }
        local = try browser.db.localPoseTags(for: edit)
        result = pose
        tags = pose.tags.joined(separator: "、")
    }

    private func analyze() {
        do {
            let policy = try browser.currentAnalysisAccess()
            let generation = browser.analysisGeneration
            let directory = browser.db.directory
            busy = true
            message = ""
            let flag = StopFlag()
            stop = flag
            DispatchQueue.global(qos: .userInitiated).async {
                let work = Result {
                    try SemanticIndex(directory: directory).analyzePoses(shot, access: policy) {
                        try browser.analysisAllowed(policy, generation, flag)
                    }
                }
                DispatchQueue.main.async {
                    guard !flag.value, active else { return }
                    busy = false
                    do {
                        try work.get()
                        try load()
                    } catch { message = error.localizedDescription }
                }
            }
        } catch { message = error.localizedDescription }
    }

    private func compare() {
        do {
            let access = try browser.currentAnalysisAccess()
            let generation = browser.analysisGeneration
            let directory = browser.db.directory
            guard access.allows(shot), !browser.clearingAnalysis, !browser.transfers.busy,
                  SemanticIndex.exists(in: directory) else { throw fault("请重新核对分析权限和画面") }
            let flag = StopFlag()
            stop = flag
            busy = true
            message = "正在核对实拍画面…"
            DispatchQueue.global(qos: .userInitiated).async {
                let work = Result {
                    try SemanticIndex(directory: directory).poseComparison(on: shot, access: access)
                }
                DispatchQueue.main.async {
                    guard !flag.value, active else { return }
                    busy = false
                    do {
                        guard let parent = browser.window else { throw fault("图库已关闭") }
                        let photo = try PosePhotoBridge(browser: browser, shot: shot, edit: edit, access: access,
                                                       generation: generation, content: .comparison(work.get()))
                        PoseWindow.shared.show(from: parent, db: browser.db, photo: photo)
                    } catch { message = error.localizedDescription }
                }
            }
        } catch { message = error.localizedDescription }
    }

    private var canShare: Bool {
        browser.sharedCheckpoint?.complete == true && browser.copies(of: shot).contains {
            $0.sharedDigests != nil && $0.annotationVersion == edit.person?.frame
        }
    }

    private var labels: [String] {
        (pending ?? tags).components(separatedBy: CharacterSet(charactersIn: "、,，"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func save(_ value: [String]?, sharing: Bool) {
        do {
            guard active, !sharing || canShare else { throw fault("共享画面已变化，请重新核对") }
            let saved = try browser.db.confirmPoseTags(value, for: edit, on: shot, sharing: sharing)
            pending = nil
            if sharing { sharedEdit(saved); return }
            message = value == nil ? "已撤回本机标注。" : "已在本机确认。"
            try load()
            browser.peopleChanged()
        } catch { message = error.localizedDescription }
    }

    private func angle(_ radians: Double?) -> String {
        radians.map { String(format: "%+.0f°", $0 * 180 / .pi) } ?? "未知"
    }

    @ViewBuilder private func details(_ pose: SubjectPose, _ body: PoseDetection) -> some View {
        let face = body.face
        let visible = body.joints.values.filter { $0.visibility == "visible" }.count
        let actions = face?.actions.joined(separator: "、") ?? ""
        Text("模型估计 · " + (pose.model ?? ""))
        Text("可见点 \(visible) / \(PoseDetection.jointNames.count) · 头部偏航 \(angle(face?.yaw)) · 俯仰 \(angle(face?.pitch))")
        Text("推算 · 身体\(body.facing ?? "朝向未知") · 视线\(face?.gaze ?? "未知") · 面部\(actions.isEmpty ? "动作未知" : actions)")
        Text("推算姿势 · " + (body.tags.isEmpty ? "未知" : body.tags.joined(separator: "、")))
        if visible < PoseDetection.jointNames.count || (face?.confidence ?? 0) < 0.7 {
            Text("部分位置或面部信息缺失、可信度低，请核对。低可信姿势不计入偏好。").foregroundStyle(.orange)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("逐人姿势 · 本机分析实验").font(.headline)
            Button(busy ? "正在处理…" : "分析本图所有主体", action: analyze)
                .disabled(busy)
            if let pose = result {
                if let image = pose.visual {
                    Text("实测 · \(image.source.rawValue) · \(image.width) × \(image.height)")
                    if let body = pose.estimate {
                        details(pose, body)
                        Button("实拍对白模 · 实验…", action: compare).disabled(busy)
                    }
                    else { Text("无法唯一定位此人。请核对人物框，或手动确认姿势。").foregroundStyle(.orange) }
                }
                if let local {
                    Text("仅本机 · " + (local.isEmpty ? "否决全部" : local.joined(separator: "、")))
                }
                if let decision = edit.person?.pose {
                    Text("随人物同步 · " + decision.summary)
                }
                TextField("多个姿势用顿号分隔", text: Binding(get: { pending ?? tags }, set: { value in
                    if active { pending = value == tags ? nil : value }
                })).disabled(busy)
                if pending != nil { Button("还原姿势") { pending = nil } }
                HStack {
                    Button(labels.isEmpty ? "本机否决全部" : "仅存本机") { save(labels, sharing: false) }
                    if local != nil { Button("撤回本机") { save(nil, sharing: false) } }
                }.disabled(busy)
                if canShare {
                    HStack {
                        Button(labels.isEmpty ? "共享否决全部" : "确认并同步") { save(labels, sharing: true) }
                        if edit.person?.pose?.tags != nil {
                            Button("撤回共享") { save(nil, sharing: true) }
                        }
                    }.disabled(busy)
                    Text("本机标注优先。确认并同步将用输入内容替换两端标注，仅共享人工标签。")
                        .foregroundStyle(.secondary)
                }
                Text("留空可否决全部推算。撤回后沿用其他人工标注或推算。").foregroundStyle(.secondary)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.orange) }
        }
        .onAppear {
            do { try load() } catch { message = error.localizedDescription }
        }
        .onDisappear { stop.stop() }
    }
}
