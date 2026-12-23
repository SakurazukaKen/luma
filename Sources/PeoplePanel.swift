import SwiftUI
import ImageIO

extension Shot {
    func personPreview(size: Int = 1800) -> CGImage? {
        // Verify both halves of a pair and never draw on a fallback rendition.
        guard let expected = frameVersion, let name = jpg ?? photoName else { return nil }
        let url = file(path(name))
        var actual = self
        actual.sharedDigests = nil
        guard let before = try? FileStamp.read(url),
              actual.identified(nil).frameVersion == expected,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = decode(source, size), (try? FileStamp.read(url)) == before else { return nil }
        return image
    }
}

struct Representative: View {
    var width: CGFloat? = 82
    var height: CGFloat = 68
    let shot: Shot
    @State private var image: CGImage?
    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            else { Text("代表照").foregroundStyle(.secondary) }
        }.frame(width: width, height: height).task(id: shot.cacheID) {
            image = nil
            let current = await Task.detached { [shot] in shot.personPreview(size: 440) }.value
            if !Task.isCancelled { image = current }
        }
    }
}

private struct PeoplePanel: View {
    let browser: Browser
    private var db: Ratings { browser.db }
    @ObservedObject var editor: PeopleEditor
    private var shot: Shot { editor.shot }
    private var prior: PeopleEdit? { editor.prior }
    private var model: PeopleEdit? { editor.model }
    private var profiles: [PeopleEdit] { editor.profiles }
    private var catalog: [CosEntry] { editor.catalog }
    private var draft: Occurrence {
        get { editor.draft }
        nonmutating set { editor.draft = newValue }
    }
    private var colors: SubjectColorDraft {
        get { editor.colors }
        nonmutating set { editor.colors = newValue }
    }
    private var message: String {
        get { editor.message }
        nonmutating set { editor.message = newValue }
    }
    @State private var records = [PeopleEdit]()
    @State private var covers = [String: Shot]()
    @State private var nameQuery = ""
    @State private var showProfile = false

    private func loadHistory() {
        records = []
        covers = [:]
        guard let model else { return }
        do {
            records = try db.records(for: model.id)
            records.sort { $0.person?.representative == true && $1.person?.representative != true }
            var wanted = Set(records.compactMap { $0.person?.frame })
            for shot in browser.combined.photos.isEmpty ? browser.library : browser.combined.photos {
                if wanted.isEmpty { break }
                if let frame = db.annotationFrame(shot), wanted.remove(frame) != nil { covers[frame] = shot }
            }
        } catch { message = error.localizedDescription }
    }

    private func mayResolve() -> Bool {
        guard editor.active else { return false }
        guard !editor.hasChanges else { message = "请先保存或还原修改，再核对冲突。"; return false }
        return true
    }

    @ViewBuilder private func conflict(_ edit: PeopleEdit?) -> some View {
        if let edit, let remote = try? db.peopleConflict(edit) {
            VStack(alignment: .leading) {
                Text("版本冲突 · 共享记录（人工 · " + remote.source + "）").foregroundStyle(.orange)
                if let p = remote.profile {
                    Text([p.cn, p.aliases, p.homepage, p.notes].joined(separator: "  "))
                } else if let p = remote.person {
                    Text([p.role.title, name(p), p.look, p.session, p.representative ? "代表照" : ""].joined(separator: "  "))
                    Text(summary(p))
                    if p.colors != nil || edit.person?.colors != nil {
                        Text("共享颜色 · " + (p.colors?.summary ?? "未标注"))
                        Text("本机待同步颜色 · " + (edit.person?.colors?.summary ?? "未标注"))
                    }
                    if p.pose != nil || edit.person?.pose != nil {
                        Text("共享姿势 · " + (p.pose?.summary ?? "未确认"))
                        Text("本机待同步姿势 · " + (edit.person?.pose?.summary ?? "未确认"))
                    }
                    Text("区域 " + p.box.map { String(format: "%.1f%%", $0 * 100) }.joined(separator: "  "))
                }
                HStack {
                    ForEach([true, false], id: \.self) { local in
                        Button(local ? "保留本机已存版本" : "采用共享版本") {
                            do {
                                guard mayResolve() else { return }
                                try db.resolvePeople(edit, against: remote, keepLocal: local)
                                editor.revert()
                                browser.peopleChanged()
                                message = "已核对冲突"
                            } catch { message = error.localizedDescription }
                        }
                    }
                }
            }
        } else if let edit, (try? db.peopleNeedsReview(edit)) == true {
            Text("共享服务缺少历史，已保留本机记录及来源。").foregroundStyle(.orange)
            Button("按本机内容新建共享版本") {
                do {
                    guard mayResolve() else { return }
                    try db.restorePeople(edit)
                    editor.revert()
                    browser.peopleChanged()
                    message = "已保留原始历史，新版本将在下次同步时提交。"
                } catch { message = error.localizedDescription }
            }
        }
    }

