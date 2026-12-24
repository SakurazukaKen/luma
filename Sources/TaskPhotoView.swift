#if LUMA2
import SwiftUI
import ImageIO

// Serialize misses when stepping through the list. A task ID or filename
// alone never grants access to an old transfer path.
actor TaskPhotoReader {
    static let shared = TaskPhotoReader()

    func read(_ copies: [Shot], cached: [URL], online: Bool) -> CGImage? {
        for url in cached {
            guard !Task.isCancelled else { return nil }
            if let data = try? Data(contentsOf: url),
               let source = CGImageSourceCreateWithData(data as CFData, nil),
               let picture = decode(source, 2560) { return picture }
        }
        for shot in copies where online || shot.sharedDigests == nil {
            guard !Task.isCancelled else { return nil }
            if let picture = render(Request(shot: shot, quality: .view)) { return picture }
        }
        return nil
    }
}

struct TaskPhotoView: View {
    @ObservedObject var page: TaskWorkspace
    let photo: String
    @State private var picture: NSImage?
    @State private var loading = true

    private var copies: [Shot] {
        guard let browser = page.browser else { return [] }
        return browser.combined.copies(photo).filter {
            $0.sharedDigests == nil || browser.sharedCheckpoint?.revoked != true
        }
    }

    @MainActor private func load() async {
        defer { loading = false }
        let shots = copies
        guard let browser = page.browser else { return }
        let pipeline = browser.pipe
        if let hit = shots.lazy.compactMap({ pipeline.get($0, .view) }).first {
            picture = hit
            return
        }
        picture = shots.lazy.compactMap { pipeline.thumbnail($0) }.first
        let urls = shots.compactMap { pipeline.peoplePreview($0)?.1 }
        if picture == nil, let frame = shots.first?.frameVersion,
           let thumbnail = await TaskPhotoReader.shared.read([], cached: [OfflineThumbnails.file(frame)], online: false) {
            picture = NSImage(cgImage: thumbnail, size: .zero)
        }
        if !Task.isCancelled, let image = await TaskPhotoReader.shared.read(shots, cached: urls, online: browser.online),
           !Task.isCancelled {
            picture = NSImage(cgImage: image, size: .zero)
        }
    }

    var body: some View {
        let name = copies.first?.main ?? "照片预览"
        VStack(spacing: 14) {
            HStack(spacing: 16) {
                Button { page.previewPhoto = nil } label: { Label("返回明细", systemImage: "chevron.left") }
                Text(name).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button { page.stepPhoto(-1) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("上一张")
                Button { page.stepPhoto(1) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("下一张")
                Button { page.previewPhoto = nil } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("关闭照片预览").help("关闭照片预览 (Esc)")
            }
            ZStack {
                Color.black
                if let picture, !copies.isEmpty {
                    Image(nsImage: picture).resizable().scaledToFit().accessibilityLabel("照片预览 " + name)
                } else if loading {
                    ProgressView().controlSize(.large)
                } else {
                    ContentUnavailableView("暂无可用预览", systemImage: "photo",
                        description: Text("请检查原片所在位置是否已连接。"))
                }
            }.clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: bg)).task { await load() }
    }
}
#endif
