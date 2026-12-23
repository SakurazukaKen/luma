import SwiftUI

struct Editor: View {
  let image: CGImage
  @Binding var photo: Photo
  let confirm: () -> Void
  @State var joint: String?
  @State var selected = 0
  @GestureState var drag: DragGesture.Value?

  var size: [Double] { photo.size ?? [1, 1] }
  var count: Int { photo.subjects?.count ?? (detections + (photo.missed?.count ?? 0)) }
  var detections: Int { photo.detected?.count ?? 0 }
  var boxes: [[Double]] { photo.detected?.map(\.box) ?? photo.subjects?.map(\.box) ?? [] }

  func mark(_ gesture: DragGesture.Value, area: CGSize) {
    guard var people = photo.subjects else { return }
    let space = ImageSpace(size: size, area: area)
    if let joint, people.indices.contains(selected) {
      people[selected].visible?[joint] = space.point(gesture.location)
      self.joint = nil
    } else {
      guard abs(gesture.translation.width) > 3, abs(gesture.translation.height) > 3 else { return }
      let box = space.box(from: gesture.startLocation, to: gesture.location)
      if photo.size != nil {
        people.append(
          Subject(
            box: box, clear: false, back: false, cropped: false, occluded: false, visible: [:]))
      } else {
        people.append(Subject(box: box, tags: []))
      }
      selected = people.count - 1
    }
    photo.subjects = people
  }

