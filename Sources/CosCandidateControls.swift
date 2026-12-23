import SwiftUI

struct CosCandidateControls: View {
    struct Selection: Hashable {
        let version: UUID?
        let box: [Double]
        let role: Occurrence.Role
    }

    let browser: Browser
    let shot: Shot
    let edit: PeopleEdit?
    let catalog: [CosEntry]
    @Binding var person: Occurrence
    @State private var rejected = Set<String>()
    @State private var result: CosCandidates?
    @State private var message = ""
    @State private var busy = false
    @State private var stop = StopFlag()

    private func compare() {
        message = ""
        result = nil
        do {
            let vetoes = try edit.map { try browser.db.cosRejections($0.id) } ?? []
            rejected = vetoes
            let service = browser.semantic
            let library = browser.db.cosLibrary
            let subject = person
            guard let settings = service.settings, !settings.paused else {
                throw fault("请先在本机启用并继续语义分析")
            }
            guard try !library.references().isEmpty else {
                throw fault("请先在角色资料库授权 AI 参考，或选择已确认角色的实拍。")
            }
            let access = try browser.currentAnalysisAccess()
            let generation = browser.analysisGeneration
            let flag = StopFlag()
            stop = flag
            busy = true
            service.queries.async {
                let work = Result {
                    let encoder = try settings.characterEncoder(resources: service.resources, access: access)
                    let matcher = CosMatcher(library: library, access: access, encoder: encoder)
                    return try matcher.candidates(on: shot, person: subject, rejected: vetoes, confirmed: { grant in
                        try DispatchQueue.main.sync { try browser.db.referenceIsCurrent(grant) }
                    }, authorized: {
                        try browser.analysisAllowed(access, generation, flag)
                    })
                }
                DispatchQueue.main.async {
                    guard !flag.value else { return }
                    busy = false
                    do {
                        guard generation == browser.analysisGeneration, try browser.currentAnalysisAccess() == access,
                              subject.box == person.box, subject.frame == browser.db.annotationFrame(shot)
                        else { throw fault("授权或画面已变化，请重新核对") }
                        result = try work.get()
                    } catch { message = error.localizedDescription }
                }
            }
        } catch { message = error.localizedDescription }
    }

    private func authorize(_ saved: PeopleEdit) {
        guard let source = cosGrantSource("仅使用此人的已保存区域及已确认的角色资料。", initial: shot.main) else { return }
        do {
            try browser.db.authorizeReference(saved, on: shot, source: source, access: browser.currentAnalysisAccess())
            message = "已授权实拍参考，可在角色资料库中查看或撤销。"
        } catch { message = error.localizedDescription }
    }

    private func reject(_ label: String, for edit: PeopleEdit, enabled: Bool) {
        do {
            try browser.db.rejectCos(label, for: edit, on: shot, rejected: enabled)
            rejected = try browser.db.cosRejections(edit.id)
            result = nil
            message = "本机已更新否决记录，请重新查看候选。"
        } catch { message = error.localizedDescription }
    }

    private var observed: PeopleEdit? {
        guard let edit, edit.person?.box == person.box, person.role.isSubject,
              edit.person?.role.isSubject == true else { return nil }
        return edit
    }

    private func ranking(_ kind: CosEntry.Kind, _ rank: CosRanking, _ field: WritableKeyPath<CosSelection, String>) -> some View {
        VStack(alignment: .leading) {
            Text(kind.rawValue + "候选").bold()
            if let reason = rank.unknown {
                if reason == .rankOnly { Text(reason.rawValue).foregroundStyle(.secondary) }
                else { Text("建议保留未知 · " + reason.rawValue).foregroundStyle(.orange) }
            }
            ForEach(rank.unknown == .rankOnly ? rank.matches : rank.matches.sorted { $0.focused && !$1.focused }) { hit in
                if let item = catalog.first(where: { $0.id == hit.id }) {
                    HStack {
                        Image(decorative: hit.image, scale: 1).resizable().scaledToFit().frame(width: 80, height: 80)
                        VStack(alignment: .leading) {
                            Button((hit.focused ? "★ " : "") + item.name + " · " + item.id) {
                                var selection = person.cos ?? CosSelection()
                                selection[keyPath: field] = item.id
                                person.cos = selection
                            }
                            Text(hit.reference.kind.rawValue + String(format: " · %.3f", hit.score))
                            if rank.unknown != .rankOnly, hit.score < 0.45 { Text("低分，仅供核对").foregroundStyle(.orange) }
                            if let edit, edit.person?.box == person.box, edit.person?.cos?[keyPath: field] != item.id {
                                Button("否决此候选") { reject(item.id, for: edit, enabled: true) }
                            }
                            Text(hit.reference.source + " · " + hit.reference.entry).foregroundStyle(.secondary)
                            let colors = hit.reference.colorEvidence(for: observed)
                            if !colors.isEmpty { Text(colors) }
                            if let traits = item.traits, !traits.isEmpty {
                                Text("资料特征 · " + traits.joined(separator: "、")).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(busy ? "正在比对…" : "查看此人角色候选 · 本机实验", action: compare).disabled(busy)
            if let edit, edit.person == person, person.cos?.character.isEmpty == false,
               person.role == .primary || person.role == .secondary {
                Button("授权此人为真人参考…") { authorize(edit) }.disabled(busy)
            }
            if let edit, !rejected.isEmpty {
                Menu("撤回本机否决…") {
                    ForEach(rejected.sorted(), id: \.self) { id in
                        Button(id) { reject(id, for: edit, enabled: false) }
                    }
                }.disabled(busy)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.orange) }
            if let result {
                Text("人物框与参考图的余弦相似度，不代表正确概率。★ 为关注作品。点名称仅填入该项，核对后再保存。")
                    .foregroundStyle(.secondary)
                if let colors = observed?.person?.colors, colors.hair != nil {
                    Text("本图已保存 · " + colors.summary).bold()
                    Text("仅对照人工颜色，不影响相似度。").foregroundStyle(.secondary)
                }
                if result.skipped > 0 {
                    Text("已跳过同图、授权或内容无法核验的参考 \(result.skipped) 份。").foregroundStyle(.orange)
                }
                ranking(.work, result.work, \.work)
                ranking(.character, result.character, \.character)
                ranking(.costume, result.costume, \.costume)
                Button("收起候选") { self.result = nil }
            }
        }.onAppear {
            if let edit {
                do { rejected = try browser.db.cosRejections(edit.id) }
                catch { message = error.localizedDescription }
            }
        }.onDisappear { stop.stop() }
    }
}
