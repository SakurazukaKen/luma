import SwiftUI

final class BatchSession: ObservableObject, WorkspaceTool {
    private weak var browser: Browser?
    private var shots: [Shot]
    @Published var stars = -1 { didSet { if oldValue != stars { invalidate() } } }
    @Published var mode = BatchTags.keep { didSet { if oldValue != mode { invalidate() } } }
    @Published var tags = "" { didSet { if oldValue != tags { invalidate() } } }
    @Published private(set) var rows = [BatchRow]()
    @Published var skipped = Set<String>()
    @Published private(set) var warning = ""

    init(_ browser: Browser) {
        self.browser = browser
        shots = browser.batchSelection
    }

    var selected: [BatchRow] { rows.filter { !$0.edits.isEmpty && !skipped.contains($0.shot.id) } }

    private func invalidate() {
        rows = []
        warning = ""
    }

    private func scope() throws -> Browser {
        guard let browser, browser.workspace?.tool === self, browser.scanning == nil,
              !browser.macLoading, !browser.searching, browser.canEditSetSelection,
              Set(browser.batchSelection.map(\.cacheID)) == Set(shots.map(\.cacheID))
        else { throw fault("筛选范围已变化，请重新打开批量修改") }
        return browser
    }

    func preview() {
        do {
            let browser = try scope()
            if mode != .keep && shots.contains(where: \.needsIdentity) {
                browser.withIdentified(shots) { [weak self] verified in
                    self?.shots = verified
                    self?.preview()
                }
                return
            }
            let names = tags.components(separatedBy: CharacterSet(charactersIn: ",，"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            rows = try browser.db.batch(shots, stars: stars < 0 ? nil : stars, mode: mode,
                                        tags: mode == .keep ? [] : names)
            warning = ""
        } catch {
            rows = []
            warning = error.localizedDescription
        }
    }

    func apply() throws {
        let changes = selected
        do {
            let browser = try scope()
            guard !changes.isEmpty else { throw fault("请先预览并勾选要修改的照片") }
            guard changes.allSatisfy({ row in
                let id = browser.db.identity(row.shot)
                return row.edits.allSatisfy { $0.photo == id }
            }) else { throw fault("照片身份已变化，请重新预览") }
            browser.history.append(contentsOf: try browser.db.applyBatch(changes))
            browser.selectingPhotos()
            browser.closeWorkspace()
            browser.recount()
            browser.rebuild(browser.current?.id, at: browser.index)
            browser.toast("已修改 \(changes.count) 张 · ⌘ Z 整批撤销")
        } catch {
            rows = []
            warning = error.localizedDescription
            throw error
        }
    }

    func cancel() {
        guard let browser, browser.workspace?.tool === self else { return }
        browser.closeWorkspace()
    }
}

private struct BatchEditPanel: View {
    let pipeline: Pipeline
    @ObservedObject var session: BatchSession

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("修改内容").font(.headline)
            Picker("评分", selection: $session.stars) {
                Text("不变").tag(-1)
                Text("清分").tag(0)
                ForEach(1...5, id: \.self) { Text("\($0) 星").tag($0) }
            }
            Picker("标签", selection: $session.mode) {
                ForEach(BatchTags.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            TextField("多个标签用逗号分隔", text: $session.tags).disabled(session.mode == .keep)
                .onSubmit(session.preview)
            if session.mode == .replace {
                Text("覆盖会移除未列出的标签。留空将清除全部无冲突的标签。").foregroundStyle(.orange)
            }
            Button(action: session.preview) { Label("预览修改", systemImage: "list.bullet.rectangle") }
                .keyboardShortcut(.defaultAction)
            Divider()
            #if LUMA2
            Text("仅修改已勾选的照片，每张照片只计算一次，冲突项会跳过。").foregroundStyle(.secondary)
            #else
            Text("范围为当前筛选结果。每张照片只计算一次，冲突项会跳过。").foregroundStyle(.secondary)
            #endif
            Text("取消勾选可跳过个别照片。修改条件后请重新预览。").foregroundStyle(.secondary)
            Spacer()
            if !session.warning.isEmpty { Text(session.warning).foregroundStyle(.orange) }
        }.padding(20)
            .frame(width: 282).frame(maxHeight: .infinity, alignment: .topLeading).background(Color(nsColor: bar))
    }

    private func row(_ row: BatchRow) -> some View {
        let id = row.shot.id
        let enabled = !row.edits.isEmpty
        let on = enabled && !session.skipped.contains(id)
        return Toggle(isOn: Binding(get: { on }, set: {
            if $0 { session.skipped.remove(id) } else { session.skipped.insert(id) }
        })) {
            HStack(spacing: 14) {
                WorkspaceThumbnail(pipeline: pipeline, shot: row.shot).frame(width: 104, height: 70)
                VStack(alignment: .leading, spacing: 6) {
                    Text(row.shot.main).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Text(row.detail).foregroundStyle(on ? Color(nsColor: accent) : .secondary)
                    Text(row.shot.folder.split(separator: "/").suffix(2).joined(separator: " / "))
                        .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                        .help(row.shot.folder)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.leading, 6)
        }.disabled(!enabled).padding(10).background(Color(nsColor: on ? active : bar), in: RoundedRectangle(cornerRadius: 7))
    }

    var body: some View {
        let count = session.selected.count
        HStack(spacing: 0) {
            controls
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("预览").font(.headline)
                    Spacer()
                    if !session.rows.isEmpty {
                        Text("去重后 \(session.rows.count) 张   ·   将修改 \(count) 张   ·   跳过 \(session.rows.count - count) 张")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Divider()
                if session.rows.isEmpty {
                    ContentUnavailableView("等待预览", systemImage: "checklist",
                        description: Text("选好评分或标签后，点击「预览修改」核对每张照片。"))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(session.rows, id: \.shot.id) { item in row(item) }
                        }
                    }
                }
                Divider()
                HStack {
                    Text("⌘Z 可整批撤销").foregroundStyle(.secondary)
                    Spacer()
                    Button("取消", action: session.cancel).keyboardShortcut(.cancelAction)
                    Button("应用到 \(count) 张") { try? session.apply() }
                        .buttonStyle(.borderedProminent).disabled(count == 0)
                }
            }.padding(20)
        }
    }
}

extension Browser {
    var batchSelection: [Shot] {
        #if LUMA2
        return checkedPhotos.isEmpty ? [] : list.filter { checkedPhotos.contains($0.cacheID) }
        #else
        return list
        #endif
    }

