#if LUMA2
import SwiftUI
import Combine

private let mint = Color(nsColor: accent)
private let quiet = Color(nsColor: sub)

private struct Portrait: View {
    let session: PeopleSession
    let face: PeopleFace
    let size: CGFloat
    var selected = false
    var excluded = false
    var square = false
    var number: Int?
    @State private var image: CGImage?
    @State private var done = false

    var body: some View {
        let edge = square ? AnyShape(RoundedRectangle(cornerRadius: 10, style: .continuous)) : AnyShape(Circle())
        ZStack {
            Color(nsColor: over)
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else if done || face.shot == nil {
                VStack(spacing: 5) {
                    Image(systemName: "person.crop.circle").font(.system(size: size * 0.31, weight: .light))
                    if size >= 70 {
                        let status = face.shot == nil ? "未载入" : "无预览" + (number.map { " · \($0)" } ?? "")
                        Text(status).font(.caption)
                    }
                }.foregroundStyle(quiet)
            } else if size >= 70 {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: size, height: size).clipShape(edge)
        .overlay { edge.stroke(.white.opacity(0.08), lineWidth: 1) }
        .overlay {
            if selected { edge.stroke(excluded ? .red : mint, lineWidth: 2).padding(-3) }
        }
        .overlay(alignment: square ? .topLeading : .bottomTrailing) {
            if selected {
                Image(systemName: excluded ? "minus.circle.fill" : "checkmark.circle.fill").font(.system(size: 21, weight: .semibold))
                    .symbolRenderingMode(.palette).foregroundStyle(Color(nsColor: bg), excluded ? .red : mint)
                    .background(Color(nsColor: panelColor), in: Circle()).padding(square ? 7 : 1)
            }
        }
        .task(id: face.id + face.frame) {
            image = nil
            done = false
            let portrait = await session.portrait(face)
            if !Task.isCancelled { image = portrait; done = true }
        }
        .onDisappear { image = nil }
    }
}

private struct NameField: View {
    let group: PeopleGroup
    let save: (String) -> Void
    @State private var value = ""
    @State private var editing = false
    @FocusState private var focus: Bool
    @State private var hover = false

    var body: some View {
        Group {
            if editing {
                TextField("人物组名", text: $value).focused($focus)
                    .multilineTextAlignment(.center)
                    .onAppear { focus = true }
                    .onSubmit { editing = false; save(value) }
                    .onExitCommand { editing = false }
                    .onChange(of: focus) { _, on in if !on { editing = false } }
                    .help("回车保存组名，Esc 取消")
            } else {
                Button {
                    value = group.name
                    editing = true
                } label: {
                    Text(group.title).lineLimit(1).truncationMode(.tail)
                        .fontWeight(group.name.isEmpty ? .regular : .medium)
                        .foregroundStyle(hover ? mint : group.name.isEmpty ? quiet : Color(nsColor: ink))
                        .padding(.horizontal, 4).frame(maxWidth: .infinity, minHeight: 24)
                        .background(hover ? Color(nsColor: over) : .clear, in: RoundedRectangle(cornerRadius: 5))
                }.buttonStyle(.plain).onHover { hover = $0 }
                    .help("点击修改组名 · " + group.title).accessibilityLabel("修改组名，" + group.title)
            }
        }.frame(height: 25)
    }
}

private struct GroupTile: View {
    let session: PeopleSession
    let group: PeopleGroup
    let selected: Bool
    let size: CGFloat
    @State private var hover = false
    @FocusState private var focus: Bool
    @FocusState private var menuFocus: Bool

