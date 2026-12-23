import SwiftUI

struct VerifiedSubjectThumbnail: View {
    let browser: Browser
    let shot: Shot
    let edit: PeopleEdit
    @State private var image: CGImage?
    @State private var missing = false

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit().overlay {
                    GeometryReader { geo in
                        let b = edit.person!.box
                        Rectangle().stroke(.orange, lineWidth: 2)
                            .frame(width: geo.size.width * (b[2]-b[0]), height: geo.size.height * (b[3]-b[1]))
                            .offset(x: geo.size.width * b[0], y: geo.size.height * b[1])
                    }
                }
            } else { Text(missing ? "原片不可用" : "核验中…").foregroundStyle(.secondary) }
        }
        .frame(width: 156, height: 116)
        .task(id: edit.version) {
            let generation = browser.analysisGeneration
            guard let access = try? browser.currentAnalysisAccess(), access.allows(shot) else { missing = true; return }
            let directory = browser.db.directory
            let preview = await Task.detached { [shot] () -> CGImage? in
                guard !RecycledCopies(directory: directory).visible([shot]).isEmpty,
                      (try? access.poseStamps(shot)) != nil, let input = try? access.verifiedInput(shot),
                      input.fileName == (shot.jpg ?? shot.photoName) else { return nil }
                let source = input.image
                let scale = 400.0 / Double(max(source.width, source.height))
                let w = max(1, Int(Double(source.width)*scale)), h = max(1, Int(Double(source.height)*scale))
                guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return nil }
                ctx.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
                return ctx.makeImage()
            }.value
            guard !Task.isCancelled, generation == browser.analysisGeneration,
                  (try? browser.currentAnalysisAccess()) == access else { return }
            missing = preview == nil
            image = preview
        }
    }
}

private struct SessionPanel: View {
    let browser: Browser
    let photos: [Shot]
    @State private var sessions = [ShootingSession]()
    @State private var profiles = [PeopleEdit]()
    @State private var catalog = [CosEntry]()
    @State private var position = 0
    @State private var plan = SessionConfirmation(name: "")
    @State private var selected = Set<UUID>()
    @State private var message = ""
    @State private var busy = false
    @State private var flag = StopFlag()
    @State private var generation = UUID()
    @State private var access: AnalysisAccess?

    private func open(_ index: Int, freshName: Bool = false) {
        position = index
        selected.removeAll()
        let first = sessions[index].frames[0]
        let name = first.names.count == 1 && !freshName ? first.names.first! :
            (first.shot.capture?.captured ?? "场次") + " · " + String(hashName(first.id).prefix(6))
        plan = SessionConfirmation(name: name)
    }

    private func refresh(_ notice: String = "") {
        sessions = []
        selected.removeAll()
        do {
            profiles = try browser.db.profiles()
            catalog = try browser.db.cosLibrary.entries()
            let policy = try browser.currentAnalysisAccess(), version = browser.analysisGeneration
            let url = browser.db.url, stop = StopFlag()
            flag = stop
            busy = true
            message = "正在核对当前列表的拍摄主体…"
            browser.semantic.queries.async {
                let result = Result { try Ratings(url).shootingSessions(photos, access: policy, flag: stop) }
                DispatchQueue.main.async {
                    guard !stop.value else { return }
                    busy = false
                    do {
                        guard version == browser.analysisGeneration, try browser.currentAnalysisAccess() == policy
                        else { throw fault("分析授权已变化，请刷新") }
                        access = policy
                        generation = version
                        sessions = try result.get()
                        if !sessions.isEmpty { open(min(position, sessions.count - 1)) }
                        message = notice
                    } catch { message = error.localizedDescription }
                }
            }
        } catch { message = error.localizedDescription }
    }

    private func picker(_ kind: CosEntry.Kind, _ field: Binding<String>) -> some View {
        Picker(kind.rawValue, selection: field) {
            Text("不变").tag("")
            ForEach(catalog.filter { $0.type == kind }) { Text($0.name + " · " + $0.id).tag($0.id) }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading) {
            HStack {
                TextField("场次名称", text: $plan.name)
                Picker("模特", selection: $plan.model) {
                    Text("不变").tag("")
                    ForEach(profiles) { Text($0.profile!.cn + " · " + $0.id.uuidString.prefix(6)).tag($0.id.uuidString) }
                }
            }
            HStack {
                picker(.work, $plan.cos.work)
                picker(.character, $plan.cos.character)
                picker(.costume, $plan.cos.costume)
            }
            Text("覆盖勾选人物的场次，模特及作品、角色、服装仅补空白。不会添加人脸样本。")
                .foregroundStyle(.secondary)
        }
        .onChange(of: plan.model) { selected.removeAll() }
        .onChange(of: plan.cos) { selected.removeAll() }
    }