    private func name(_ person: Occurrence) -> String {
        profiles.first { $0.id.uuidString == person.model }?.profile?.cn ?? "未知"
    }

    private func summary(_ person: Occurrence) -> String {
        guard let cos = person.cos else { return "" }
        return [cos.work, cos.character, cos.costume].filter { !$0.isEmpty }.map { id in
            catalog.first { $0.id == id }?.name ?? id
        }.joined(separator: " · ")
    }

    private func cosMenu(_ type: CosEntry.Kind, _ field: WritableKeyPath<CosSelection, String>) -> some View {
        let selected = draft.cos?[keyPath: field] ?? ""
        let binding = Binding<String>(get: { draft.cos?[keyPath: field] ?? "" }, set: { id in
            var value = draft.cos ?? CosSelection()
            value[keyPath: field] = id
            draft.cos = value
        })
        return VStack(alignment: .leading) {
            Picker(type.rawValue, selection: binding) {
                Text("未知").tag("")
                ForEach(catalog.filter { $0.type == type }) { entry in
                    let related = (entry.links ?? []).compactMap { id in catalog.first { $0.id == id }?.name }
                    Text(([entry.name, entry.style].compactMap { $0 } + related + (entry.aliases ?? []))
                        .joined(separator: " · ")).tag(entry.id)
                }
            }
            if let item = catalog.first(where: { $0.id == selected }) {
                let details = (item.links ?? []).compactMap { id in catalog.first { $0.id == id }?.name }
                if let traits = item.traits, !traits.isEmpty {
                    Text("资料特征 · " + traits.joined(separator: "、")).foregroundStyle(.secondary)
                }
                if !details.isEmpty { Text(details.joined(separator: "、")).foregroundStyle(.secondary) }
                if item.pending { Text("待核候选 " + item.candidates.joined(separator: "、")).foregroundStyle(.orange) }
            }
        }
    }

    private func proposed(_ key: WritableKeyPath<PersonProposal, String>) -> Binding<String> {
        Binding(get: { draft.proposal?[keyPath: key] ?? "" }, set: { id in
            var value = draft.proposal ?? PersonProposal()
            value[keyPath: key] = id
            draft.proposal = value
        })
    }

    private func tentative(_ type: CosEntry.Kind, _ key: WritableKeyPath<PersonProposal, String>) -> some View {
        Picker(type.rawValue, selection: proposed(key)) {
            Text("无").tag("")
            ForEach(catalog.filter { $0.type == type }) { entry in
                Text(entry.name + " · " + entry.id).tag(entry.id)
            }
        }
    }