    var body: some View {
        VStack(spacing: 0) {
            Button {
                if session.showingIgnored { session.restore(group) } else { session.toggle(group) }
            } label: {
                Portrait(session: session, face: group.cover, size: size, selected: selected,
                         excluded: session.selection.excluded.contains(group.id), number: group.number)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain).focused($focus)
            .help(session.managing ? group.title + " · \(group.count) 张人脸" : group.name)
            .accessibilityLabel((session.showingIgnored ? "恢复" : "选择") + group.title)
            .accessibilityValue(session.selection.excluded.contains(group.id) ? "排除" : selected ? "已选" : "未选")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .overlay(alignment: .topTrailing) {
                if session.managing && !session.showingIgnored {
                    Button { session.open(group) } label: {
                        Image(systemName: "ellipsis.circle.fill").font(.title3)
                            .symbolRenderingMode(.palette).foregroundStyle(mint, Color(nsColor: panelColor))
                    }.buttonStyle(.plain).focused($menuFocus)
                        .opacity(hover || focus || menuFocus ? 1 : 0)
                        .offset(x: 3, y: -2).help("整理人脸")
                        .accessibilityLabel("整理人脸，" + group.title)
                }
            }
            if session.showingIgnored {
                Button("恢复 \(group.count) 张") { session.restore(group) }.help(group.title)
            } else if session.managing {
                NameField(group: group) { session.rename(group, $0) }
                    .font(.callout).frame(width: size + 9).padding(.top, 2)
                Text("\(group.count) 张人脸").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }.onHover { hover = $0 }
    }
}

private struct FaceTile: View {
    let session: PeopleSession
    let face: PeopleFace
    let cover, selected: Bool
    private var title: String { (cover ? "封面 · " : "") + (face.shot?.main ?? "未载入") }

    var body: some View {
        Button { session.check(face, extending: NSEvent.modifierFlags.contains(.shift)) } label: {
            Portrait(session: session, face: face, size: session.memberSize, selected: selected, square: true)
                .overlay(alignment: .bottomTrailing) {
                    if cover {
                        Image(systemName: "star.fill").foregroundStyle(mint)
                            .padding(4).background(.black.opacity(0.7), in: Circle()).padding(3)
                    }
                }
        }.buttonStyle(.plain).accessibilityLabel("选择人脸，" + title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .contextMenu {
                if session.managing { Button("忽略这张人脸") { session.ignore(face) } }
                Button("设为封面") { session.cover(face) }.disabled(cover)
                if face.shot != nil { Button("在原图中标注此人") { session.annotate(face) } }
            }
            .help(title + (face.candidate == nil ? "" : " · 候选模特 " + session.candidateName) + " · 右键设封面或标注")
    }
}

private struct ModePicker: View {
    @ObservedObject var session: PeopleSession
    var body: some View {
        Picker("匹配人物", selection: $session.mode) {
            Text("全部同框").tag(PeopleMode.all)
            Text("任意一人").tag(PeopleMode.any)
        }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(session.locked)
    }
}

private struct SelectedPeople: View {
    @ObservedObject var session: PeopleSession
    var merging = false
    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(merging ? (session.mergeDraft?.selected ?? []) : session.selection.groups) { item in
                    Button {
                        if merging { session.toggleMerge(item) } else { session.removeFromSelection(item.id) }
                    } label: {
                        HStack(spacing: 6) {
                            Portrait(session: session, face: item.cover, size: 26)
                            if session.managing || merging {
                                Text(item.title).lineLimit(1).frame(maxWidth: 102)
                            } else if session.selection.excluded.contains(item.id) {
                                Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                            }
                            Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(quiet)
                        }.padding(.leading, 3).padding(.trailing, 10).padding(.vertical, 3)
                            .background(Color(nsColor: over), in: Capsule())
                    }.buttonStyle(.plain).help(item.name).accessibilityLabel("移除" + item.title)
                }
            }
        }.scrollIndicators(.hidden).frame(height: 36).disabled(session.busy)
    }
}

