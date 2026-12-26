#if LUMA2
import SwiftUI
import ImageIO

// Persist only the confirmed IDs. The per-group manifest and .purge journal
// remain authoritative. A plan is never permission to resume deletion.
struct PendingCleanup: Codable {
    let ids: [UUID]
    let total: Int
    static var file: URL { support.appendingPathComponent("PendingCleanup-v1.json") }

    static func remaining(in entries: [BinEntry], at url: URL = file) throws -> [Self] {
        guard fm.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        let plans: [Self]
        if let first = try? decoder.decode(Self.self, from: data) { plans = [first] }
        else { plans = try decoder.decode([Self].self, from: data) }
        var live = Set(entries.map(\.id))
        return plans.compactMap { plan in
            let ids = plan.ids.filter { live.remove($0) != nil }
            return ids.isEmpty ? nil : Self(ids: ids, total: max(ids.count, plan.total))
        }
    }

    static func record(_ chosen: [BinEntry], in entries: [BinEntry], at url: URL = file) throws {
        var plans = try remaining(in: entries, at: url)
        let covered = Set(plans.flatMap(\.ids))
        let ids = chosen.map(\.id).filter { !covered.contains($0) }
        if !ids.isEmpty { plans.append(Self(ids: ids, total: ids.count)) }
        try JSONEncoder().encode(plans).write(to: url, options: .atomic)
    }

    func targets(_ entries: [BinEntry]) -> [BinEntry] {
        let scope = Set(ids)
        return entries.filter { scope.contains($0.id) }
    }
}

// The bin owns its selection. A new receipt, a different sort order or a
// photo selected behind the workspace must never expand a cleanup.
final class BinSelection: ObservableObject {
    @Published private(set) var focus: UUID?
    @Published private(set) var marked = Set<UUID>()
    @Published var large = false
    @Published var zoom = false
    var columns = 1
    private var anchor: UUID?

    func choose(_ id: UUID, in entries: [BinEntry], modifiers: NSEvent.ModifierFlags = []) {
        if modifiers.contains(.shift), let anchor,
           let start = entries.firstIndex(where: { $0.id == anchor }),
           let end = entries.firstIndex(where: { $0.id == id }) {
            marked = Set(entries[min(start,end)...max(start,end)].map(\.id))
        } else {
            anchor = id
            if modifiers.contains(.command) {
                if !marked.insert(id).inserted { marked.remove(id) }
            } else { marked = [id] }
        }
        focus = id
        zoom = false
    }

    func selectAll(_ entries: [BinEntry]) {
        guard !large else { return }
        marked = Set(entries.map(\.id))
        if focus == nil { focus = entries.first?.id }
    }

    func targets(_ entries: [BinEntry]) -> [BinEntry] {
        entries.filter { large ? $0.id == focus : marked.contains($0.id) }
    }

    func reconcile(_ ids: [UUID]) {
        marked.formIntersection(ids)
        if let focus, !ids.contains(focus) {
            self.focus = ids.first(where: marked.contains)
            large = false
            zoom = false
        }
    }

    func step(_ delta: Int, in entries: [BinEntry], shift: Bool = false) {
        guard !entries.isEmpty else { return }
        let next = entries.firstIndex { $0.id == focus }.map { $0 + delta } ?? 0
        guard entries.indices.contains(next) else { return }
        let id = entries[next].id
        if large { focus = id; zoom = false }
        else { choose(id, in: entries, modifiers: shift ? .shift : []) }
    }

    func handle(_ event: NSEvent, in entries: [BinEntry]) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 53 where large, 5: large = false; zoom = false
        case 49, 14, 36:
            if focus == nil, let first = entries.first { choose(first.id, in: entries) }
            if focus != nil { large = event.keyCode == 49 ? !large : true; zoom = false }
        case 6 where large: zoom.toggle()
        case 123, 124, 125, 126:
            let stride = !large && event.keyCode >= 125 ? columns : 1
            step([123, 126].contains(event.keyCode) ? -stride : stride, in: entries,
                 shift: event.modifierFlags.contains(.shift))
        default: return false
        }
        return true
    }
}

extension BinEntry {
    var displayName: String {
        let names = members.map { $0.original.lastPathComponent }
        let name = names.first { rawTypes.contains(ext($0)) || otherTypes.contains(ext($0)) } ?? names.first ?? ""
        return (name as NSString).deletingPathExtension
    }

    var previewMembers: [BinMember] {
        members.filter { otherTypes.contains(ext($0.original.path)) } +
            members.filter { rawTypes.contains(ext($0.original.path)) }
    }

    // Match Shot.frameVersion for the first copy, never a same-name file
    // at the old location or a retained original on the NAS.
    var previewFrame: String? {
        guard let url = previewMembers.first?.original else { return nil }
        let key = url.deletingLastPathComponent().path + "/" + url.deletingPathExtension().lastPathComponent.lowercased()
        return recycledFrames(members)[key]?.stored
    }
}

