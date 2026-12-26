#if LUMA2
import SwiftUI
import ImageIO

struct CardPanelView: View {
    @ObservedObject var model: CardPanel
    private let modes = CardPanel.Mode.allCases
    private let grid = [GridItem(.adaptive(minimum: 156, maximum: 218), spacing: 14)]
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "sdcard.fill").foregroundStyle(.mint).font(.title)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.review?.volume.lastPathComponent ?? "存储卡导入").font(.title2.bold())
                    if let data = model.review {
                        Text("\(data.rows.count) 组照片  ·  \(data.movies.count) 个视频").foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.running {
                    ProgressView().controlSize(.small)
                    Button("停止") { model.stop() }
                } else {
                    Menu("选择存储卡") {
                        ForEach(model.devices, id: \.self) { url in
                            Button(url.lastPathComponent) { model.load(url) }
                        }
                        Divider()
                        Button("手动选择卷根目录…") { model.choose() }
                    }.fixedSize()
                    Button { model.refresh() } label: { Label("重新扫描", systemImage: "arrow.clockwise") }
                }
            }.padding(18)
            Divider()
            if let review = model.review, !model.running {
                controls(review)
                Divider()
                gallery(review)
                Divider()
                footer
            } else {
                Spacer()
                Image(systemName: model.running ? "rectangle.stack" : "sdcard")
                    .font(.system(size: 42, weight: .light)).foregroundStyle(.secondary)
                Text(model.message).font(.headline).multilineTextAlignment(.center).padding()
                if !model.running { Button("选择卡根目录…") { model.choose() } }
                Spacer()
            }
        }
        .frame(minWidth: 780, minHeight: 490)
    }

    @ViewBuilder private func controls(_ review: CardReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("操作", selection: Binding(get: { model.mode }, set: model.change)) {
                    ForEach(modes, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 325)
                Spacer()
                if model.mode != .movies {
                    Picker("拍摄日", selection: Binding(get: { model.day }, set: { model.show(day: $0) })) {
                        Text("全部日期").tag("")
                        ForEach(model.days, id: \.self) { day in Text(day).tag(day) }
                    }.fixedSize()
                }
                Button(model.mode == .photos ? "只选当前新照片" : "只选当前范围") { model.selectShown() }
                Button("取消全选") { model.unselect() }
            }
            if model.mode == .movies {
                HStack {
                    Picker("仅有 UTC 时", selection: $model.videoZone) {
                        Text("待核对").tag("")
                        ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { zone in Text(zone).tag(zone) }
                    }.frame(width: 290)
                    Text("缺少开录时间时")
                    TextField("YYYY-MM-DD · 可选", text: $model.videoDay).frame(width: 165)
                }
            } else if model.mode == .clear {
                Label("NAS 断线时先清理 Mac 已有完整副本的组，后台重连后复核其余所选组。抽样可能遗漏损坏。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else {
                HStack(spacing: 9) {
                    Button("全部 \(review.rows.count)") { model.show(status: nil) }
                        .foregroundStyle(model.filter == nil ? Color.accentColor : .secondary)
                    ForEach([CardReview.Status.fresh, .mac, .nas, .offline, .partial, .review], id: \.self) { status in
                        if let count = model.totals[status] {
                            Button("\(status.rawValue) \(count)") { model.show(status: status) }
                                .foregroundStyle(model.filter == status ? Color.accentColor : .secondary)
                        }
                    }
                }.buttonStyle(.plain).font(.callout.weight(.medium))
            }
            if !model.message.isEmpty { Text(model.message).font(.caption).foregroundStyle(.orange).lineLimit(2) }
        }.padding(.horizontal, 18).padding(.vertical, 13)
    }

    @ViewBuilder private func gallery(_ review: CardReview) -> some View {
        if model.mode == .movies {
            List(review.movies, id: \.photo.id) { item in
                Toggle(isOn: binding(item.photo.id)) {
                    Label(item.photo.main, systemImage: "film")
                    Text(item.photo.folder).foregroundStyle(.secondary)
                }.toggleStyle(.checkbox)
            }.overlay { if review.movies.isEmpty { Text("没有可选的视频") } }
        } else if model.visible.isEmpty {
            Spacer()
            Text(model.mode == .clear ? "当前范围没有可以清理的完整照片组" : "当前范围没有照片").foregroundStyle(.secondary)
            Spacer()
        } else {
            ScrollView {
                LazyVGrid(columns: grid, spacing: 15) {
                    ForEach(model.visible) { row in
                        CardTile(row: row, selected: model.selected.contains(row.id)) { model.toggle(row.id) }
                            .disabled(model.mode == .photos && !row.status.canImport)
                    }
                }.padding(16)
            }.id(model.day + model.mode.rawValue + (model.filter?.rawValue ?? ""))
        }
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(get: { model.selected.contains(id) }, set: { _ in model.toggle(id) })
    }
    private var footer: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("已选 \(model.selected.count) 组").fontWeight(.medium)
                Text(model.mode == .clear ? "仅移除存储卡源文件，操作不可撤销" : "接收至  " + model.destination)
                    .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if model.mode == .clear {
                Button("清理所选…", role: .destructive) { model.perform() }.disabled(model.selected.isEmpty)
            } else {
                Button("导入所选到 Mac") { model.perform() }.buttonStyle(.borderedProminent)
                    .controlSize(.large).disabled(model.selected.isEmpty)
            }
        }.padding(18)
    }
}

private struct CardTile: View {
    let row: CardReview.Row
    let selected: Bool
    let toggle: () -> Void
    private var detail: String { (row.day ?? "日期待核对") + " · " + row.shot.format }
    private var hint: String { row.shot.path(row.shot.main) + "\n" + (row.members.first?.copy.path ?? row.status.rawValue) }
    var body: some View {
        Button(action: toggle) {
            VStack(alignment: .leading, spacing: 5) {
                CardThumbnail(shot: row.shot)
                    .overlay(alignment: .topLeading) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3).foregroundStyle(selected ? Color.mint : Color.white)
                            .background(Color.black.opacity(0.5), in: Circle()).padding(7)
                    }
                HStack {
                    Text(row.shot.stem).fontWeight(.medium).lineLimit(1)
                    Spacer()
                    Text(row.status.rawValue).foregroundStyle(row.status.canClear ? Color.mint : Color.secondary)
                }
                Text(detail).lineLimit(1).foregroundStyle(.secondary)
            }.font(.caption).padding(6)
                .background(selected ? Color.mint.opacity(0.11) : Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(selected ? Color.mint : Color.clear))
        }.buttonStyle(.plain).help(hint)
    }
}

private struct CardThumbnail: View {
    let shot: Shot
    @State private var image: CGImage?
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .utility
        return queue
    }()
    var body: some View {
        ZStack {
            Color.black.opacity(0.65)
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }.frame(height: 116).clipShape(RoundedRectangle(cornerRadius: 5))
        .task(id: shot.id) {
            guard image == nil else { return }
            let url = file(shot.path(shot.jpg ?? shot.main))
            let operation = BlockOperation()
            let value: CGImage? = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    Self.queue.addOperation {
                        guard !operation.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                            continuation.resume(returning: nil); return
                        }
                        let options: [CFString: Any] = [kCGImageSourceThumbnailMaxPixelSize: 350,
                            kCGImageSourceCreateThumbnailFromImageIfAbsent: true, kCGImageSourceCreateThumbnailWithTransform: true]
                        continuation.resume(returning: CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary))
                    }
                }
            } onCancel: { operation.cancel() }
            if !Task.isCancelled { image = value }
        }
    }
}
#endif
