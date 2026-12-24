import SwiftUI

private struct FacePortrait: View {
    let browser: Browser
    let member: FaceMember
    @Binding var ready: Bool
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            else { Text("核验画面").foregroundStyle(.secondary) }
        }.frame(width: 110, height: 100).task(id: member.id) {
            image = nil
            ready = false
            guard let access = try? browser.currentAnalysisAccess(), access.allows(member.shot) else { return }
            let generation = browser.analysisGeneration
            let directory = browser.db.directory
            let crop = await Task.detached { [member] () -> CGImage? in
                guard let index = try? SemanticIndex(directory: directory),
                      let frame = try? index.faceFrame(on: member.shot, access: access),
                      frame.detections.contains(member.detection),
                      let input = try? access.verifiedInput(member.shot), frame.visual == input.version else { return nil }
                guard let box = NormalizedBox(member.detection.box) else { return nil }
                let rect = box.pixels(width: input.image.width, height: input.image.height)
                guard let face = input.image.cropping(to: rect.insetBy(dx: -rect.width * 0.2, dy: -rect.height * 0.2))
                else { return nil }
                // A direct crop retains the entire decoded photo for every visible row.
                let scale = 220.0 / Double(max(face.width, face.height))
                let width = max(1, Int(Double(face.width) * scale)), height = max(1, Int(Double(face.height) * scale))
                guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                ctx.draw(face, in: CGRect(x: 0, y: 0, width: width, height: height))
                return ctx.makeImage()
            }.value
            guard !Task.isCancelled, generation == browser.analysisGeneration,
                  (try? browser.currentAnalysisAccess()) == access else { return }
            image = crop
            ready = crop != nil
        }
    }
}

private struct FaceRow: View {
    let browser: Browser
    let group: FaceGroup
    let member: FaceMember
    @Binding var selected: Bool
    let note: String?
    let canConfirm: Bool
    let confirm: () -> Void
    let edit: () -> Void
    @State private var ready = false

    var body: some View {
        HStack {
            Toggle("选择", isOn: $selected).labelsHidden().disabled(!ready)
            FacePortrait(browser: browser, member: member, ready: $ready)
            VStack(alignment: .leading, spacing: 6) {
                Text(member.shot.main).bold().lineLimit(1)
                Text(member.shot.date + " · " + member.shot.folder).lineLimit(1).truncationMode(.middle)
                let score = member.detection.similarity(group.anchor.detection)
                let label = member.id == group.id ? "代表图" : String(format: "候选 · 相似度 %.3f", score)
                if let note { Text(note).foregroundStyle(.orange) }
                Text(label + String(format: " · 检测分 %.3f", member.detection.confidence))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("查看原图", action: edit)
            Button("仅确认此人", action: confirm).disabled(!ready || !canConfirm)
        }
    }
}

private struct FaceSampleRow: View {
    let browser: Browser
    let member: FaceMember
    let name: String
    let enabled: Bool
    let change: () -> Void
    let edit: () -> Void
    @State private var ready = false

    var body: some View {
        HStack {
            FacePortrait(browser: browser, member: member, ready: $ready)
            VStack(alignment: .leading) {
                Text(name).bold()
                Text(member.shot.main).lineLimit(1)
                Text(member.edit?.person?.session ?? "").foregroundStyle(.secondary)
                if let issue = member.qualityIssue { Text(issue).foregroundStyle(.orange) }
            }
            Spacer()
            Button("查看原图", action: edit)
            Button(enabled ? "移除样本" : "添加样本…", action: change)
                .disabled(!enabled && (!ready || !member.clear))
        }
    }
}

struct FaceCandidateRow: View {
    let browser: Browser
    let candidate: FaceCandidate
    let name: String
    let edit: () -> Void
    let confirm: () -> Void
    let reject: () -> Void
    @State private var ready = false
    @State private var sampleReady = false