// Serialize cold misses and cancel offscreen requests. Thumbnails are a
// display optimization only. Restore and purge verify the manifest and bytes.
actor BinReader {
    static let shared = BinReader()
    private let tiles = NSCache<NSString, CGImage>()
    init() { tiles.totalCostLimit = 48 * 1024 * 1024 }

    func read(_ entry: BinEntry, large: Bool) -> CGImage? {
        guard !Task.isCancelled, let frame = entry.previewFrame else { return nil }
        if !large, let cached = tiles.object(forKey: frame as NSString) { return cached }
        let limit = large ? 4096 : 420
        let image: CGImage?
        if !large, let bytes = try? Data(contentsOf: OfflineThumbnails.file(frame)),
           let source = CGImageSourceCreateWithData(bytes as CFData, nil),
           let tile = decode(source, limit) { image = tile }
        else { image = Self.preview(entry, limit: limit) }
        if !large, let image { tiles.setObject(image, forKey: frame as NSString, cost: image.bytesPerRow * image.height) }
        return image
    }

    static func preview(_ entry: BinEntry, limit: Int) -> CGImage? {
        for member in entry.previewMembers {
            guard !Task.isCancelled else { break }
            if let image = try? load(member, entry.id, limit) { return image }
        }
        return nil
    }

    private static func load(_ member: BinMember, _ id: UUID, _ limit: Int) throws -> CGImage? {
        let pin = try PinnedFile(member.location(id))
        let fd = openat(pin.fd, pin.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_nlink == 1, try FileStamp(info) == member.stamp else { return nil }
        if rawTypes.contains(ext(pin.name)) {
            if let embedded = embeddedPreview(small: limit < 1024, read: { try? handle.read(upToCount: $0) }) {
                return embedded.image
            }
            try handle.seek(toOffset: 0)
        }
        guard !Task.isCancelled, member.stamp.size <= 128 * 1024 * 1024,
              let data = try handle.read(upToCount: Int(member.stamp.size)),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decode(source, limit)
    }
}

private struct BinPicture: View {
    let entry: BinEntry
    var large = false
    var zoom = false
    @State private var picture: CGImage?
    @State private var loading = true

    var body: some View {
        ZStack {
            Color.black
            if let picture {
                let image = Image(decorative: picture, scale: 1)
                if zoom {
                    ScrollView([.horizontal, .vertical]) { image }
                } else { image.resizable().scaledToFit() }
            } else if loading { ProgressView().controlSize(.small) }
            else { Label("暂无预览", systemImage: "photo").foregroundStyle(.secondary) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: entry.id) {
            loading = true
            picture = nil
            let result = await BinReader.shared.read(entry, large: large)
            guard !Task.isCancelled else { return }
            picture = result
            loading = false
        }
    }
}

struct BinGallery: View {
    @ObservedObject var model: Manager
    @ObservedObject var selection: BinSelection
    private var entries: [BinEntry] { model.trash }

    private var header: some View {
        let catalog = BinCatalog.selected
        let status = model.binChecking ? "正在核对 LrC 主照片…" : model.binCatalogStatus
        return HStack(spacing: 10) {
            Text("回收站").font(.title2.bold()).fixedSize()
            if !entries.isEmpty {
                Text("\(entries.count) 组").foregroundStyle(.secondary).fixedSize()
            }
            Spacer(minLength: 8)
            if !status.isEmpty {
                Text(status).foregroundStyle(.secondary).lineLimit(2).help(status)
            }
            if catalog != nil && status.contains("重试") {
                Button("重试恢复") { model.syncBin(retry: true) }
            }
            Button { model.chooseBinCatalog() } label: {
                Label(catalog?.lastPathComponent ?? "指定 LrC 目录…", systemImage: "folder")
                    .lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .help(catalog?.path ?? "指定 Lightroom Classic 目录，回收后在 LrC 确认移除，恢复时自动导入")
        }
        .controlSize(.small)
        .disabled(model.busy || model.active != nil || model.binChecking)
    }

    private func emptyState(_ result: String?) -> some View {
        let tint = Color(nsColor: accent)
        return VStack(spacing: 0) {
            Image(systemName: "trash")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(tint)
                .frame(width: 80, height: 80)
                .background(tint.opacity(0.08), in: Circle())
                .overlay(Circle().stroke(tint.opacity(0.14)))
                .accessibilityHidden(true)
            Text("回收站为空").font(.title2.weight(.semibold)).padding(.top, 18)
            Text(result ?? "回收的照片会暂存在这里，方便查看和恢复。")
                .font(.body).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).lineLimit(4)
                .frame(maxWidth: 460).padding(.top, 8)
                .help(result ?? "")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toolbar(_ targets: [BinEntry]) -> some View {
        HStack(spacing: 12) {
            if selection.large {
                Button("返回网格") { selection.large = false; selection.zoom = false }
                Button(selection.zoom ? "适合窗口" : "放大") { selection.zoom.toggle() }
            } else {
                Button("大图") { selection.large = true }.disabled(selection.focus == nil)
                Button("全选") { selection.selectAll(entries) }
                Text("已选 \(targets.count) 组").foregroundStyle(.secondary)
            }
            Spacer()
            if BinCatalog.selected != nil {
                Button(selection.large ? "LrC 补同步当前组" : "LrC 补同步所选") { model.syncBin(targets) }
                    .disabled(targets.isEmpty || model.busy || model.active != nil || model.binChecking)
            }
            Group {
                Button(selection.large ? "恢复当前组" : "恢复所选") { model.browser.restore(targets) }
                Button(selection.large ? "清理当前组…" : "清理所选…", role: .destructive) {
                    model.browser.purge(targets)
                }
            }.disabled(targets.isEmpty || model.busy || model.active != nil || model.binChecking)
        }
    }

    private func tile(_ entry: BinEntry) -> some View {
        let selected = selection.marked.contains(entry.id)
        return VStack(alignment: .leading, spacing: 5) {
            BinPicture(entry: entry).frame(height: 138)
                .overlay(alignment: .topTrailing) {
                    if selected { Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor).font(.title2).padding(7) }
                }
            Text(entry.displayName).font(.headline).lineLimit(1).truncationMode(.middle)
            Text(entry.origin).font(.caption).foregroundStyle(.secondary).lineLimit(2).frame(height: 30, alignment: .topLeading)
        }
        .padding(7)
        .background(selected ? Color.accentColor.opacity(0.15) : Color(nsColor: panelColor), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(selection.focus == entry.id ? Color.accentColor : .clear, lineWidth: 2))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { selection.choose(entry.id, in: entries); selection.large = true }
        .onTapGesture { selection.choose(entry.id, in: entries, modifiers: NSEvent.modifierFlags) }
        .help(entry.title + "\n" + entry.members.map { $0.original.path }.joined(separator: "\n"))
    }

    private var grid: some View {
        GeometryReader { area in
            let count = max(1, Int(area.size.width / 210))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: count), spacing: 12) {
                        ForEach(entries, id: \.id) { entry in tile(entry) }
                    }.padding(3)
                }
                .onChange(of: count, initial: true) { selection.columns = count }
                .onChange(of: selection.focus, initial: true) {
                    if let id = selection.focus { proxy.scrollTo(id) }
                }
            }
        }
    }

    private func detail(_ index: Int) -> some View {
        let entry = entries[index]
        return VStack(spacing: 10) {
            BinPicture(entry: entry, large: true, zoom: selection.zoom).id(entry.id)
                .onTapGesture(count: 2) { selection.zoom.toggle() }
            HStack {
                Button { selection.step(-1, in: entries) } label: { Image(systemName: "chevron.left") }
                    .disabled(index == 0).accessibilityLabel("上一张")
                Text("\(index + 1) / \(entries.count)").monospacedDigit()
                Button { selection.step(1, in: entries) } label: { Image(systemName: "chevron.right") }
                    .disabled(index + 1 == entries.count).accessibilityLabel("下一张")
                Text(entry.displayName).font(.headline).lineLimit(1)
                Spacer()
                Text(entry.origin)
            }
        }
    }

    var body: some View {
        let working = model.busy || model.active != nil
        let binTask = model.status.hasPrefix("恢复照片") || model.status.hasPrefix("清理回收站")
        let result = !working && binTask && !model.details.isEmpty ? model.details : nil
        return VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            if !entries.isEmpty { toolbar(selection.targets(entries)) }
            if !entries.isEmpty && !model.busy && !selection.large, let plan = model.pendingCleanup.first {
                let pending = plan.targets(entries)
                HStack {
                    Label("上次清理共 \(plan.total) 组，剩余 \(pending.count) 组待核验", systemImage: "pause.circle")
                    Spacer()
                    Button("选中剩余组") { selection.selectAll(pending) }
                    Button("继续清理…") { model.browser.purge(pending) }
                }.disabled(pending.isEmpty || model.active != nil || model.binChecking)
            }
            if working {
                if model.busy && model.status == "清理回收站" {
                    Button("完成当前组后停止") { model.browser.copying?.stop() }
                }
                Text(model.status + " · " + model.details).lineLimit(2)
                ProgressView(value: model.fraction)
            } else if !entries.isEmpty, let result {
                Text(result).lineLimit(2).help(result)
            }
            if entries.isEmpty {
                emptyState(result)
            } else if selection.large, let index = entries.firstIndex(where: { $0.id == selection.focus }) {
                detail(index)
            } else { grid }
            if let entry = entries.first(where: { $0.id == selection.focus }) {
                Text(entry.date.formatted() + " 回收 · " + (entry.expired ? "可清理" :
                    entry.canReviewEarly(nasRoot: model.browser.root) ? "核验 NAS 后可提前清理" : "保留一个月"))
                Text(entry.members.map { $0.original.path }.joined(separator: "  ·  "))
                    .lineLimit(1).truncationMode(.middle).help(entry.members.map { $0.original.path }.joined(separator: "\n"))
            } else if !entries.isEmpty { Text("双击或按空格查看大图，按住 ⌘ 多选、⇧ 连选。") }
        }
        .font(.callout).padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: bg))
        .onChange(of: entries.map(\.id), initial: true) { _, ids in selection.reconcile(ids) }
    }
}
#endif
