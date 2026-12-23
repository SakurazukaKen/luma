import Foundation

struct Failure: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

// Python's graders distinguish a missing key from JSON null.
@propertyWrapper struct Nullable<Value: Codable & Equatable>: Codable, Equatable {
  var wrappedValue: Value?
  init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }
  init(from decoder: Decoder) throws {
    wrappedValue = try decoder.singleValueContainer().decode(Value?.self)
  }
  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(wrappedValue)
  }
}

struct Vote: Codable, Equatable {
  let query, text, path: String
  @Nullable var reference: String?
  @Nullable var relevant: Bool?
}

struct Face: Codable, Equatable {
  var kind: String
  var person, makeup, costume: String?
  var clear, back, cropped, occluded: Bool?

  var complete: Bool {
    if kind != "subject" { return ["poster", "bystander", "mirror", "false"].contains(kind) }
    return clear != nil && [person, makeup, costume].allSatisfy(confirmed)
  }
}

func confirmed(_ text: String?) -> Bool {
  guard let text, text == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
  return !["", "?", "unknown", "未知"].contains(text.lowercased())
}

struct Detection: Codable, Equatable {
  let box: [Double]
  @Nullable var label: Face?
}

let joints = ["Shoulder", "Elbow", "Wrist", "Hip", "Knee", "Ankle"].flatMap {
  ["left" + $0, "right" + $0]
}
let tags = ["back", "cropped", "occluded", "poster", "bystander", "mirror", "crossMakeup"]

struct Subject: Codable, Equatable {
  var box: [Double]
  var person, work, role, costume: String?
  var tags: [String]?
  var clear, back, cropped, occluded: Bool?
  var framing, pose: String?
  var visible: [String: [Double]]?

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(box, forKey: .box)
    if let visible {
      try c.encode(visible, forKey: .visible)
      try c.encode(framing, forKey: .framing)
      try c.encode(pose, forKey: .pose)
      try c.encode(clear, forKey: .clear)
      try c.encode(back, forKey: .back)
      try c.encode(cropped, forKey: .cropped)
      try c.encode(occluded, forKey: .occluded)
    } else {
      try c.encode(person, forKey: .person)
      try c.encode(work, forKey: .work)
      try c.encode(role, forKey: .role)
      try c.encode(costume, forKey: .costume)
      try c.encode(tags ?? [], forKey: .tags)
    }
  }

  func valid(in size: [Double]) -> Bool {
    guard box.count == 4, size.count == 2, box[0] >= 0, box[1] >= 0,
      box[2] > 0, box[3] > 0, box[0] + box[2] <= size[0], box[1] + box[3] <= size[1]
    else { return false }
    return (visible ?? [:]).allSatisfy { name, point in
      joints.contains(name) && point.count == 2 && (0...size[0]).contains(point[0])
        && (0...size[1]).contains(point[1])
    }
  }
}

struct Photo: Codable, Equatable {
  var reviewed: Bool
  var detected: [Detection]?
  var missed: [Face]?
  var subjects: [Subject]?
  var size: [Double]?
  var pitch: String?

  func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(reviewed, forKey: .reviewed)
    try c.encodeIfPresent(detected, forKey: .detected)
    try c.encodeIfPresent(missed, forKey: .missed)
    try c.encodeIfPresent(subjects, forKey: .subjects)
    if let size {
      try c.encode(size, forKey: .size)
      try c.encode(pitch, forKey: .pitch)
    }
  }

  var blank: Photo {
    var copy = self
    copy.reviewed = false
    for index in (detected ?? []).indices { copy.detected?[index].label = nil }
    if detected != nil { copy.missed = [] }
    if subjects != nil { copy.subjects = [] }
    copy.pitch = nil
    return copy
  }

  var complete: Bool {
    if let subjects {
      guard Set(subjects.map(\.box)).count == subjects.count else { return false }
      if let size {
        return subjects.allSatisfy {
          $0.valid(in: size) && $0.visible != nil && $0.clear != nil && $0.back != nil
            && $0.cropped != nil && $0.occluded != nil
        }
      }
      return Set(subjects.map(\.person)).count == subjects.count
        && subjects.allSatisfy {
          $0.valid(in: [1, 1]) && [$0.person, $0.work, $0.role].allSatisfy(confirmed)
            && ($0.costume == nil || confirmed($0.costume))
        }
    }
    guard let detected, let missed else { return false }
    return detected.allSatisfy { $0.label?.complete == true } && missed.allSatisfy(\.complete)
  }
}

enum Answer {
  case photo(Photo)
  case vote(Bool?)
}

struct Form: Codable, Equatable {
  let snapshot: String
  var judgements: [Vote]?