    var body: some View {
        HStack {
            FacePortrait(browser: browser, member: candidate.member, ready: $ready)
            FacePortrait(browser: browser, member: candidate.sample, ready: $sampleReady)
            VStack(alignment: .leading, spacing: 4) {
                Text("待核 · " + candidate.member.shot.main).bold()
                Text("参考 · " + candidate.sample.shot.main)
                Text(name + String(format: " · 相似度 %.3f", candidate.score))
            }.lineLimit(1)
            Spacer()
            Button("查看原图", action: edit)
            Button("否决", action: reject).disabled(!ready || !sampleReady)
            Button("仅确认此人", action: confirm).disabled(!ready || !sampleReady)
        }
    }
}

private struct FacePanel: View {
    let browser: Browser
    let photos: [Shot]
    private enum Mode { case groups, matches, relocation, samples, history }
    @State private var mode = Mode.groups
    @State private var selected = Set<String>()
    @State private var groupName = ""
    @State private var review = FaceReview()
    @State private var profiles = [PeopleEdit]()
    @State private var model = ""
    @State private var cn = ""
    @State private var search = ""
    @State private var relocationSearch = ""
    @State private var loadedAccess: AnalysisAccess?
    @State private var busy = false
    @State private var flag = StopFlag()
    @State private var message = ""

    @State private var modelReady = false
    @State private var excluded = 0

    private func discover() {
        guard let access = try? browser.currentAnalysisAccess() else { return }
        modelReady = FaceEncoder.discover(access: access) != nil
    }

    private func clear(_ reason: String) {
        flag.stop()
        busy = false
        loadedAccess = nil
        selected.removeAll()
        review = FaceReview()
        message = reason
    }

    private func refresh(runtime: URL? = nil) {
        clear("")
        do {
            let access = try browser.currentAnalysisAccess()
            let generation = browser.analysisGeneration
            let service = browser.semantic, url = browser.db.url
            profiles = try browser.db.profiles()
            let scope = mode == .history ? browser.library : photos
            let library = browser.combined.photos.isEmpty ? browser.library : browser.combined.photos
            let gallery = mode == .history ? [] : library
            let stop = StopFlag()
            flag = stop
            busy = true
            message = runtime == nil ? "正在核验本机结果…" : "正在检测…"
            service.queries.async {
                let work = Result {
                    let skipped = scope.lazy.filter { !access.allows($0) }.count
                    var failures = [String]()
                    if let runtime {
                        let index = try SemanticIndex(directory: service.directory)
                        let encoder = FaceEncoder(runtime: runtime, resources: service.resources)
                        for (offset, shot) in photos.enumerated() where access.allows(shot) {
                            try stop.checkpoint()
                            do {
                                try index.analyzeFaces(shot, access: access, detect: encoder.detect) {
                                    try browser.analysisAllowed(access, generation, stop)
                                }
                                DispatchQueue.main.async {
                                    if generation == browser.analysisGeneration {
                                        browser.faceErrors[shot.analysisFailureKey] = nil
                                    }
                                }
                            } catch {
                                let reason = error.localizedDescription
                                DispatchQueue.main.async {
                                    if generation == browser.analysisGeneration {
                                        browser.faceErrors[shot.analysisFailureKey] = reason
                                    }
                                }
                                if !encoder.available { throw error }
                                failures.append(shot.main + " · " + error.localizedDescription)
                            }
                            DispatchQueue.main.async {
                                guard !stop.value else { return }
                                message = "正在检测 \(offset + 1) / \(photos.count)…"
                            }
                        }
                    }
                    return try (Ratings(url).faceReview(scope, access: access, flag: stop, gallery: gallery), failures, skipped)
                }
                DispatchQueue.main.async {
                    #if LUMA2
                    if runtime != nil { browser.localFacesChanged() }
                    #endif
                    guard !stop.value else { return }
                    busy = false
                    do {
                        guard generation == browser.analysisGeneration, try browser.currentAnalysisAccess() == access
                        else { throw fault("授权或范围已变化，请刷新") }
                        let (result, failures, skipped) = try work.get()
                        excluded = skipped
                        if mode == .groups && !result.candidates.isEmpty { mode = .matches }
                        else if mode == .matches && result.candidates.isEmpty { mode = .groups }
                        review = result
                        loadedAccess = access
                        message = failures.first.map { "失败 \(failures.count) 张，首项 " + $0 } ?? ""
                    } catch { message = error.localizedDescription }
                }
            }
        } catch { message = error.localizedDescription }
    }