private struct DirectoryStatus: View {
    @ObservedObject var session: PeopleSession
    var body: some View {
        if !session.progress.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(session.progress).foregroundStyle(.secondary)
            }
        } else if !session.issue.isEmpty {
            HStack {
                Text(session.issue).foregroundStyle(Color(nsColor: gold)).fixedSize(horizontal: false, vertical: true)
                if session.groups.isEmpty && session.mergeDraft == nil {
                    Button("刷新", action: session.reload).buttonStyle(.borderless)
                }
            }
        } else if !session.notice.isEmpty {
            Label(session.notice, systemImage: "checkmark.circle").foregroundStyle(mint)
        }
    }
}

private struct GroupSearch: View {
    @Binding var text: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("按组名或别名查找", text: $text).textFieldStyle(.plain)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空组名")
            }
        }.padding(.horizontal, 10).frame(width: 242, height: 32)
            .background(Color(nsColor: bg), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct FaceDestinationPanel: View {
    @ObservedObject var session: PeopleSession
    @State private var moving = false
    @State private var name = ""
    @State private var targetID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("整理人脸").font(.title3.weight(.semibold))
            Text("已选 \(session.checked.count) 张 · 原组剩余 \(session.remaining) 张").monospacedDigit()
            if session.remaining == 0 {
                Text("原组至少保留一张人脸").foregroundStyle(Color(nsColor: gold))
            } else if session.checked.count > 1000 {
                Text("一次最多整理 1,000 张").foregroundStyle(Color(nsColor: gold))
            } else if session.movingCover {
                Label("移出封面后，原组改用剩余首张。", systemImage: "star.fill")
                    .foregroundStyle(Color(nsColor: gold)).fixedSize(horizontal: false, vertical: true)
            }
            Picker("移至", selection: $moving) {
                Text("新建组").tag(false)
                Text("迁移到已有组").tag(true)
            }.pickerStyle(.segmented).labelsHidden().disabled(session.locked)
                .onChange(of: moving) { _, on in if on { session.findTargets("") } }
            if moving {
                targets
            } else {
                TextField("新组名称（可选）", text: $name).textFieldStyle(.roundedBorder)
                    .disabled(session.locked)
                Button("拆出为新组") { session.split(name: name) }
                    .buttonStyle(.borderedProminent).disabled(!session.canSeparate)
                Spacer()
            }
        }.padding(16).frame(width: 274).background(Color(nsColor: bar))
            .onChange(of: session.memberTotal) { _, _ in
                moving = false
                targetID = nil
                name = ""
            }
    }

    private var targets: some View {
        Group {
            GroupSearch(text: Binding(get: { session.targetQuery }, set: { session.findTargets($0) }))
                .disabled(session.locked)
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(session.targets) { target in row(target) }
                    if session.hasMoreTargets {
                        Button("更多目标组") { session.findTargets(session.targetQuery, more: true) }
                            .disabled(session.busy)
                    } else if session.targets.isEmpty && !session.busy {
                        Text("没有匹配的其他组").foregroundStyle(.secondary)
                    }
                }
            }
            let target = session.targets.first { $0.id == targetID }
            Button("迁移所选人脸") {
                if let target { session.move(to: target) }
            }.buttonStyle(.borderedProminent)
                .disabled(!session.canSeparate || target == nil || target.flatMap(session.moveBlock) != nil)
        }
    }

    private func row(_ group: PeopleGroup) -> some View {
        let reason = session.moveBlock(group)
        return Button { targetID = group.id } label: {
            HStack(spacing: 10) {
                Portrait(session: session, face: group.cover, size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.title).lineLimit(1)
                    if let reason {
                        Text(reason).foregroundStyle(Color(nsColor: gold)).font(.caption)
                    } else {
                        Text("\(group.count) 张人脸").foregroundStyle(.secondary).font(.caption)
                    }
                }
                Spacer()
                if targetID == group.id { Image(systemName: "checkmark").foregroundStyle(mint) }
            }.padding(5).contentShape(Rectangle())
                .background(targetID == group.id ? Color(nsColor: over) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).disabled(reason != nil || session.busy)
    }
}

private struct MergePeople: View {
    @ObservedObject var session: PeopleSession
    let draft: PeopleSession.MergeDraft