  var photos: [String: Photo]?
  var splitVerified, sampleVerified: Bool?
  var heldOutRoles: [String]?
  var paths: [String] { judgements?.map(\.path) ?? photos?.keys.sorted() ?? [] }
  var name: String { photos == nil ? "review-filled" : "filled" }

  mutating func change(_ answer: Answer, index: Int, path: String) throws {
    switch answer {
    case .photo(let photo):
      guard photos?[path]?.blank == photo.blank else { throw Failure("原始框或尺寸不符") }
      guard !photo.reviewed || photo.complete else { throw Failure("请先补齐主体信息") }
      photos?[path] = photo
    case .vote(let value):
      guard judgements != nil else { throw Failure("模板不匹配") }
      judgements?[index].relevant = value
    }
  }

  func exactlyRepresents(_ data: Data) throws -> Bool {
    let encoded =
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? NSDictionary
    return try encoded == JSONSerialization.jsonObject(with: data) as? NSDictionary
  }

  func matches(_ original: Form) -> Bool {
    var pristine = self
    for index in (judgements ?? []).indices { pristine.judgements?[index].relevant = nil }
    pristine.photos = photos?.mapValues(\.blank)
    return pristine == original
  }
}

final class Session {
  let paths: [String]
  private(set) var form: Form
  let destination: URL
  private let template: URL
  private let original: Data
  private var lastSave: Data?

  init(run: URL, reviewer: String = "") throws {
    guard reviewer.range(of: "^[a-zA-Z0-9_]{0,24}$", options: .regularExpression) != nil
    else { throw Failure("评审代号限 24 位英文字母、数字或下划线") }
    template = try localPath(run, "review.json")
    original = try Data(contentsOf: template)
    let blank = try JSONDecoder().decode(Form.self, from: original)
    paths = blank.paths
    guard !paths.isEmpty, (blank.judgements == nil) != (blank.photos == nil),
      blank.splitVerified != true, blank.sampleVerified != true,
      blank.heldOutRoles?.isEmpty != false,
      blank.matches(blank), try blank.exactlyRepresents(original)
    else { throw Failure("模板为空、已填写或版本不兼容") }
    let suffix = reviewer.isEmpty ? "" : "-" + reviewer
    destination = try localPath(run, blank.name + suffix + ".json")
    if FileManager.default.fileExists(atPath: destination.path) {
      let data = try Data(contentsOf: destination)
      let saved = try JSONDecoder().decode(Form.self, from: data)
      guard saved.matches(blank), try saved.exactlyRepresents(data) else {
        throw Failure("已有标注与模板不符")
      }
      form = saved
      lastSave = data
    } else {
      form = blank
    }
  }

  func done(_ index: Int) -> Bool {
    form.photos?[paths[index]]?.reviewed ?? (form.judgements?[index].relevant != nil)
  }

  func nextPending(after index: Int = -1) -> Int? {
    for step in 1...paths.count {
      let candidate = (index + step) % paths.count
      if !done(candidate) { return candidate }
    }
    return nil
  }

  func save(_ answer: Answer, at index: Int) throws {
    var changed = form
    try changed.change(answer, index: index, path: paths[index])
    let bytes = try JSONEncoder().encode(changed)
    let lock = try FileHandle(forReadingFrom: template)
    defer { try? lock.close() }
    guard flock(lock.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw Failure("另一评审正在保存") }
    _ = try localPath(template.deletingLastPathComponent(), destination.lastPathComponent)
    guard try Data(contentsOf: template) == original else { throw Failure("模板已改变，停止写入") }
    if let lastSave {
      guard try Data(contentsOf: destination) == lastSave else { throw Failure("标注已在别处修改") }
      try bytes.write(to: destination, options: .atomic)
    } else {
      let temporary = destination.deletingLastPathComponent().appendingPathComponent(
        UUID().uuidString)
      try bytes.write(to: temporary, options: .withoutOverwriting)
      defer { try? FileManager.default.removeItem(at: temporary) }
      try FileManager.default.linkItem(at: temporary, to: destination)
    }
    lastSave = bytes
    form = changed
  }
}

struct ImageSpace {
  let size: [Double]
  let area: CGSize

  func point(_ p: CGPoint) -> [Double] {
    [min(1, max(0, p.x / area.width)) * size[0], min(1, max(0, p.y / area.height)) * size[1]]
  }

  func box(from start: CGPoint, to end: CGPoint) -> [Double] {
    let a = point(start)
    let b = point(end)
    return [min(a[0], b[0]), min(a[1], b[1]), abs(a[0] - b[0]), abs(a[1] - b[1])]
  }
}
