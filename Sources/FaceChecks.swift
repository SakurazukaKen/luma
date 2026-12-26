#if LUMA2
import SwiftUI

// Acknowledging a notification must never clear the exchange's quarantine,
// replay a decision, or turn an uncertain face into a confirmed assignment.
struct FaceCheck: Identifiable, Equatable {
    static let accessChanged = Notification.Name("Luma.FaceCheck.accessChanged")
    let frame: String
    let id: String
    let reason: String
    let local: String?

    private struct Journal: Decodable {
        let service: String
        let review: Set<String>
        let decisionReview: Set<String>?
        let published: [String: String]
        let stamps: [String: String]?
    }

    static func pending(_ db: Ratings, service: String?, local: [String: String] = [:]) throws -> [FaceCheck] {
        var journal: Journal?
        if let service, try db.payloads(Int.self, "SELECT 1 FROM sqlite_master WHERE name='local_people'").first != nil {
            // Do not materialize all the member mappings just to show a badge.
            journal = try db.payloads(Journal.self, """
                SELECT json_extract(payload,'$.exchange') FROM local_people
                WHERE json_extract(payload,'$.exchange.service')=?
                  AND (json_array_length(payload,'$.exchange.review')>0
                    OR json_array_length(payload,'$.exchange.decisionReview')>0)
                """, [service]).first
        }
        let decisions = journal?.decisionReview ?? []
        let frames = Set(local.keys).union(journal?.review ?? []).union(decisions)
        guard !frames.isEmpty else { return [] }
        var seen = Set<String>()
        if try db.payloads(Int.self, "SELECT 1 FROM sqlite_master WHERE name='face_check_seen'").first != nil {
            seen = Set(try db.payloads(String.self, "SELECT json_quote(id) FROM face_check_seen"))
        }
        return frames.sorted().compactMap { frame in
            let decision = decisions.contains(frame)
            let placement = journal?.review.contains(frame) == true
            let key = [service ?? "", frame, local[frame] ?? "", decision ? "decision" : "",
                       placement ? "placement" : "", journal?.published[frame] ?? "", journal?.stamps?[frame] ?? ""]
            let id = hashName(key.joined(separator: "\0"))
            guard !seen.contains(id) else { return nil }
            var reasons = [String]()
            if local[frame] != nil { reasons.append("重新检测后，原来整理过的人脸框与当前画面不再完全对应。") }
            if placement { reasons.append("这张照片有一条未核实的历史归属记录。请对照当前人脸框检查标注。") }
            if decision { reasons.append("不同设备的分组操作存在冲突，可在操作历史中查看。") }
            return FaceCheck(frame: frame, id: id, reason: reasons.joined(), local: local[frame])
        }
    }

    func acknowledge(_ db: Ratings, service: String?) throws {
        try db.peopleTransaction {
            let local = local.map { [frame: $0] } ?? [:]
            guard try Self.pending(db, service: service, local: local).contains(self) else {
                throw PeopleDirectoryError.changed
            }
            try db.peopleSQL("CREATE TABLE IF NOT EXISTS face_check_seen(id TEXT PRIMARY KEY)")
            try db.peopleSQL("INSERT INTO face_check_seen VALUES (?)", [id])
        }
    }
}

struct FaceCheckButton: View {
    let browser: Browser
    var local: [String: String] = [:]
    var target: String?
    @State private var items = [FaceCheck]()
    @State private var opened = false
    @State private var error = ""

    private struct Scope: Equatable {
        let access: UUID
        let service: String?
        let local: [String: String]
        let reviews: Set<String>?
        let target: String?
    }

    private var scope: Scope {
        Scope(access: browser.peopleAccessGeneration, service: browser.sharedCheckpoint?.ratingService,
              local: local, reviews: browser.faceExchange?.review, target: target)
    }