    private func detail(_ row: ShootingSession.Representative) -> some View {
        let person = row.edit.person!, frame = row.frame
        let model = profiles.first { $0.id.uuidString == person.model }?.profile?.cn ?? "未知模特"
        let ids = [person.cos?.work, person.cos?.character, person.cos?.costume].compactMap { $0 }.filter { !$0.isEmpty }
        let labels = ids.map { id in catalog.first { $0.id == id }?.name ?? id }
        let cues = frame.backgrounds.sorted() + frame.props.sorted()
        let light = frame.background.map { "背景亮度 \(Int($0.mean * 100))%" } ?? ""
        return VStack(alignment: .leading, spacing: 4) {
            Text(frame.shot.main + " · " + (frame.shot.capture?.captured ?? "时间未知")).bold()
            Text(([person.role.title, model, person.look] + labels).filter { !$0.isEmpty }.joined(separator: " · "))
            Text((cues + [light]).filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
            Text("场次 " + (person.session.isEmpty ? "未定" : person.session) + " → " + plan.name)
        }.lineLimit(1).truncationMode(.middle)
    }

    private func item(_ row: ShootingSession.Representative, number: Int) -> some View {
        HStack {
            Toggle("选择", isOn: Binding(get: { row.changes && selected.contains(row.id) }, set: {
                if $0 { selected.insert(row.id) } else { selected.remove(row.id) }
            })).labelsHidden().disabled(!row.changes)
            VerifiedSubjectThumbnail(browser: browser, shot: row.frame.shot, edit: row.edit)
            detail(row)
            Spacer()
            VStack {
                Button("逐人核对") {
                    browser.showPeople(row.frame.shot, selected: row.id)
                }
                Button("从此图拆分") {
                    if let tail = sessions[position].split(before: number) {
                        sessions.insert(tail, at: position + 1)
                        open(position + 1, freshName: true)
                    }
                }.disabled(number == 0)
            }
        }
    }

    private func review(_ session: ShootingSession) -> some View {
        let rows = session.representatives(for: plan)
        let numbers = Dictionary(uniqueKeysWithValues: session.frames.enumerated().map { ($1.id, $0) })
        let changed = rows.filter { $0.changes && selected.contains($0.id) }
        let affected = Set(changed.map(\.frame.id))
        return VStack(alignment: .leading) {
            fields
            HStack {
                Button("选中无冲突的单主体") {
                    selected = Set(rows.filter { $0.changes && $0.frame.subjects.count == 1 }.map(\.id))
                }
                Button("清空选择") { selected.removeAll() }
                Spacer()
                Button("确认 \(affected.count) 张 · \(changed.count) 人次") {
                    do {
                        guard let access, generation == browser.analysisGeneration,
                              try browser.currentAnalysisAccess() == access else { throw fault("分析范围已变化，请刷新") }
                        try browser.db.confirmSession(session, plan, selected: Set(changed.map(\.id)), access: access)
                        refresh("本批已保存，可撤销。人物版本更新后需重新核对参考样本。")
                    } catch { message = error.localizedDescription }
                }.disabled(changed.isEmpty || plan.name.isEmpty)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8, pinnedViews: .sectionHeaders) {
                    ForEach(ShootingSession.Representative.Kind.allCases, id: \.self) { kind in
                        let group = rows.filter { $0.kind == kind }
                        if !group.isEmpty {
                            Section {
                                ForEach(group) { row in item(row, number: numbers[row.frame.id]!) }
                            } header: {
                                Text(kind.rawValue + " · \(group.count) 人次").bold()
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(5).background(.regularMaterial)
                            }
                        }
                    }
                }
            }.id(session.id)
        }
    }

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("当前列表 · \(sessions.count) 场建议").bold()
                Text("拆分和合并仅调整建议。请确认新场次名称，合照逐人勾选。")
                Spacer()
                Button("刷新") { refresh() }.disabled(busy)
                Button("撤销最近一批") {
                    do { try browser.db.undoSession(); refresh("已整批撤销") }
                    catch { message = error.localizedDescription }
                }.disabled(busy)
            }
            if sessions.indices.contains(position) {
                HStack {
                    VStack {
                        List(Array(sessions.enumerated()), id: \.element.id) { i, session in
                            let frames = session.frames
                            Button {
                                open(i)
                            } label: {
                                VStack(alignment: .leading) {
                                    Text("第 \(i + 1) 场 · \(frames.count) 张").bold()
                                    Text(frames[0].shot.capture?.captured ?? "时间未知")
                                    Text(frames[0].shot.main).font(.caption).lineLimit(1)
                                }.padding(4).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(position == i ? Color.accentColor.opacity(0.25) : Color.clear)
                            }.buttonStyle(.plain)
                        }
                        Button("与下一场合并") {
                            let next = sessions.remove(at: position + 1)
                            sessions[position].merge(next)
                            open(position)
                        }.disabled(position + 1 >= sessions.count)
                    }.frame(width: 185)
                    review(sessions[position])
                }
            } else {
                Text(busy ? "正在整理…" : "请先在「标注」中保存主要或次要人物框。身份可以未知。")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Text(message.isEmpty ? "橙框是所选主体。清晰只表示人脸检测清晰。冲突请逐人核对。" : message)
                    .foregroundStyle(message.isEmpty ? Color.secondary : Color.orange)
                Spacer()
                Button(busy ? "停止并关闭" : "完成") { flag.stop(); browser.closeWorkspace() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).onAppear { refresh() }.onDisappear { flag.stop() }
    }
}

extension Browser {
    func showSessions() {
        openWorkspace("拍摄场次与批量确认", editsPeople: true, SessionPanel(browser: self, photos: list))
    }
}
