import SwiftUI

@main
struct ReviewApp: App {
  var body: some Scene {
    Window("Luma · 本地盲评", id: "review") {
      Launcher()
        .frame(minWidth: 960, minHeight: 680)
        .onAppear {
          NSApplication.shared.setActivationPolicy(.regular)
          NSApplication.shared.activate()
        }
    }.defaultSize(width: 1240, height: 820)
  }
}

struct Launcher: View {
  let options = Array(CommandLine.arguments.dropFirst())
  let tasks = [
    ("中文与参考图 ①", "semantic-28/blind"), ("中文与参考图 ②", "search-28-blind"),
    ("中文与参考图 ③", "semantic-28/tune"), ("中文与参考图 ④", "search-28-tune"),
    ("跨妆真人", "faces-29/run"), ("作品与角色", "cos-30"), ("机位与姿势", "pose-31"),
  ]
  @State var active: Session?
  @State var copies: Copies?
  @State var message = ""
  @State var firstOpen = true

  func open(_ path: String) {
    do {
      let root = URL(fileURLWithPath: options[0], isDirectory: true)
      let run = try localPath(root, path)
      if copies == nil {
        let manifest = try Data(contentsOf: localPath(root, "manifest.json"))
        copies = try Copies(root: root, rows: JSONDecoder().decode([Copy].self, from: manifest))
      }
      active = try Session(run: run, reviewer: options[1])
      message = ""
    } catch { message = (error as? Failure)?.message ?? "无法打开任务，请负责人核对模板和清单。" }
  }

  var body: some View {
    if let active, let copies {
      Queue(session: active, copies: copies) { self.active = nil }
    } else {
      VStack(alignment: .leading, spacing: 18) {
        Text("本地盲评").font(.largeTitle.bold())
        Text("只看授权副本。无法确定时保留未判定，稍后复核。")
        ForEach(options[2].isEmpty ? tasks : [("打开指定任务", options[2])], id: \.1) { title, path in
          Button {
            open(path)
          } label: {
            HStack {
              Text(title)
              Spacer()
              Image(systemName: "chevron.right")
            }.frame(width: 340)
          }.controlSize(.large)
        }
        Text(options[1].isEmpty ? "默认评审" : "评审代号 " + options[1]).foregroundStyle(.secondary)
        Text(message).foregroundStyle(.red)
      }.padding().onAppear {
        if firstOpen, !options[2].isEmpty {
          firstOpen = false
          open(options[2])
        }
      }
    }
  }
}

struct Queue: View {
  let session: Session
  let copies: Copies
  let close: () -> Void
  @State var index: Int
  @State var completed: Int
  @State var failure = ""
  @State var image: CGImage?
  @State var reference: CGImage?
  @State var photo: Photo?

  init(session: Session, copies: Copies, close: @escaping () -> Void) {
    self.session = session
    self.copies = copies
    self.close = close
    _index = State(initialValue: session.nextPending() ?? 0)
    _completed = State(initialValue: session.paths.indices.filter(session.done).count)
  }

  var total: Int { session.paths.count }

  func load(_ position: Int) {
    index = position
    image = nil
    reference = nil
    failure = ""
    let path = session.paths[position]
    photo = session.form.photos?[path]
    do {
      if let size = photo?.size, size.count != 2 || size.contains(where: { $0 <= 0 }) {
        throw Failure("缺少有效画面尺寸，保留未判定")
      }
      if let photo {
        let boxes = photo.detected?.map(\.box) ?? photo.subjects?.map(\.box) ?? []
        guard boxes.allSatisfy({ $0.count == 4 && $0[2] > 0 && $0[3] > 0 }),
          (photo.subjects ?? []).allSatisfy({ $0.valid(in: photo.size ?? [1, 1]) })
        else { throw Failure("标注坐标无效，请负责人核对") }
      }
      if let other = session.form.judgements?[position].reference {
        reference = try copies.image(other)
      }
      image = try copies.image(path)
    } catch { failure = (error as? Failure)?.message ?? "无法读取本项副本，保留未判定。" }
  }

  func save(_ answer: Answer, advance: Bool = false) {
    do {
      let wasDone = session.done(index)
      try session.save(answer, at: index)
      if session.done(index) != wasDone { completed += wasDone ? -1 : 1 }
      photo = session.form.photos?[session.paths[index]]
      if advance { load(index + 1 < total ? index + 1 : session.nextPending() ?? index) }
    } catch {
      image = nil
      failure = "未能保存，请重新打开任务。 " + ((error as? Failure)?.message ?? "请核对文件和磁盘空间。")
    }
  }

  var body: some View {
    VStack(spacing: 14) {
      HStack {
        Button("返回任务") { close() }
        Text("\(index + 1) / \(total)").monospacedDigit()
        ProgressView(value: Double(completed), total: Double(total)).frame(maxWidth: 240)
        Text("已判定 \(completed)").monospacedDigit()
        Spacer()
        Button("上一项") { load(index - 1) }.keyboardShortcut(.leftArrow, modifiers: []).disabled(
          index == 0)
        Button("下一项") { load(index + 1) }.keyboardShortcut(.rightArrow, modifiers: []).disabled(
          index + 1 == total)
        Button("下个待评") { if let i = session.nextPending(after: index) { load(i) } }
          .keyboardShortcut("j").disabled(completed == total)
      }
      Divider()
      if let image {
        if let vote = session.form.judgements?[index] {
          Text(vote.text).font(.title.bold())
          HStack {
            if let reference {
              VStack {
                Text("临时参考图")
                Image(decorative: reference, scale: 1).resizable().scaledToFit()
              }
              Divider()
            }
            VStack {
              Text("候选照片")
              Image(decorative: image, scale: 1).resizable().scaledToFit()
            }
          }.frame(maxHeight: .infinity)
          Text(reference == nil ? "须满足描述的全部要求" : "比较主要画面内容").foregroundStyle(.secondary)
          HStack {
            Text(vote.relevant.map { $0 ? "已判相关" : "已判不相关" } ?? "未判定")
            Button("1  相关") { save(.vote(true), advance: true) }.keyboardShortcut(
              "1", modifiers: [])
            Button("2  不相关") { save(.vote(false), advance: true) }.keyboardShortcut(
              "2", modifiers: [])
            Button("0  未判定") { save(.vote(nil), advance: true) }.keyboardShortcut(
              "0", modifiers: [])
          }.controlSize(.large)
        } else if let photo {
          Editor(
            image: image,
            photo: Binding(
              get: { self.photo ?? photo },
              set: {
                var changed = $0
                changed.reviewed = false
                save(.photo(changed))
              })
          ) {
            var result = photo
            result.reviewed.toggle()
            save(.photo(result), advance: result.reviewed)
          }.id(index)
        }
      } else {
        Spacer()
        Text(failure).foregroundStyle(.red)
        Spacer()
      }
      Divider()
      Text("自动保存至本机 · \(session.destination.lastPathComponent)    ·    ← → 翻页    ⌘J 下个待评")
        .font(.caption).foregroundStyle(.secondary)
    }.padding(20).onAppear { load(index) }
  }
}