    var body: some View {
        let key = scope
        HStack(spacing: 0) {
            if browser.sharedCheckpoint?.revoked != true {
                Button {
                    opened = true
                } label: {
                    if target == nil && items.isEmpty && error.isEmpty {
                        Image(systemName: "questionmark.diamond").accessibilityLabel("核对人脸")
                    } else {
                        Label(target == nil ? "待核对 \(items.count)" : "核对人脸", systemImage: "questionmark.diamond")
                            .foregroundStyle(.orange)
                    }
                }.buttonStyle(.borderless).help("核对人脸归属")
                .popover(isPresented: $opened) {
                    if let item = items.first {
                        FaceCheckPhoto(browser: browser, item: item, remaining: items.count) { action in
                            guard items.first == item, key.access == browser.peopleAccessGeneration else { return }
                            switch action {
                            case .next:
                                let first = items.removeFirst()
                                items.append(first)
                            case .done:
                                items.removeFirst()
                                if items.isEmpty { opened = false }
                                browser.faceExchange?.review.remove(item.frame)
                                browser.needsDisplay = true
                                (browser.workspace?.tool as? TaskWorkspace)?.update(force: true)
                            case .edit(let shot):
                                opened = false
                                browser.showPeople(shot)
                            }
                        }.id(item.id)
                    } else {
                        Text(error.isEmpty ? "当前没有待核对的人脸。" : error).padding()
                    }
                }
            }
        }.onReceive(NotificationCenter.default.publisher(for: FaceCheck.accessChanged, object: browser)) { _ in
            opened = false
            items = []
        }.task(id: key) {
            guard browser.sharedCheckpoint?.revoked != true else { return }
            let url = browser.db.url
            do {
                let pending = try await Task.detached {
                    try FaceCheck.pending(Ratings(url), service: key.service, local: key.local)
                }.value
                guard !Task.isCancelled, scope == key else { return }
                items = pending.filter { key.target == nil || $0.frame == key.target }
                error = ""
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

private struct FaceCheckPhoto: View {
    enum Action { case done, next, edit(Shot) }
    let browser: Browser
    let item: FaceCheck
    let remaining: Int
    let action: (Action) -> Void
    private struct Preview {
        let shot: Shot
        let image: CGImage
        let boxes: [NormalizedBox]
        let access: AnalysisAccess
        let generation: UUID
        let analysis: UUID
    }
    @State private var preview: Preview?
    @State private var message = ""
    @State private var retry = 0
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("核对人脸归属").font(.headline)
            Text(item.reason).fixedSize(horizontal: false, vertical: true)
            if let preview {
                Text(preview.shot.main + " · 检测到 \(preview.boxes.count) 张人脸").lineLimit(1)
                Image(decorative: preview.image, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    .overlay {
                        Canvas { context, size in
                            let scale = CGAffineTransform(scaleX: size.width, y: size.height)
                            for box in preview.boxes {
                                context.stroke(Path(box.rect.applying(scale)), with: .color(.yellow), lineWidth: 2)
                            }
                        }
                    }.frame(maxWidth: .infinity, maxHeight: 350)
            } else if message.isEmpty {
                ProgressView("正在核验照片…").frame(maxWidth: .infinity, minHeight: 180)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.orange) }
            Text("「已核对」只关闭本机这次提醒，保留原归属与人工记录。要修改人物，请打开原图标注。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if remaining > 1 { Button("下一张（剩余 \(remaining)）") { action(.next) } }
                Spacer()
                if let preview {
                    Button("打开原图标注") { if current(preview) { action(.edit(preview.shot)) } }
                    Button("已核对") { acknowledge(preview) }.buttonStyle(.borderedProminent)
                } else if !message.isEmpty { Button("重试") { retry += 1 } }
            }.disabled(saving)
        }.padding(18).frame(width: 530)
        .task(id: retry) { await load() }
    }

    @MainActor private func current(_ value: Preview) -> Bool {
        guard browser.peopleAccessGeneration == value.generation, browser.analysisGeneration == value.analysis,
              browser.sharedCheckpoint?.revoked != true, !browser.clearingAnalysis,
              (try? browser.currentAnalysisAccess()) == value.access else {
            preview = nil
            message = "照片或权限已变化，请重试。"
            return false
        }
        return true
    }

    @MainActor private func load() async {
        message = ""
        let photo = String(item.frame.prefix { $0 != "." })
        let corrections = browser.db.identities.corrections
        let shots = browser.combined.copies(photo)
        let directory = browser.db.directory, read = browser.analysisAccessReader()
        let generation = browser.peopleAccessGeneration, analysis = browser.analysisGeneration
        do {
            let value = try await Task.detached { [item] in
                let access = try read()
                let index = try SemanticIndex(directory: directory)
                for shot in RecycledCopies(directory: directory).visible(shots)
                    where shot.frameVersion == item.frame && access.allows(shot) &&
                          (item.local != nil || corrections.sharedDigest(shot) == photo) {
                    guard let detected = try index.faceFrame(on: shot, access: access),
                          let input = try? access.verifiedInput(shot),
                          input.fileName == (shot.jpg ?? shot.photoName) else { continue }
                    return Preview(shot: shot, image: input.image,
                                   boxes: detected.detections.compactMap { NormalizedBox($0.box) },
                                   access: access, generation: generation, analysis: analysis)
                }
                throw fault("找不到有权限的对应原片，请检查挂载和共享图库同步。")
            }.value
            if !Task.isCancelled, current(value) { preview = value }
        } catch { message = error.localizedDescription }
    }

    @MainActor private func acknowledge(_ value: Preview) {
        guard !saving, current(value) else { return }
        saving = true
        let service = browser.sharedCheckpoint?.ratingService, url = browser.db.url
        Task {
            defer { saving = false }
            do {
                try await Task.detached { [item] in try item.acknowledge(Ratings(url), service: service) }.value
                action(.done)
            } catch { message = error.localizedDescription }
        }
    }
}
#endif