    private var proposals: some View {
        DisclosureGroup(draft.proposal == nil || draft.proposal == PersonProposal() ? "添加人工候选" : "已有人工候选 · 待核对") {
            Text("只保留未确认项。选择「无」可移除候选。").foregroundStyle(.secondary)
            TextField("查找 CN 或别名", text: $nameQuery)
            Picker("模特", selection: proposed(\.model)) {
                Text("无").tag("")
                ForEach(profiles.filter { $0.id.uuidString == draft.model || $0.profile?.matchesName(nameQuery) == true }) { row in
                    Text(row.profile!.cn + " · " + row.id.uuidString.prefix(6)).tag(row.id.uuidString)
                }
            }.disabled(!draft.model.isEmpty)
            tentative(.work, \.cos.work).disabled(draft.cos?.work.isEmpty == false)
            tentative(.character, \.cos.character).disabled(draft.cos?.character.isEmpty == false)
            tentative(.costume, \.cos.costume).disabled(draft.cos?.costume.isEmpty == false)
        }
    }

    @State private var palette: String?
    private static let swatches: [(name: String, rgb: Int)] = [
        ("黑", 0x101116), ("白", 0xf3f1ec), ("银", 0xbfc7cf), ("灰", 0x808088),
        ("金", 0xe8c56e), ("棕", 0x93592b), ("红", 0xe65757), ("粉", 0xf6afc6),
        ("紫", 0x9f81da), ("蓝", 0x598ced), ("青", 0x56bfca), ("绿", 0x6ab579),
        ("黄", 0xfbe07a), ("橙", 0xf49550), ("米", 0xede0c1), ("未知", 0x26282e)
    ]

    private func colorDot(_ rgb: Int) -> some View {
        Circle().fill(Color(nsColor: NSColor(rgb: rgb))).frame(width: 14, height: 14)
            .overlay(Circle().stroke(.white.opacity(0.3), lineWidth: 1))
    }