  func overlay(_ area: CGSize) -> some View {
    let x = area.width / size[0]
    let y = area.height / size[1]
    return ZStack(alignment: .topLeading) {
      Color.clear
      ForEach(boxes.indices, id: \.self) { i in
        let r = boxes[i]
        Rectangle().stroke(selected == i ? Color.yellow : .cyan, lineWidth: selected == i ? 3 : 1)
          .frame(width: r[2] * x, height: r[3] * y)
          .overlay(alignment: .topLeading) {
            Text("\(i+1)").bold().padding(2).background(.black).foregroundStyle(.white)
          }
          .offset(x: r[0] * x, y: r[1] * y)
      }
      if let people = photo.subjects, people.indices.contains(selected) {
        ForEach(joints.indices, id: \.self) { i in
          if let p = people[selected].visible?[joints[i]] {
            Circle().fill(i % 2 == 0 ? Color.cyan : .orange).frame(width: 9, height: 9)
              .overlay(Circle().stroke(.black)).position(x: p[0] * x, y: p[1] * y)
          }
        }
      }
      if let drag, joint == nil, photo.subjects != nil {
        Rectangle().stroke(.yellow, style: StrokeStyle(lineWidth: 2, dash: [5]))
          .frame(width: abs(drag.translation.width), height: abs(drag.translation.height))
          .position(
            x: (drag.startLocation.x + drag.location.x) / 2,
            y: (drag.startLocation.y + drag.location.y) / 2)
      }
    }.contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0)
          .updating($drag) { value, state, _ in state = value }
          .onEnded { mark($0, area: area) }
      )
      .clipped()
  }

  var body: some View {
    HStack(spacing: 18) {
      Image(decorative: image, scale: 1).resizable().scaledToFit()
        .overlay { GeometryReader { geometry in overlay(geometry.size) } }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      Divider()
      VStack(alignment: .leading, spacing: 12) {
        Text(photo.detected != nil ? "跨妆真人" : photo.size == nil ? "作品与角色" : "机位与姿势").font(
          .title2.bold())
        if photo.size != nil {
          choice("机位", $photo.pitch, ["up", "level", "down"], ["仰拍", "平拍", "俯拍"])
        }
        Text(photo.detected == nil ? "拖出每个拍摄主体的可见区域框。无人时保留空列表。" : "逐框确认，另补遮挡、背身等漏检主体。无框也要复核。")
        if photo.detected != nil {
          Button("＋ 补漏检主体") {
            selected = count
            photo.missed?.append(Face(kind: "subject"))
          }
        }
        if count > 0 {
          Picker("当前人物", selection: $selected) {
            ForEach(0..<count, id: \.self) { i in
              Text(
                i < detections
                  ? "检测框 \(i+1)" : photo.detected == nil ? "主体 \(i+1)" : "漏检 \(i-detections+1)"
              ).tag(i)
            }
          }.onChange(of: selected) { joint = nil }
        }
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            if selected < count {
              if let subjects = photo.subjects {
                subjectFields(subjects[selected])
              } else {
                faceFields
              }
              if selected >= detections {
                Button("移除该主体", role: .destructive) {
                  if photo.subjects != nil {
                    photo.subjects?.remove(at: selected)
                  } else {
                    photo.missed?.remove(at: selected - detections)
                  }
                  selected = 0
                  joint = nil
                }
              }
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }
        if !photo.complete {
          Text("请逐人核实，补齐必填项并检查重复框或重复 ID。无法确认时留待复核。").foregroundStyle(.secondary)
        }
        Button(photo.reviewed ? "撤销已核对" : "整张已核对并继续  ⌘↩", action: confirm)
          .keyboardShortcut(.return, modifiers: [.command])
          .buttonStyle(.borderedProminent).controlSize(.large)
          .disabled(!photo.complete && !photo.reviewed)
      }.frame(width: 305)
    }
  }

  func choice(_ title: String, _ value: Binding<String?>, _ keys: [String], _ names: [String])
    -> some View
  {
    Picker(title, selection: value) {
      Text("未判定").tag(String?.none)
      ForEach(keys.indices, id: \.self) { i in Text(names[i]).tag(Optional(keys[i])) }
    }
  }

  func field(_ title: String, _ value: Binding<String?>) -> some View {
    TextField(
      title,
      text: Binding(
        get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
    )
    .textFieldStyle(.roundedBorder)
  }

  func flag(_ title: String, _ value: Binding<Bool?>) -> some View {
    Toggle(
      title, isOn: Binding(get: { value.wrappedValue ?? false }, set: { value.wrappedValue = $0 }))
  }

  var face: Binding<Face?> {
    let i = selected
    let j = selected - detections
    return Binding {
      if j < 0 { return photo.detected?[i].label }
      guard j < (photo.missed?.count ?? 0) else { return nil }
      return photo.missed?[j]
    } set: { value in
      if j < 0 {
        photo.detected?[i].label = value
      } else if let value, j < (photo.missed?.count ?? 0) {
        photo.missed?[j] = value
      }
    }
  }

  @ViewBuilder var faceFields: some View {
    if selected < detections {
      choice(
        "类别",
        Binding(
          get: { face.wrappedValue?.kind },
          set: { key in
            if key != face.wrappedValue?.kind { face.wrappedValue = key.map { Face(kind: $0) } }
          }), ["subject", "poster", "bystander", "mirror", "false"],
        ["拍摄主体", "海报", "路人", "镜像", "误检"])
    }
    if let value = Binding(face), value.wrappedValue.kind == "subject" {
      field("匿名真人 ID", value.person)
      field("妆造 ID", value.makeup)
      field("服装版本 ID", value.costume)
      Picker("清晰正脸", selection: value.clear) {
        Text("待确认").tag(Bool?.none)
        Text("是").tag(Optional(true))
        Text("否").tag(Optional(false))
      }
      flag("背身", value.back)
      flag("裁切", value.cropped)
      flag("遮挡", value.occluded)
    }
  }

  @ViewBuilder func subjectFields(_ initial: Subject) -> some View {
    let i = selected
    let subject = Binding(
      get: {
        guard let subjects = photo.subjects, subjects.indices.contains(i) else { return initial }
        return subjects[i]
      },
      set: {
        if photo.subjects?.indices.contains(i) == true { photo.subjects?[i] = $0 }
      })
    if photo.size == nil {
      field("匿名真人 ID", subject.person)
      field("作品", subject.work)
      field("统一角色 ID", subject.role)
      field("服装版本 ID（可空）", subject.costume)
      let names = ["背身", "裁切", "遮挡", "画面有海报", "有路人", "有镜像", "同人跨妆"]
      ForEach(tags.indices, id: \.self) { k in
        Toggle(
          names[k],
          isOn: Binding {
            subject.wrappedValue.tags?.contains(tags[k]) == true
          } set: { on in
            if on {
              subject.wrappedValue.tags?.append(tags[k])
            } else {
              subject.wrappedValue.tags?.removeAll { $0 == tags[k] }
            }
          })
      }
    } else {
      choice("景别", subject.framing, ["full", "half", "close"], ["全身", "半身", "特写"])
      choice("姿势", subject.pose, ["raised", "seated", "upright"], ["举手", "坐", "站"])
      HStack {
        flag("主体清晰", subject.clear)
        flag("背身", subject.back)
      }
      HStack {
        flag("裁切", subject.cropped)
        flag("遮挡", subject.occluded)
      }
      Text("按人物自身左右选关节后在图上点选。标全可见点，隐藏点留空。再按同一按钮取消选点。").font(.caption)
      let parts = ["肩", "肘", "腕", "髋", "膝", "踝"]
      LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())]) {
        ForEach(joints.indices, id: \.self) { k in
          let name = joints[k]
          HStack {
            Button((k % 2 == 0 ? "左" : "右") + parts[k / 2] + (joint == name ? " …" : "")) {
              joint = joint == name ? nil : name
            }.foregroundStyle(k % 2 == 0 ? Color.cyan : .orange)
            if subject.wrappedValue.visible?[name] != nil {
              Button("清除") { subject.wrappedValue.visible?[name] = nil }
            }
          }
        }
      }
    }
  }
}