    private func keeper(_ target: PeopleGroup) -> some View {
        HStack(spacing: 14) {
            Portrait(session: session, face: target.cover, size: 66, number: target.number)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("保留").foregroundStyle(mint).fontWeight(.semibold)
                    Text(target.title).font(.headline).lineLimit(1).help(target.title)
                    Text("\(target.count) 张人脸").foregroundStyle(.secondary)
                    Button("更换") { session.beginMerge() }.buttonStyle(.borderless).disabled(session.busy)
                }
                Text("保留这组的名称和封面，其他组名保留为别名。模特标注不变。").foregroundStyle(.secondary)
            }
            Spacer()
            Text("按相似度排序 · \(draft.total) 组").monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func tile(_ group: PeopleGroup) -> some View {
        let selected = draft.selected.contains { $0.id == group.id }
        return Button {
            if draft.target == nil { session.chooseKeeper(group) } else { session.toggleMerge(group) }
        } label: {
            VStack(spacing: 6) {
                Portrait(session: session, face: group.cover, size: 116, selected: selected, number: group.number)
                Text(group.title).lineLimit(1).frame(width: 125).foregroundStyle(selected ? mint : Color(nsColor: ink))
                Text("\(group.count) 张人脸").font(.caption).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).help(group.title)
            .accessibilityLabel((draft.target == nil ? "保留" : "选择合并") + group.title + "，\(group.count) 张人脸")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var candidates: some View {
        ScrollView {
            if draft.groups.isEmpty && !session.busy && session.issue.isEmpty {
                VStack(spacing: 12) {
                    if !draft.query.isEmpty {
                        Text("没有匹配的组名").foregroundStyle(.secondary)
                        Button("清空搜索") { session.mergeQuery = "" }
                    } else {
                        Text(draft.target == nil ? "暂无人物分组" : "没有可合并的其他人脸组").foregroundStyle(.secondary)
                    }
                }.padding(.top, 56)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), spacing: 14)], spacing: 24) {
                ForEach(draft.groups) { group in
                    VStack(spacing: 5) {
                        tile(group)
                        if session.managing && draft.target != nil {
                            Button("快捷合并") { session.mergeSuggestion(group) }
                            Button("不是同一个人") { session.denySuggestion(group) }.buttonStyle(.borderless)
                        }
                    }
                }
            }.padding(.top, 5)
            if draft.groups.count < draft.total {
                Button("加载更多 · \(draft.groups.count) / \(draft.total)", action: session.more)
                    .controlSize(.large).padding(.vertical, 22)
            }
        }.contentMargins(.horizontal, 29).contentMargins(.vertical, 16)
            .disabled(session.busy).id(draft.target?.id)
    }

    private func confirmation(_ target: PeopleGroup) -> some View {
        HStack(spacing: 14) {
            Text("另选 \(draft.selected.count) / 11 组").monospacedDigit()
            SelectedPeople(session: session, merging: true)
            if session.managing, let reason = session.mergeBlock {
                Text(reason).foregroundStyle(Color(nsColor: gold))
            }
            Button(action: session.merge) {
                Text("合并到「\(target.title)」").lineLimit(1).truncationMode(.middle).frame(maxWidth: 230)
            }.buttonStyle(.borderedProminent).controlSize(.large).help("保留「\(target.title)」的名称和封面")
                .disabled(draft.selected.isEmpty || session.busy || session.managing && session.mergeBlock != nil)
        }.padding(.horizontal, 32).padding(.vertical, 14).background(Color(nsColor: bar))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 15) {
                    Text(draft.target == nil ? "合并人脸" : "可能是同一个人").font(.system(size: 22, weight: .semibold))
                    Spacer()
                    GroupSearch(text: $session.mergeQuery).disabled(session.locked)
                    Button("取消", action: session.cancelMerge).disabled(session.locked)
                }
                if let target = draft.target { keeper(target) }
                else { Text("先选择要保留的人脸组，再从相似组中多选。").foregroundStyle(.secondary) }
                DirectoryStatus(session: session)
            }.padding(.horizontal, 32).padding(.top, 24).padding(.bottom, 8)
            candidates
            if let target = draft.target {
                Divider()
                confirmation(target)
            }
        }
    }
}