    private func analyze() {
        do {
            guard !browser.transfers.busy, !browser.clearingAnalysis else { throw fault("请等待传输或清理结束") }
            let access = try browser.currentAnalysisAccess()
            try FaceEncoder.checkRuntime(FaceEncoder.installation, access: access)
            modelReady = true
            refresh(runtime: FaceEncoder.installation)
        } catch { discover(); message = error.localizedDescription }
    }

    private func edit(_ member: FaceMember) {
        browser.showPeople(member.shot, selected: member.edit?.id,
                           initialBox: member.edit == nil ? member.detection.box : [])
    }

    private func edit(_ shot: Shot, _ prior: PeopleEdit?) {
        browser.showPeople(shot, selected: prior?.id)
    }

    private func confirm(_ member: FaceMember) {
        guard let id = UUID(uuidString: model) else { return }
        change {
            try browser.db.confirmFace(member, model: id, access: browser.currentAnalysisAccess())
        }
    }

    private func change(_ operation: () throws -> Void) {
        do {
            try operation()
            #if LUMA2
            browser.localFacesChanged()
            #endif
            refresh()
        } catch { message = error.localizedDescription }
    }

    private func correct(_ members: [FaceMember], _ action: FaceAction) {
        change {
            try browser.db.correctFaces(members, action: action, access: browser.currentAnalysisAccess())
            groupName = ""
        }
    }

    private func name(_ model: String) -> String {
        (profiles.first { $0.id.uuidString == model }?.profile?.cn ?? "未找到档案") + " · " + model.prefix(6)
    }