    private func colorRow(_ title: String, _ field: WritableKeyPath<SubjectColorDraft, String>) -> some View {
        let names = editor.swatches(field).map(ManualColors.key)
        let expanded = palette == title
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).frame(width: 42, alignment: .leading).foregroundStyle(.secondary)
                Button {
                    palette = expanded ? nil : title
                } label: {
                    HStack(spacing: 5) {
                        ForEach(Array(names.prefix(3).enumerated()), id: \.offset) { _, key in
                            colorDot(Self.swatches.first { $0.name == key }?.rgb ?? 0x292e35)
                        }
                        if names.isEmpty { colorDot(0x292e35) }
                        Text(names.isEmpty ? "未知" : colors[keyPath: field]).lineLimit(1)
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                    }
                    .padding(.horizontal, 8).frame(height: 27)
                    .background(Color(nsColor: expanded ? active : over), in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain).accessibilityLabel(title + " · " + names.joined(separator: "、"))
            }
            if expanded {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 5) {
                    ForEach(Self.swatches, id: \.name) { color in
                        let unknown = color.name == "未知"
                        let on = unknown ? names.isEmpty : names.contains(color.name)
                        Button { editor.toggleSwatch(unknown ? nil : color.name, for: field) } label: {
                            HStack(spacing: 3) {
                                colorDot(color.rgb)
                                Text(color.name)
                                if on { Image(systemName: "checkmark").font(.caption2.bold()) }
                            }.frame(maxWidth: .infinity, minHeight: 27)
                                .background(Color(nsColor: on ? active : bar), in: RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain).accessibilityLabel(color.name + (on ? " 已选" : ""))
                    }
                }
                TextField("其他色名，多色用顿号分隔", text: $editor.colors[dynamicMember: field]).accessibilityLabel(title)
            }
        }
    }

    @ViewBuilder private var colorControls: some View {
        if editor.canEditColors {
            HStack {
                Text("此人配色").font(.headline)
                Spacer()
                if colors.hasChanges(from: prior) {
                    Button("还原颜色") { colors = SubjectColorDraft(prior?.person?.colors) }
                }
                Button("清空") { colors = SubjectColorDraft() }
            }
            colorRow("发色", \.hair)
            colorRow("衣色", \.clothing)
            colorRow("瞳色", \.iris)
            Text("仅用于这张照片中的此人，可多选或自定义。").font(.caption).foregroundStyle(.secondary)
        } else if let prior, prior.person?.box != draft.box, prior.person?.colors?.hair != nil {
            Text("保存新框将撤回原框的颜色，请重新确认。").foregroundStyle(.orange)
        } else {
            Text("主要或次要人物可填写配色。修改已保存的框后，请先保存新框。").foregroundStyle(.secondary)
        }
    }

    private var subjects: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(shot.main).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("添加人物") { editor.choose(nil) }
            }
            HStack {
                Button("本图人脸") { browser.showFaces(photos: [shot]) }
                Button("范围匹配") { browser.showFaces() }
                Button("档案库") { browser.showModels(model?.id) }
                Button("角色库") { browser.showCharacters() }
            }.controlSize(.small)
            if editor.unavailable {
                Text("原图不可用或已变化。请连接来源并刷新后框选。").font(.caption).foregroundStyle(.orange)
            } else if prior == nil {
                Text(editor.verifiedImage == nil ? "正在核验画面…" : "在主图拖框选人，可同时填写配色。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if editor.changedBox {
                Text("保存新框将撤回原框的配色与姿势。").font(.caption).foregroundStyle(.orange)
            }
            if !editor.people.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(Array(editor.people.enumerated()), id: \.element.id) { i, row in
                            if let person = row.person {
                                let selected = row.id == prior?.id
                                Button {
                                    editor.choose(row)
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(String(format: "%02d", i + 1)).monospacedDigit().bold()
                                        Text(person.role.title + " · " + name(person))
                                    }.padding(8)
                                        .foregroundStyle(selected ? Color(nsColor: accent) : .primary)
                                        .background(selected ? Color(nsColor: active) : Color(nsColor: bar), in: RoundedRectangle(cornerRadius: 6))
                                }.buttonStyle(.plain).help(summary(person))
                                    .onHover { inside in
                                        if inside { editor.hovering = row.id }
                                        else if editor.hovering == row.id { editor.hovering = nil }
                                    }
                            }
                        }
                    }
                }
            }
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("人物", selection: Binding(get: { draft.role }, set: { role in
                if !role.isSubject && colors.hasChanges(from: prior) {
                    message = "请先保存或还原颜色，再更改主体。"
                    return
                }
                if editor.pendingPose != nil {
                    message = "请先确认或还原姿势，再更改主体。"
                    return
                }
                draft.role = role
            })) {
                ForEach(Occurrence.Role.allCases, id: \.self) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            TextField("查找 CN 或别名", text: $nameQuery)
            Picker("模特", selection: Binding(get: { draft.model }, set: editor.changeModel)) {
                Text("未知 / 新建档案").tag("")
                ForEach(profiles.filter { $0.id.uuidString == draft.model || $0.profile?.matchesName(nameQuery) == true }) { row in
                    Text(row.profile!.cn + " · " + row.id.uuidString.prefix(6)).tag(row.id.uuidString)
                }
            }
            if model != nil { Toggle("作为代表照", isOn: $editor.draft.representative) }
            history.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            Label("扮演信息", systemImage: "theatermasks").font(.headline)
            cosMenu(.work, \.work)
            cosMenu(.character, \.character)
            cosMenu(.costume, \.costume)
            conflict(prior)
        }
    }

    @ViewBuilder private var pose: some View {
        if let prior, prior.person?.box == draft.box, prior.person?.role == draft.role, draft.role.isSubject {
            SubjectPoseControls(browser: browser, shot: shot, edit: prior,
                                pending: $editor.pendingPose, sharedEdit: editor.savedPose)
                .id(prior.version)
        } else {
            Text("保存主要或次要人物后，可分析或确认姿势。").foregroundStyle(.secondary)
        }
    }

    private var history: some View {
        DisclosureGroup(model.map { "模特档案 · " + $0.profile!.cn } ?? "新建模特档案", isExpanded: $showProfile) {
            VStack(alignment: .leading, spacing: 8) {
                TextField("CN（必填）", text: $editor.profile.cn)
                TextField("别名", text: $editor.profile.aliases)
                TextField("主页", text: $editor.profile.homepage)
                TextField("备注", text: $editor.profile.notes)
                if let model { Text("人工标注 · " + model.source).font(.caption).foregroundStyle(.secondary) }
                conflict(model)
                Button("保存档案", action: editor.saveModel)
                if !records.isEmpty { Text("历次拍摄 · \(records.count) 条").font(.headline) }
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(records) { row in
                        if let p = row.person {
                            HStack {
                                if let photo = covers[p.frame] {
                                    Button {
                                        editor.stash()
                                        browser.showPeople(photo, selected: row.id)
                                    } label: { Representative(shot: photo) }
                                        .buttonStyle(.plain).help("在原图查看此人")
                                } else { Text("照片不在图库").font(.caption) }
                                VStack(alignment: .leading, spacing: 4) {
                                    if p.representative { Label("代表照", systemImage: "star.fill").foregroundStyle(Color.accentColor) }
                                    Text(summary(p).isEmpty ? "角色未知" : summary(p)).bold()
                                    Text([p.session, p.look, covers[p.frame]?.main ?? ""]
                                        .filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
                                }.font(.caption)
                            }
                        }
                    }
                }
            }
        }.onChange(of: showProfile) { if showProfile { loadHistory() } }
            .onChange(of: model?.version) { if showProfile { loadHistory() } }
    }

    @State private var backgroundName = ""

    private func updateScene(_ edit: SceneEdit) {
        do {
            try editor.editScene(edit)
            message = ""
        } catch { message = error.localizedDescription }
    }

    private func addBackground() {
        do {
            try editor.editScene(.background(backgroundName, true))
            backgroundName = ""
            message = ""
        } catch { message = error.localizedDescription }
    }

    @ViewBuilder private var scene: some View {
        let marks = editor.scene
        let presets = ["枫叶", "月亮", "花朵"]
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("整张照片").font(.headline)
                Spacer()
                Text("即时保存 · ⌘Z 撤销").font(.caption).foregroundStyle(.secondary)
            }
            if !marks.pitchConflict {
                HStack {
                    Text("机位").foregroundStyle(.secondary)
                    ForEach(SceneMarks.pitches + [nil], id: \.self) { pitch in
                        let on = marks.selectedPitches.count <= 1 && marks.pitch == pitch
                        Button { updateScene(.pitch(pitch)) } label: {
                            Text(pitch?.rawValue ?? "未知").frame(maxWidth: .infinity, minHeight: 25)
                                .foregroundStyle(on ? Color(nsColor: accent) : .primary)
                                .background(Color(nsColor: on ? active : over), in: RoundedRectangle(cornerRadius: 5))
                        }.buttonStyle(.plain)
                    }
                }
                if marks.selectedPitches.count > 1 {
                    Text("已有多个机位，请重新选择。").foregroundStyle(.orange)
                }
            }
            HStack {
                Text("背景").foregroundStyle(.secondary)
                ForEach(presets, id: \.self) { name in
                    let on = marks.backgrounds.contains(name)
                    Button { updateScene(.background(name, !on)) } label: {
                        Text(name).frame(maxWidth: .infinity, minHeight: 25)
                            .foregroundStyle(on ? Color(nsColor: accent) : .primary)
                            .background(Color(nsColor: on ? active : over), in: RoundedRectangle(cornerRadius: 5))
                    }.buttonStyle(.plain)
                }
                Button("清空") { updateScene(.clearBackgrounds) }
                    .disabled(marks.backgroundConflict || marks.backgrounds.isEmpty)
            }
            HStack {
                TextField("其他背景元素", text: $backgroundName).onSubmit(addBackground)
                Button("添加", action: addBackground)
                    .disabled(backgroundName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ForEach(marks.backgrounds.subtracting(presets).sorted(), id: \.self) { name in
                HStack {
                    Text(name).foregroundStyle(Color(nsColor: accent))
                    Spacer()
                    Button { updateScene(.background(name, false)) } label: {
                        Image(systemName: "xmark.circle")
                    }.buttonStyle(.plain).accessibilityLabel("移除背景" + name)
                }
            }
            if marks.backgroundConflict || marks.pitchConflict {
                Button("机位或背景冲突 · 核对标签") { browser.showCollections() }
            }
        }
    }

    private var extra: some View {
        VStack(alignment: .leading, spacing: 10) {
            proposals
            if draft.valid && draft.role != .ignored {
                CosCandidateControls(browser: browser, shot: shot, edit: prior, catalog: catalog, person: $editor.draft)
                    .id(CosCandidateControls.Selection(version: prior?.version, box: draft.box, role: draft.role))
            }
            TextField("妆造", text: $editor.draft.look)
            TextField("拍摄场次（日期、场次或地点）", text: $editor.draft.session)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            subjects.padding(14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    identity
                    Divider()
                    colorControls
                    Divider()
                    scene
                    Divider()
                    pose
                    Divider()
                    extra
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.orange) }
                HStack {
                    if editor.hasChanges { Button("还原", action: editor.revert) }
                    Spacer()
                    if editor.pendingPose != nil { Text("姿势待确认").foregroundStyle(.orange) }
                    Button("保存此人") {
                        do { try editor.savePerson() } catch { message = error.localizedDescription }
                    }.disabled(!draft.valid).buttonStyle(.borderedProminent)
                }
            }.padding(14)
        }.onChange(of: prior?.id) { palette = nil }
    }
}