// SwiftUI aligns the new page to a whole tile, losing any partial scroll.
// Capture the leading item before publication and restore its offset after layout.
private struct PeopleScrollAnchor: NSViewRepresentable {
    let session: PeopleSession
    let width: CGFloat?

    final class Anchor: NSView {
        var subscription: AnyCancellable?
        var columns = 1
        var step: CGFloat = 0
        var horizontal = false
        var ids = [String]()

        func apply(_ next: [String]) {
            defer { ids = next }
            guard !ids.isEmpty, !next.isEmpty, next != ids, step > 0, let scroll = enclosingScrollView else { return }
            let point = scroll.documentVisibleRect.origin
            let offset = horizontal ? point.x : point.y
            let shifted = PeoplePositions(ids, next).offset(offset, step: step, columns: columns)
            DispatchQueue.main.async { [weak self, weak scroll] in
                guard let self, let scroll, self.ids == next else { return }
                scroll.window?.contentView?.layoutSubtreeIfNeeded()
                var target = point
                if self.horizontal { target.x = shifted } else { target.y = shifted }
                scroll.contentView.scroll(to: target)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.subscription = session.$groups.sink { [weak view] in view?.apply($0.map(\.id)) }
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {
        view.horizontal = width != nil
        view.step = width ?? session.wallSize + 15
        if width == nil {
            view.columns = max(1, Int((view.bounds.width + 8) / (session.wallSize + 17)))
        }
    }
}

struct PeopleSearchSection: View {
    @ObservedObject var session: PeopleSession

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("人物").font(.headline)
                Spacer()
                Button(action: session.manage) {
                    HStack(spacing: 3) {
                        Text(session.total > 0 ? "全部 \(session.total) 组" : "全部人物")
                        Image(systemName: "chevron.right").font(.caption.bold())
                    }
                }.buttonStyle(.borderless).disabled(session.locked)
            }
            GroupSearch(text: $session.query).disabled(session.locked)
            if !session.groups.isEmpty {
                quickChoices
            } else if session.hasEmptyDirectory {
                Text(session.query.isEmpty ? "还没有相似人脸组" : "没有匹配的组名")
                    .foregroundStyle(.secondary)
            }
            DirectoryStatus(session: session).font(.callout)
            if !session.selection.groups.isEmpty {
                HStack {
                    if session.selection.included.count > 1 { ModePicker(session: session) }
                    else { Text("点击头像依次包含、排除、取消").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    Button("清空人物", action: session.clearSelection).buttonStyle(.borderless)
                }.disabled(session.busy)
            } else if session.blocked {
                Button("移除原人物筛选", action: session.clearSelection).buttonStyle(.borderless)
            }
        }.onAppear { session.start() }
    }

    private var quickChoices: some View {
        GeometryReader { space in
            let count = max(1, floor(space.size.width / 68))
            let width = floor(space.size.width / count)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(session.groups) { group in
                        let selected = session.selection.groups.contains { $0.id == group.id }
                        GroupTile(session: session, group: group, selected: selected, size: 58)
                            .frame(width: width, height: 68)
                            .onAppear { if group.id == session.groups.last?.id { session.more() } }
                    }
                }.scrollTargetLayout()
                    .background(PeopleScrollAnchor(session: session, width: width))
            }.scrollIndicators(.hidden).scrollTargetBehavior(.viewAligned).disabled(session.busy)
        }.frame(height: 68)
    }
}

private struct ProfileLink: View {
    @ObservedObject var session: PeopleSession
    let group: PeopleGroup
    @State private var open = false
    @State private var profiles = [PeopleEdit]()
    @State private var name = ""
    @State private var choice: UUID?