    private var modes: some View {
        HStack {
            Picker("查看", selection: $mode) {
                Text("人脸组 · \(review.groups.count)").tag(Mode.groups)
                if mode != .history { Text("匹配候选 · \(review.candidates.count)").tag(Mode.matches) }
                Text(mode == .history ? "定位待核" : "定位待核 · \(review.pending.count)").tag(Mode.relocation)
                Text("已确认 · \(review.confirmed.count)").tag(Mode.samples)
                Text("回查历史").tag(Mode.history)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
                .onChange(of: mode) { previous, next in
                    // Only history changes the photo scope. Keep current-list selections across tabs.
                    if previous == .history || next == .history || loadedAccess == nil ||
                        (try? browser.currentAnalysisAccess()) != loadedAccess { refresh() }
                }
            Spacer()
            if mode != .relocation, let last = review.lastCorrection {
                Button("撤销上次" + last) { change { try browser.db.undoFaceCorrection() } }
                    .lineLimit(1)
            }
        }.disabled(busy)
    }

    private var correctionBar: some View {
        let members = review.groups.flatMap(\.members).filter { selected.contains($0.id) }
        let groups = review.groups.filter { $0.members.contains { selected.contains($0.id) } }
        return HStack {
            Text("已选 \(members.count)")
            Button("清空") { selected.removeAll() }.disabled(members.isEmpty)
            Button("拆成新组") { correct(members, .split) }
                .disabled(groups.count != 1 || members.count == groups.first?.members.count)
            Button("合并所选") { correct(members, .merge) }.disabled(groups.count < 2)
            Button("忽略") { correct(members, .ignore) }.disabled(members.isEmpty)
            Spacer()
            TextField("组名（不关联模特）", text: $groupName).frame(width: 165)
            Button("整组改名") {
                if let group = groups.first { correct(group.members, .rename(groupName)) }
            }.disabled(groups.count != 1 || groupName.isEmpty)
        }.disabled(busy)
    }

    private var historyRows: some View {
        ForEach(review.candidates) { item in
            FaceCandidateRow(browser: browser, candidate: item, name: name(item.model.uuidString),
                             edit: { edit(item.member) },
                             confirm: {
                                 change { try browser.db.confirmCandidate(item, access: browser.currentAnalysisAccess()) }
                             },
                             reject: { correct([item.member], .reject(item.model)) })
        }
    }

    private func open(_ item: FaceRelocation) {
        do {
            let policy = try browser.currentAnalysisAccess()
            guard loadedAccess == policy, !browser.clearingAnalysis, !browser.transfers.busy
            else { throw fault("范围或授权已变化，请刷新") }
            let target = try browser.db.reviewPerson(for: item, access: policy)
            edit(item.shot, target)
        } catch { clear(error.localizedDescription) }
    }

    private var relocationRows: some View {
        let names = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id.uuidString, $0.profile!.cn) })
        let rows = review.searchPending(relocationSearch, names: names)
        return Group {
            if loadedAccess != nil {
                if review.coverage == 0 {
                    Text("当前列表没有可核验的人脸检测结果。")
                } else if review.pending.isEmpty {
                    Text("已核验的画面中没有需要复核定位的人物。")
                } else if rows.isEmpty {
                    Text("没有匹配的待核人物。请更换关键词或清空搜索。")
                } else {
                    Text("显示 \(rows.count) / \(review.pending.count) 人次").foregroundStyle(.secondary)
                }
            }
            ForEach(rows) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(item.subject(names)).font(.headline)
                            Text(item.shot.main).truncationMode(.middle).help(item.shot.folder)
                        }.lineLimit(1)
                        Text(item.evidence)
                    }
                    Spacer()
                    Button("原图复核…") { open(item) }
                }
                Divider()
            }
        }
    }

    private var sampleRows: some View {
        ForEach(review.confirmed) { member in
            let enabled = review.samples.contains { $0.id == member.id }
            FaceSampleRow(browser: browser, member: member, name: name(member.edit?.person?.model ?? ""),
                          enabled: enabled, change: {
                guard enabled || browser.confirm("添加真人参考样本", "请核对清晰真人面部，排除遮挡、海报、路人及错位。仅在本机回查待核候选。", "确认添加") else { return }
                change {
                    try browser.db.setFaceSample(member, enabled: !enabled, access: browser.currentAnalysisAccess())
                }
            }, edit: { edit(member) })
        }
    }

    private var groupRows: some View {
        ForEach(review.search(search)) { group in
            HStack {
                Text(group.title + " · \(group.members.count) 张").font(.headline)
                Button("选择整组") { selected.formUnion(group.members.map(\.id)) }
            }
            ForEach(group.members) { member in
                FaceRow(browser: browser, group: group, member: member,
                        selected: Binding(get: { selected.contains(member.id) }, set: { value in
                            if value { selected.insert(member.id) } else { selected.remove(member.id) }
                        }), note: member.qualityIssue ?? review.matchNotes[member.id],
                        canConfirm: !model.isEmpty,
                        confirm: { confirm(member) }, edit: { edit(member) })
            }
            Divider()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                if mode != .history, photos.count == 1, let shot = photos.first {
                    Representative(width: 112, height: 80, shot: shot)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(mode == .history ? "图库回查" : (photos.count == 1 ? photos[0].main : "当前范围 · \(photos.count) 张"))
                        .font(.title3.bold()).lineLimit(1)
                    if busy {
                        ProgressView().controlSize(.small)
                    } else if loadedAccess != nil {
                        Text("已核验 \(review.coverage) · 排除或不可见 \(excluded) · 检出 \(review.detected) 张脸 · 可比样本 \(review.samples.count)")
                            .foregroundStyle(.secondary)
                        Text(excluded == photos.count && mode != .history ? "范围为空或已排除" : review.guidance)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                Spacer()
                VStack(alignment: .trailing) {
                    if mode != .history {
                        Text(busy ? "本机处理" : modelReady ? "SCRFD-10GF 与 LVFace-B · 仅限非商业研究" : "缺少本机人脸模型或许可文件")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("检测并匹配", action: analyze)
                            .buttonStyle(.borderedProminent).disabled(photos.isEmpty)
                            .help(FaceEncoder.installation.path)
                    }
                    Button("刷新结果") { refresh() }
                }.disabled(busy)
            }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            modes
            if mode == .history || mode == .matches {
                Text("左为候选，右为已授权样本 · 余弦相似度 ≥ 0.55，领先 ≥ 0.08。阈值尚未校准，需逐人确认。")
            } else if mode == .relocation {
                HStack {
                    TextField("搜索文件名、CN、人物编号或定位原因", text: $relocationSearch)
                    Button("清空") { relocationSearch = "" }.disabled(relocationSearch.isEmpty)
                }
                Text("在原图核对橙色人物框。无法判断时可直接关闭，保留人工标注。改框并保存会撤回原框的颜色和共享姿势。")
                    .foregroundStyle(.secondary)
            } else if mode == .samples {
                Text("只添加已核对的清晰真人面部。缺少眼部或检测分低于 0.90 时不能添加。编辑人物后需重新添加。")
            } else if !review.groups.isEmpty {
                groupControls
                correctionBar
            }
        }
    }

    private var groupControls: some View {
        VStack(alignment: .leading) {
            Text("本机会把相似的人脸归为候选组，同框的不同人会分开。你可以合并或拆分这些组。")
                .foregroundStyle(.secondary)
            HStack {
                TextField("搜索组名、编号或文件名", text: $search)
                Picker("确认到", selection: $model) {
                    Text("选择档案").tag("")
                    ForEach(profiles) { row in
                        Text(row.profile!.cn + " · " + row.id.uuidString.prefix(6)).tag(row.id.uuidString)
                    }
                }
                TextField("新建 CN", text: $cn).frame(width: 120)
                Button("新建档案") {
                    do {
                        model = try browser.db.saveProfile(ModelProfile(cn: cn)).id.uuidString
                        profiles = try browser.db.profiles()
                        cn = ""
                    } catch { message = error.localizedDescription }
                }.disabled(cn.isEmpty)
            }.disabled(busy)
        }
    }

    var body: some View {
        VStack(alignment: .leading) {
            header
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    switch mode {
                    case .groups:
                        if review.groups.isEmpty && !busy && loadedAccess != nil {
                            ContentUnavailableView("暂无未命名人脸", systemImage: "person.crop.rectangle",
                                description: Text("检测后在这里核对人脸组。确认模特后，到「已确认」添加样本，再从「匹配候选」逐人确认或否决。"))
                                .padding(.top, 64)
                        }
                        groupRows
                    case .relocation: relocationRows
                    case .samples: sampleRows
                    case .history, .matches: historyRows
                    }
                }.padding(6)
            }
            HStack {
                Text(message).foregroundStyle(.orange).lineLimit(2)
                Spacer()
                Button(busy ? "停止并关闭" : "完成") { flag.stop(); browser.closeWorkspace() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).onAppear { discover(); refresh() }.onDisappear { flag.stop() }
        .onReceive(NotificationCenter.default.publisher(for: .cosHistoryInvalidated)) { _ in
            clear("人物、授权或范围已变化，请刷新")
        }
    }
}

extension Browser {
    func showFaces(photos: [Shot]? = nil) {
        openWorkspace("人脸候选 · 本机实验", editsPeople: true, FacePanel(browser: self, photos: photos ?? list))
    }
}