extension Browser {
    func showPeople(_ shot: Shot, selected: UUID? = nil, initialBox: [Double] = []) {
        closeWorkspace(forSelection: true)
        if grid { switchMode(false) }
        if let position = list.firstIndex(where: { $0.cacheID == shot.cacheID }) {
            if index != position { select(position, reset: true) }
            if zoom { toggleZoom() }
            openInspector(.people)
            if shot.needsIdentity {
                hostInspector(Text("正在读取这张照片…").padding())
                withIdentified([shot], unavailable: { [weak self, weak loading = inspectorView] in
                    guard let self, let loading, self.inspectorView === loading, self.inspectorMode == .people else { return }
                    self.refreshPeople()
                })
            } else {
                refreshPeople(selected: selected, initialBox: initialBox)
            }
            return
        }
        // A review can refer to a copy outside the filtered list. Open that
        // exact copy, never an arbitrary duplicate from the unified library.
        let local = db.present.contains(shot.id)
        guard (local ? mac.photos : library).contains(where: { $0.cacheID == shot.cacheID }) else {
            toast("当前图库找不到这张照片，请刷新")
            return
        }
        if onMac != local || unified { history.removeAll() }
        cancelWarm()
        onMac = local
        unified = false
        pipe.source = local ? "" : root
        query = ""
        filter = .all
        day = nil
        sideY = 0
        openInspector(.people)
        requestedPerson = (shot.cacheID, selected, initialBox)
        rebuild(shot.id)
    }

    func refreshPeople(selected: UUID? = nil, initialBox: [Double] = []) {
        peopleEditor?.stash()
        peopleEditor = nil
        do {
            guard let current else { throw fault(searching ? "正在筛选…" : "请先选择照片") }
            if current.needsIdentity {
                hostInspector(Button("标注这张照片") { [weak self] in self?.withIdentified([current]) }.padding())
                return
            }
            let editor = try PeopleEditor(self, shot: current, selected: selected, initialBox: initialBox)
            peopleEditor = editor
            editor.verifyPreview()
            hostInspector(PeoplePanel(browser: self, editor: editor))
        } catch {
            hostInspector(Text(error.localizedDescription).foregroundStyle(.secondary).padding())
        }
    }
}