    var body: some View {
        Button(group.profile == nil ? "关联模特…" : "更改关联…") {
            profiles = session.profiles()
            choice = group.profile
            name = ""
            open = true
        }.popover(isPresented: $open) {
            VStack(alignment: .leading, spacing: 12) {
                Text("关联「\(group.title)」").font(.headline)
                Picker("模特档案", selection: $choice) {
                    Text("新建档案").tag(nil as UUID?)
                    ForEach(profiles) { profile in
                        Text((profile.profile?.cn ?? "") + " · " + profile.id.uuidString.prefix(6)).tag(Optional(profile.id))
                    }
                }
                if choice == nil { TextField("新档案 CN", text: $name) }
                Text("未标注的组员仅作为候选。已确认的模特和人工样本保持不变。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("关联整组") {
                    open = false
                    session.link(group, to: choice.map(ProfileChoice.existing) ?? .new(name))
                }.disabled(choice == nil && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.padding().frame(width: 310)
        }
    }
}

private struct FaceHistory: View {
    @ObservedObject var session: PeopleSession
    @State private var shown = false

    var body: some View {
        Button {
            shown = true
            session.readHistory()
        } label: {
            Image(systemName: "clock.arrow.circlepath").font(.title3)
        }
        .buttonStyle(.borderless)
        .help("操作历史与待核对")
        .accessibilityLabel("操作历史与待核对")
        .popover(isPresented: $shown) {
            VStack(alignment: .leading, spacing: 12) {
                Text("操作历史与待核对").font(.headline)
                if let page = session.history {
                    if page.entries.isEmpty { Text("暂无已同步的操作") }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(page.entries) { entry in
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(entry.title).lineLimit(2)
                                        HStack {
                                            Text(entry.source)
                                            if let stamp = entry.at {
                                                Text(Date(timeIntervalSince1970: Double(stamp) / 1000),
                                                     format: .dateTime.month().day().hour().minute())
                                            }
                                            if let model = entry.model { Text(String(model.prefix(8))) }
                                        }.font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if let reason = entry.review {
                                        Text("待核对").foregroundStyle(.orange)
                                            .help(PeopleConflict(rawValue: reason)?.localizedDescription ?? "请核对人脸归属或操作先后。")
                                    } else if entry.undone {
                                        Text("已撤销").foregroundStyle(.secondary)
                                    } else if entry.canUndo {
                                        Button("撤销") { shown = false; session.undo(entry) }
                                            .disabled(session.busy)
                                    }
                                }
                                Divider()
                            }
                            if page.more {
                                Button("查看更早记录") { session.readHistory(earlier: true) }.disabled(session.busy)
                            }
                        }
                    }
                } else { DirectoryStatus(session: session) }
            }.padding().frame(width: 420, height: 380, alignment: .topLeading)
        }
    }
}

struct PeopleManager: View {
    @ObservedObject var session: PeopleSession
    @State private var changingKeeper = false

