import SwiftUI

extension Browser {
    func showModels(_ id: UUID? = nil) {
        openWorkspace("模特档案", editsPeople: true, ModelStudio(browser: self, initial: id))
    }

    var loadedPortraits: [String: Shot] {
        var result = [String: Shot]()
        for shot in combined.photos.isEmpty ? library : combined.photos {
            if let key = db.annotationFrame(shot) { result[key] = shot }
        }
        return result
    }
}

struct AppearanceGallery: View {
    let browser: Browser
    let records: [PeopleEdit]
    let photos: [String: Shot]
    let catalog: [String: CosEntry]
    let names: [String: String]

    var body: some View {
        let ordered = records.sorted { $0.person?.representative == true && $1.person?.representative != true }
        let visible = ordered.filter { photos[$0.person!.frame] != nil }
        HStack {
            Label("出镜记录 · \(records.count)", systemImage: "photo.stack").font(.headline)
            if visible.count < records.count {
                Text("另有 \(records.count - visible.count) 条未载入 · 请载入对应层").foregroundStyle(.secondary)
            }
        }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 270), spacing: 14)], spacing: 16) {
            ForEach(visible) { row in
                let person = row.person!
                let shot = photos[person.frame]!
                Button {
                    browser.showPeople(shot, selected: row.id)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Representative(width: nil, height: 205, shot: shot)
                            .frame(maxWidth: .infinity).background(Color(nsColor: bg), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(alignment: .topLeading) {
                                if person.representative {
                                    Label("代表照", systemImage: "star.fill").font(.caption.bold())
                                        .padding(6).background(.ultraThinMaterial, in: Capsule()).padding(6)
                                }
                            }
                        let cos = person.cos ?? CosSelection()
                        let caption = [names[person.model], catalog[cos.work]?.name, catalog[cos.character]?.name,
                                       catalog[cos.costume]?.name].compactMap { $0 }.joined(separator: " · ")
                        Text(caption.isEmpty ? "未标注角色" : caption).bold().lineLimit(2)
                        Text([person.session, person.look, shot.main].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }.padding(9).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain).help("打开原图并定位此人")
            }
        }
    }
}

private struct ModelStudio: View {
    let browser: Browser
    let initial: UUID?
    @State private var profiles = [PeopleEdit]()
    @State private var selected: PeopleEdit?
    @State private var draft = ModelProfile()
    @State private var query = ""
    @State private var notice = ""
    @State private var editing = false
    @State private var records = [PeopleEdit]()
    @State private var catalog = [String: CosEntry]()
    @State private var photos = [String: Shot]()

    private func choose(_ row: PeopleEdit?) {
        selected = row
        draft = row?.profile ?? ModelProfile()
        editing = row == nil
        notice = ""
        records = []
        do {
            if let row { records = try browser.db.records(for: row.id) }
        } catch { notice = error.localizedDescription }
    }

    private func save() {
        do {
            let row = try browser.db.saveProfile(draft, replacing: selected)
            profiles = try browser.db.profiles()
            query = ""
            choose(row)
        } catch { notice = error.localizedDescription }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("模特 · \(profiles.count)").font(.title2.bold())
                Spacer()
                Button("新建档案") { choose(nil) }.disabled(editing)
            }
            TextField("查找 CN 或别名", text: $query)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(profiles.filter { $0.profile!.matchesName(query) }) { row in
                        Button { choose(row) } label: {
                            HStack(spacing: 10) {
                                Text(String(row.profile!.cn.prefix(1))).font(.title2.bold()).frame(width: 40, height: 40)
                                    .background(Color.accentColor.opacity(0.2), in: Circle())
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(row.profile!.cn).bold()
                                    Text(row.profile!.aliases).font(.caption).foregroundStyle(.secondary)
                                }.lineLimit(1)
                                Spacer()
                            }.padding(8).background(selected?.id == row.id ? Color.accentColor.opacity(0.16) : .clear,
                                                    in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain)
                    }
                }
            }.disabled(editing)
            Divider()
            HStack {
                Button("角色资料库") { browser.showCharacters() }
                Button("人脸匹配") { browser.showFaces() }
            }.disabled(editing && draft != ModelProfile())
        }.frame(width: 234)
    }

    var body: some View {
        HStack(spacing: 22) {
            sidebar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !notice.isEmpty { Text(notice).foregroundStyle(.orange) }
                    if editing {
                        Text(selected == nil ? "新建模特档案" : "编辑模特档案").font(.title.bold())
                        TextField("CN（必填）", text: $draft.cn)
                        TextField("别名", text: $draft.aliases)
                        TextField("主页", text: $draft.homepage)
                        TextField("备注", text: $draft.notes)
                        HStack {
                            Button("取消") { choose(selected ?? profiles.first) }
                            Button("保存档案", action: save).buttonStyle(.borderedProminent)
                        }
                    } else {
                        HStack {
                            Text(draft.cn).font(.largeTitle.bold())
                            Text(draft.aliases).foregroundStyle(.secondary)
                            Spacer()
                            Button("编辑档案") { editing = true }
                        }
                        if !draft.homepage.isEmpty { Text(draft.homepage).textSelection(.enabled) }
                        if !draft.notes.isEmpty { Text(draft.notes).foregroundStyle(.secondary) }
                        Divider()
                        AppearanceGallery(browser: browser, records: records, photos: photos, catalog: catalog, names: [:])
                        if records.isEmpty { Text("在选片时按 M 框选人物，选择此模特并保存。").foregroundStyle(.secondary) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
        }.padding(24).onAppear {
            do {
                profiles = try browser.db.profiles()
                photos = browser.loadedPortraits
                choose(profiles.first { $0.id == initial } ?? profiles.first)
                catalog = try browser.db.cosLibrary.entries().indexed
            } catch { notice = error.localizedDescription }
        }
    }
}
