import SwiftUI

struct PhotoSetOrganizer {
    let day: PhotoSetDay
    let groups: [SemanticPhotoSet]
    let current: SemanticPhotoSet
    var selected = Set<String>()
    var anchor: Int?
    var previewIndex: Int?
    var viewing: Shot? { previewIndex.map { current.photos[$0] } }

    var destinations: [SemanticPhotoSet] {
        groups.filter { !$0.isPending && $0.id != current.id }
    }

    var canSplit: Bool {
        !selected.isEmpty && (current.isPending || selected.count < current.photos.count)
    }

    var coverCandidate: Shot? {
        guard !current.isPending else { return nil }
        if let viewing { return viewing }
        guard selected.count == 1 else { return nil }
        return current.photos.first { selected.contains($0.cacheID) }
    }

    var recommendedTarget: SemanticPhotoSet? {
        guard current.isPending, let first = selected.first, let id = current.recommendations[first],
              selected.allSatisfy({ current.recommendations[$0] == id }) else { return nil }
        return groups.first { $0.id == id && !$0.isPending }
    }

    mutating func toggle(_ shot: Shot, extending: Bool) {
        let photos = current.photos
        guard let i = photos.firstIndex(where: { $0.cacheID == shot.cacheID }) else { return }
        if extending, let anchor {
            selected.formUnion(photos[min(i, anchor)...max(i, anchor)].map(\.cacheID))
        } else if !selected.insert(shot.cacheID).inserted {
            selected.remove(shot.cacheID)
        }
        anchor = i
        previewIndex = nil
    }

    init?(date: String?, catalog: PhotoSetCatalog, selecting id: String? = nil) {
        let photos = catalog.allGroups.filter { $0.day == date }
        let cards = photos.filter { !$0.isPending }
        var groups = cards
        let pending = photos.first(where: \.isPending)
        if var group = pending {
            group.redirectRecommendations(among: cards)
            groups.append(group)
        }
        guard let current = groups.first(where: { $0.id == id }) ?? groups.first else { return nil }
        self.groups = groups
        self.current = current
        day = PhotoSetDay(date: date, cards: cards.indices, pending: pending?.photos.count ?? 0,
                          total: photos.reduce(0) { $0 + $1.photos.count })
    }
}

private extension SemanticPhotoSet {
    // A recommendation may still name a source that was merged away.
    // Offer a surviving destination only if the day's evidence agrees.
    mutating func redirectRecommendations(among cards: [SemanticPhotoSet]) {
        let missing = Set(recommendations.values).subtracting(cards.map(\.id))
        guard !missing.isEmpty else { return }
        var targets = [String: Set<String>]()
        for card in cards {
            for key in card.adjusted {
                guard let proposed = card.evidence[key]?.setID, missing.contains(proposed) else { continue }
                targets[proposed, default: []].insert(card.id)
            }
        }
        recommendations = recommendations.compactMapValues { id in
            if !missing.contains(id) { return id }
            guard let matches = targets[id], matches.count == 1 else { return nil }
            return matches.first
        }
    }
}

struct PhotoSetOrganizerPanel: View {
    let pipeline: Pipeline
    let session: PhotoSetSession
    let organizer: PhotoSetOrganizer
    private let tint = Color(nsColor: gold)

    private var header: some View {
        HStack(spacing: 12) {
            Text(organizer.day.title).font(.system(size: 26, weight: .semibold))
            Text("套图整理").foregroundStyle(tint).padding(.horizontal, 9).padding(.vertical, 5)
                .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            Button("撤销", systemImage: "arrow.uturn.backward", action: session.undo)
                .disabled(!session.canUndo).help("撤销上次调整 ⌘Z")
            Spacer()
            Text("\(organizer.day.total) 张　·　\(organizer.day.cards.count) 套").foregroundStyle(.secondary)
            if let pending = organizer.groups.first(where: \.isPending) {
                Button("\(pending.photos.count) 张待整理") { session.openGroup(pending.id) }.foregroundStyle(tint)
            }
        }.lineLimit(1)
    }