    override func selectAll(_ sender: Any?) {
        if let sets = workspace?.tool as? PhotoSetSession { sets.selectAll(); return }
        #if LUMA2
        guard workspace == nil, !searching, !singlePhoto else { return }
        checkedPhotos = Set(list.map(\.cacheID))
        needsDisplay = true
        #else
        super.selectAll(sender)
        #endif
    }

    func batchEdit() {
        guard scanning == nil, !macLoading, !searching, !list.isEmpty else { toast("请等待筛选完成并选择照片"); return }
        #if LUMA2
        guard !batchSelection.isEmpty else { toast("请先勾选照片，或按 ⌘A 全选当前结果"); return }
        #endif
        let session = BatchSession(self)
        openWorkspace("批量修改评分和标签", tool: session, BatchEditPanel(pipeline: pipe, session: session))
        session.preview()
    }

    func undoBatch(_ batch: UUID) {
        let entries = Array(history.reversed().prefix { $0.batch == batch }.reversed())
        do {
            let result = try db.undoBatch(entries)
            history.removeLast(entries.count)
            // Link older undo steps only through versions that actually got restored.
            var restored = Dictionary(uniqueKeysWithValues: result.restored.map { ($0.key, $0) })
            let originals = Dictionary(uniqueKeysWithValues: entries.map { ($0.edit.key, $0.edit) })
            for i in history.indices.reversed() {
                let key = history[i].edit.key
                if let inverse = restored.removeValue(forKey: key), originals[key]?.base == [history[i].expected] {
                    history[i].expected = inverse.id
                }
                if restored.isEmpty { break }
            }
            recount()
            rebuild(entries.first?.shot.id, at: index)
            let summary = "整批撤销 · 恢复 \(result.restored.count) 项"
            if result.conflicts.isEmpty { toast(summary); return }
            let alert = NSAlert()
            alert.messageText = summary + " · 保留 \(result.conflicts.count) 项冲突的新值"
            alert.accessoryView = NSHostingView(rootView: List(result.conflicts.indices, id: \.self) {
                Text(result.conflicts[$0])
            }.frame(width: 420, height: 200))
            alert.runModal()
        } catch { toast("撤销未保存 · " + error.localizedDescription) }
    }
}