    private var top: some View {
        HStack(spacing: 15) {
            if session.managing {
                Picker("显示", selection: Binding(get: { session.showingIgnored }, set: session.showIgnored)) {
                    Text("全部人脸").tag(false)
                    Text("已忽略").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(session.busy)
            } else {
                Text("选择人物").font(.system(size: 22, weight: .semibold))
            }
            Text("\(session.total) 组").monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            GroupSearch(text: $session.query).disabled(session.locked)
            Button(action: session.reload) { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless).help("刷新人物列表").disabled(session.busy)
            if session.managing {
                HStack(spacing: 6) {
                    Image(systemName: "square.grid.3x3")
                    Slider(value: $session.wallSize, in: 56...122, step: 2)
                        .frame(width: 98).accessibilityLabel("头像大小")
                    Image(systemName: "square")
                }.foregroundStyle(.secondary).help("头像大小 · \(Int(session.wallSize)) 点")
                if session.hasHistory { FaceHistory(session: session) }
                Menu {
                    Button("人脸候选与样本", action: session.samples)
                    Button("模特档案", action: session.models)
                    Button("分析任务", action: session.tasks)
                } label: { Image(systemName: "ellipsis.circle").font(.title2) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("人物工具")
            } else {
                Button("返回搜索", action: session.returnToSearch).disabled(session.locked)
            }
        }
    }

    private func memberBar(_ group: PeopleGroup) -> some View {
        HStack(spacing: 12) {
            Button(action: session.back) { Label("全部人脸", systemImage: "chevron.left") }
            NameField(group: group) { session.rename(group, $0) }.font(.title3).frame(width: 170)
            Text("\(session.memberTotal) 张人脸").foregroundStyle(.secondary)
            Spacer()
            Slider(value: $session.memberSize, in: 44...120, step: 2)
                .frame(width: 104).accessibilityLabel("组内人脸大小")
                .help("组内人脸大小 · \(Int(session.memberSize)) 点")
            Button("合并人脸") { session.beginMerge(group) }.help("保留这组的名称和封面")
            Button("查看照片") { session.viewPhotos(group) }.buttonStyle(.borderedProminent)
        }.disabled(session.locked)
    }

    private var helper: some View {
        HStack {
            if session.detail != nil {
                Button("反选", action: session.invertFaces).disabled(session.busy)
                Button("清空", action: session.clearFaces).disabled(session.busy || session.checked.isEmpty)
            }
            if session.busy || !session.issue.isEmpty || !session.notice.isEmpty {
                DirectoryStatus(session: session)
            } else if session.detail != nil {
                if !session.candidateName.isEmpty { Text("关联模特 · " + session.candidateName).lineLimit(1) }
                Text("Shift 连选 · 右键设封面、忽略或标注").foregroundStyle(.secondary)
            } else if session.showingIgnored {
                Text("点恢复可让已忽略的人脸重新参与人物搜索。").foregroundStyle(.secondary)
            } else if session.managing {
                Text("点头像多选合并。选中一组后，点「整理人脸」可新建组或迁移成员。").foregroundStyle(.secondary)
            } else {
                Text("点头像依次包含、排除、取消。").foregroundStyle(.secondary)
            }
            Spacer()
            if session.blocked {
                Button("清除旧筛选", action: session.clearSelection).buttonStyle(.borderless)
            }
        }.frame(minHeight: 23)
    }

    private func keeperPicker(_ keeper: PeopleGroup) -> some View {
        HStack(spacing: 9) {
            Portrait(session: session, face: keeper.cover, size: 39)
            VStack(alignment: .leading, spacing: 3) {
                Text("保留名称和封面").font(.caption).foregroundStyle(.secondary)
                Text(keeper.title).lineLimit(1).fontWeight(.medium).frame(maxWidth: 120, alignment: .leading)
            }
            Button("更换") { changingKeeper = true }.accessibilityLabel("更换保留组")
                .popover(isPresented: $changingKeeper) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("选择保留组").font(.headline)
                        Text("其余组名保留为别名。").foregroundStyle(.secondary)
                        ScrollView {
                            VStack(spacing: 4) {
                                ForEach(session.selection.groups) { item in
                                    Button {
                                        session.keep(item)
                                        changingKeeper = false
                                    } label: {
                                        HStack {
                                            Portrait(session: session, face: item.cover, size: 44)
                                            Text(item.title).lineLimit(1)
                                            Spacer()
                                            Text("\(item.count) 张人脸").foregroundStyle(quiet)
                                            if keeper.id == item.id { Image(systemName: "checkmark").foregroundStyle(mint) }
                                        }.padding(3).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                }
                            }
                        }.frame(width: 270, height: min(320, CGFloat(session.selection.groups.count) * 54))
                    }.padding(16)
                }
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 14) {
            Text("已选 \(session.selection.groups.count) 组").fontWeight(.medium).monospacedDigit()
            Button("清空", action: session.clearSelection).buttonStyle(.borderless)
            SelectedPeople(session: session)
            if session.managing, let keeper = session.keeper {
                if session.selection.groups.count == 1 {
                    Button("可能是同一个人") { session.beginMerge(keeper) }
                    ProfileLink(session: session, group: keeper)
                    Button("忽略整组") { session.ignore(keeper) }
                    Button("整理人脸") { session.open(keeper) }.buttonStyle(.borderedProminent)
                } else {
                    if session.selection.groups.count == 2 && session.mergeBlock == nil {
                        Button("不是同一个人", action: session.denySelected)
                    }
                    keeperPicker(keeper)
                    if let reason = session.mergeBlock {
                        Text(reason).foregroundStyle(Color(nsColor: gold)).frame(maxWidth: 185)
                    }
                    Button("合并 \(session.selection.groups.count) 组", action: session.mergeSelected)
                        .buttonStyle(.borderedProminent).disabled(session.mergeBlock != nil)
                }
            } else {
                if session.selection.included.count > 1 { ModePicker(session: session) }
                Button("返回搜索", action: session.returnToSearch).buttonStyle(.borderedProminent)
            }
        }.controlSize(.large).disabled(session.busy)
            .padding(.horizontal, 20).padding(.vertical, 12).background(Color(nsColor: bar))
    }

    private var empty: some View {
        VStack(spacing: 15) {
            Image(systemName: "person.2").font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
            Text(session.query.isEmpty ? "暂无人物分组" : "没有匹配的组名").font(.title3.weight(.medium))
            if !session.query.isEmpty {
                Button("显示全部人物") { session.query = "" }
            } else if session.managing && session.source == .local {
                Button("检测当前列表或核对样本", action: session.samples)
            } else {
                Button("查看分析任务", action: session.tasks)
            }
        }.frame(maxWidth: .infinity).padding(.top, 82)
    }

    private var tiles: some View {
        ScrollView {
            if let group = session.detail {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: session.memberSize), spacing: 9)], spacing: 9) {
                    ForEach(session.members) { face in
                        FaceTile(session: session, face: face, cover: group.cover.id == face.id,
                                 selected: session.checked.contains(face.id))
                            .onAppear { if face.id == session.members.last?.id { session.more() } }
                    }
                }.disabled(session.busy)
            } else if session.groups.isEmpty {
                if session.hasEmptyDirectory { empty }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: session.wallSize + 9), spacing: 8)], spacing: 15) {
                    ForEach(session.groups) { group in
                        GroupTile(session: session, group: group, selected: session.selection.groups.contains { $0.id == group.id },
                                  size: session.wallSize)
                            .onAppear {
                                if group.id == session.groups.last?.id { session.more() }
                            }
                    }
                }.disabled(session.busy).padding(.top, 5)
                    .background { if !session.managing { PeopleScrollAnchor(session: session, width: nil) } }
            }
            let loaded = session.detail == nil ? session.groups.count : session.members.count
            let total = session.detail == nil ? session.total : session.memberTotal
            if loaded < total {
                Button("加载更多 · \(loaded) / \(total)", action: session.more)
                    .controlSize(.large).disabled(session.busy).padding(.vertical, 22)
            }
        }.contentMargins(.horizontal, 19).contentMargins(.vertical, 13)
    }

    var body: some View {
        if let draft = session.mergeDraft {
            MergePeople(session: session, draft: draft)
        } else { directory }
    }

    private var directory: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                if let group = session.detail { memberBar(group) }
                else { top }
                helper
            }.padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 8)
            HStack(spacing: 0) {
                tiles.id(session.detail?.id)
                if session.detail != nil {
                    Divider()
                    FaceDestinationPanel(session: session)
                }
            }
            if !session.selection.groups.isEmpty && session.detail == nil {
                Divider()
                selectionBar
            }
        }
    }
}
#endif