    private func rail(_ width: CGFloat) -> some View {
        let compact = width < 740
        let itemWidth: CGFloat = compact ? 112 : width < 1000 ? 128 : 170
        return ScrollView(compact ? .horizontal : .vertical) {
            let layout = compact ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
            layout {
                ForEach(organizer.groups) { group in
                    let active = group.id == organizer.current.id
                    let outline = RoundedRectangle(cornerRadius: 8)
                    Button { session.openGroup(group.id) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            WorkspaceThumbnail(pipeline: pipeline, shot: group.cover, fill: true, onFailure: session.failedCover)
                                .frame(width: itemWidth - 16, height: compact ? 48 : 78)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                            HStack(spacing: 8) {
                                Text(group.name).fontWeight(.semibold)
                                Text("\(group.photos.count)")
                            }.lineLimit(1)
                        }
                        .padding(8).foregroundStyle(active ? tint : Color.primary)
                        .background(active ? tint.opacity(0.1) : Color.white.opacity(0.07), in: outline)
                        .overlay(outline.strokeBorder(active ? tint.opacity(0.25) : Color.clear))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
        .frame(width: compact ? nil : itemWidth, height: compact ? 96 : nil)
    }

    private var actions: some View {
        let all = organizer.selected.count == organizer.current.photos.count
        return HStack(spacing: 10) {
            Button(all ? "取消全选" : "全选", action: all ? session.clearSelection : session.selectAll)
            if organizer.selected.isEmpty {
                Text("点图放大 · 勾选左上角可调整归属 · Shift 连选").font(.system(size: 12)).foregroundStyle(.secondary)
                if !organizer.current.isPending && !organizer.destinations.isEmpty {
                    Spacer()
                    Menu("整套合并到…") {
                        ForEach(organizer.destinations) { group in
                            Button(group.name) { session.merge(into: group.id) }
                        }
                    }.fixedSize()
                }
            } else {
                Text("\(organizer.selected.count) 张").fontWeight(.semibold).foregroundStyle(tint)
                Button("取消", action: session.clearSelection)
                if organizer.coverCandidate != nil {
                    Button("设为封面", action: session.setCover)
                }
                if let target = organizer.recommendedTarget {
                    Button("接受建议 · " + target.name, action: session.acceptRecommendation).foregroundStyle(tint)
                }
                if organizer.canSplit {
                    Button(action: session.split) {
                        Text(organizer.current.isPending ? "新建套图" : "拆为新套")
                            .fontWeight(.semibold).foregroundStyle(.black).padding(.horizontal, 12).frame(height: 24)
                            .background(tint, in: RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain)
                }
                if !organizer.current.isPending || organizer.groups.count > 1 {
                    Menu("移入…") {
                        ForEach(organizer.destinations) { group in
                            Button(group.name) { session.move(to: group.id) }
                        }
                        if !organizer.current.isPending { Button("待整理") { session.move(to: nil) } }
                    }.fixedSize()
                }
            }
        }
        .frame(minHeight: 30).padding(.bottom, 10).frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func time(_ shot: Shot) -> String {
        guard let captured = shot.capture?.captured, captured.count >= 19 else { return "时间未知" }
        return String(captured.dropFirst(11).prefix(8))
    }

    private func basis(_ shot: Shot) -> String {
        let basis = organizer.current.evidence[shot.cacheID]?.basis
        if organizer.current.adjusted.contains(shot.cacheID), basis?.needsReview != true { return "手动调整" }
        if let id = organizer.current.recommendations[shot.cacheID],
           let target = organizer.groups.first(where: { $0.id == id }) { return "建议移入" + target.name }
        switch basis {
        case .annotation: return "人工标注"
        case .direct: return "人脸与画面"
        case .neighbors: return "前后照片推断"
        case .linked: return "跟随原片"
        case .editDateConflict: return "拍摄日冲突，请核对原片"
        case .possibleEdit: return "可能是成片，请核对原片"
        case .ambiguousEdit: return "多个可能原片，请核对"
        case .conflict: return "线索冲突"
        default: return "线索不足"
        }
    }

    private func tile(_ shot: Shot) -> some View {
        let selected = organizer.selected.contains(shot.cacheID)
        let outline = RoundedRectangle(cornerRadius: 7)
        return Button { session.preview(shot) } label: {
            WorkspaceThumbnail(pipeline: pipeline, shot: shot).aspectRatio(0.8, contentMode: .fit)
                .clipShape(outline)
                .overlay(alignment: .topTrailing) {
                    if !organizer.current.isPending, organizer.current.cover.cacheID == shot.cacheID {
                        Text("封面").font(.system(size: 11)).foregroundStyle(.black)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(tint, in: RoundedRectangle(cornerRadius: 4)).padding(7)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    let explain = organizer.current.isPending || organizer.current.adjusted.contains(shot.cacheID)
                        || organizer.current.evidence[shot.cacheID]?.supportingIdentities.isEmpty == false
                    Text(explain ? basis(shot) : time(shot)).font(.system(size: 11)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 5)).padding(5)
                }
                .overlay(outline.strokeBorder(selected ? tint : Color.white.opacity(0.07), lineWidth: selected ? 2 : 1))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityLabel("放大查看，" + time(shot) + "，" + basis(shot))
        .help(basis(shot))
        .overlay(alignment: .topLeading) {
            Button { session.toggle(shot, extending: NSEvent.modifierFlags.contains(.shift)) } label: {
                Image(systemName: "checkmark").font(.system(size: 13, weight: .bold))
                    .foregroundStyle(selected ? .black : .clear).frame(width: 22, height: 22)
                    .background(selected ? tint : .black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? tint : .white.opacity(0.8), lineWidth: 1.5))
                    .padding(7).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(selected ? "取消选择" : "选中照片")
        }
    }

    private func viewer(_ shot: Shot, index: Int) -> some View {
        ZStack {
            Color.black.opacity(0.88).onTapGesture(perform: session.closePreview)
            VStack(spacing: 14) {
                WorkspaceThumbnail(pipeline: pipeline, shot: shot).id(shot.cacheID)
                let references = session.previewReferences
                if !references.isEmpty {
                    HStack(spacing: 12) {
                        Text("参考照片").foregroundStyle(.secondary)
                        ForEach(references, id: \.cacheID) { photo in
                            WorkspaceThumbnail(pipeline: pipeline, shot: photo).frame(width: 56, height: 64)
                            Text(time(photo)).monospacedDigit()
                        }
                    }
                }
                HStack(spacing: 10) {
                    Button { session.stepPreview(-1) } label: { Image(systemName: "arrow.left") }
                    Text("\(time(shot))　\(index + 1) / \(organizer.current.photos.count)").monospacedDigit()
                    Button { session.stepPreview(1) } label: { Image(systemName: "arrow.right") }
                    Text(basis(shot)).foregroundStyle(tint)
                    Spacer()
                    if !organizer.current.isPending { Button("设为封面", action: session.setCover) }
                    Button(organizer.selected.contains(shot.cacheID) ? "取消选择" : "选中调整") { session.toggle(shot) }
                    Button("关闭", action: session.closePreview)
                }
            }.padding(14).background(Color(nsColor: panelColor), in: RoundedRectangle(cornerRadius: 16)).padding(24)
        }
    }

    var body: some View {
        let group = organizer.current
        GeometryReader { geometry in
            let width = geometry.size.width
            let compact = width < 740
            let split = compact ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 24))
            VStack(spacing: compact ? 14 : 22) {
                header
                split {
                    rail(width)
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text(group.name).font(.system(size: 17, weight: .semibold))
                            Text("\(group.photos.count) 张　\(group.timeRange)").foregroundStyle(.secondary)
                        }
                        actions
                        ScrollView {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 110 : 136), spacing: 8)], spacing: 8) {
                                ForEach(group.photos, id: \.cacheID) { photo in
                                    tile(photo)
                                }
                            }
                        }.id(group.id)
                    }
                }
            }
            .monospacedDigit().padding(.top, 24).padding(.horizontal, min(48, max(18, width * 0.03)))
            .frame(maxWidth: 1556).frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: bg))
        .allowsHitTesting(organizer.viewing == nil)
        .overlay {
            if let shot = organizer.viewing, let index = organizer.previewIndex { viewer(shot, index: index) }
        }
    }
}
