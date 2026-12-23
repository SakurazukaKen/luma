import CryptoKit
import Foundation
import ImageIO
import Vision

struct Input: Decodable {
  let path: String
  let sha256: String
}

struct Person: Encodable {
  var points: [String: [Double]] = [:]
  var confidence: [String: Float] = [:]
  var box: [Double] = []
  var render: String?
  var failure: String?
}

struct Frame: Encodable {
  var people: [Person] = []
  var error: String?
  var pitch: String?
  var size: [Int] = []
}

let joints: [String: VNHumanBodyPoseObservation.JointName] = [
  "leftShoulder": .leftShoulder, "leftElbow": .leftElbow, "leftWrist": .leftWrist,
  "rightShoulder": .rightShoulder, "rightElbow": .rightElbow, "rightWrist": .rightWrist,
  "leftHip": .leftHip, "leftKnee": .leftKnee, "leftAnkle": .leftAnkle,
  "rightHip": .rightHip, "rightKnee": .rightKnee, "rightAnkle": .rightAnkle,
  "nose": .nose, "leftEar": .leftEar, "rightEar": .rightEar,
]

let joints3D: [String: VNHumanBodyPose3DObservation.JointName] = [
  "leftShoulder": .leftShoulder, "leftElbow": .leftElbow, "leftWrist": .leftWrist,
  "rightShoulder": .rightShoulder, "rightElbow": .rightElbow, "rightWrist": .rightWrist,
  "leftHip": .leftHip, "leftKnee": .leftKnee, "leftAnkle": .leftAnkle,
  "rightHip": .rightHip, "rightKnee": .rightKnee, "rightAnkle": .rightAnkle,
  "root": .root, "centerHead": .centerHead, "centerShoulder": .centerShoulder,
]

func subject(_ observation: VNHumanBodyPoseObservation, _ image: CGImage) throws -> Person? {
  let all = try observation.recognizedPoints(.all)
  var person = Person()
  var rect = CGRect.null
  for (name, key) in joints {
    guard let point = all[key], point.confidence >= 0.3 else { continue }
    let x = point.x * Double(image.width)
    let y = (1 - point.y) * Double(image.height)
    guard x.isFinite, y.isFinite else { continue }
    person.points[name] = [x, y]
    person.confidence[name] = point.confidence
    rect = rect.union(CGRect(x: x, y: y, width: 0, height: 0))
  }
  guard person.points.count >= 3, rect.height > 0 else { return nil }
  let pad = max(rect.width, rect.height) * 0.1
  let box = rect.insetBy(dx: -pad, dy: -pad).intersection(
    CGRect(x: 0, y: 0, width: image.width, height: image.height))
  guard !box.isEmpty else { return nil }
  person.box = [box.minX, box.minY, box.width, box.height]
  return person
}

// Estimate vertical convergence only when two near-upright rectangles agree.
// This depends on a scene assumption, independent of the model's posture.
func pitch(_ rectangles: [VNRectangleObservation]) -> String? {
  var votes: [String] = []
  for r in rectangles where r.boundingBox.height > 0.2 && r.boundingBox.width > 0.1 {
    let top = r.topRight.x - r.topLeft.x
    let bottom = r.bottomRight.x - r.bottomLeft.x
    guard min(top, bottom) > 0.1, abs(r.topLeft.y - r.topRight.y) < 0.04,
      abs(r.bottomLeft.y - r.bottomRight.y) < 0.04
    else { continue }
    let change = (top - bottom) / (max(top, bottom) * r.boundingBox.height)
    votes.append(change > 0.12 ? "down" : change < -0.12 ? "up" : "level")
  }
  return votes.count >= 2 && Set(votes).count == 1 ? votes.first : nil
}

func mannequin(_ person: Person, image: CGImage, group: Bool, prefix: String) throws {
  let b = person.box
  let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
  let rect = CGRect(x: b[0], y: b[1], width: b[2], height: b[3])
  let crop =
    group
    ? rect.insetBy(dx: -rect.width * 0.15, dy: -rect.height * 0.15).integral.intersection(bounds)
    : bounds
  guard let input = image.cropping(to: crop) else { throw PoseError.incomplete }
  let request = VNDetectHumanBodyPose3DRequest()
  request.revision = 1
  try VNImageRequestHandler(cgImage: input).perform([request])
  guard let result = request.results?.first else { throw PoseError.incomplete }
  var body: [String: V] = [:]
  var residuals = [Double]()
  var scales = [Float]()
  let root = try result.pointInImage(.root)
  for (name, key) in joints3D {
    let matrix = try result.cameraRelativePosition(key)
    let t = matrix.columns.3
    let p = V(t.x, t.y, t.z)
    guard simd_length(p).isFinite else { throw PoseError.incomplete }
    body[name] = p
  }
  guard let origin = body["root"] else { throw PoseError.incomplete }
  for (name, key) in joints3D {
    guard let p = body[name] else { continue }
    let point = try result.pointInImage(key)
    let x = point.x * crop.width
    let y = (1 - point.y) * crop.height
    if let xy = person.points[name] {
      residuals.append(hypot(x + crop.minX - xy[0], y + crop.minY - xy[1]))
    }
    let span = hypot(p.x - origin.x, p.y - origin.y)
    if span > 0.1 {
      let distance = hypot(x - root.x * crop.width, y - (1 - root.y) * crop.height)
      scales.append(Float(distance) / span)
    }
  }
  guard residuals.count >= 4, residuals.sorted()[residuals.count / 2] < rect.height * 0.15,
    !scales.isEmpty
  else { throw PoseError.incomplete }
  let resize = 512 / max(bounds.width, bounds.height)
  let scale = scales.sorted()[scales.count / 2] * Float(resize)
  let x = crop.minX + crop.width * root.x
  let y = crop.minY + crop.height * (1 - root.y)
  guard scale.isFinite, x.isFinite, y.isFinite else { throw PoseError.incomplete }
  try render(
    body, prefix: prefix, size: [Int(bounds.width * resize), Int(bounds.height * resize)],
    root: [Float(x * resize), Float(y * resize)], scale: scale)
}

var seconds: [String: Double] = [:]
func timed<T>(_ key: String, _ action: () throws -> T) rethrows -> T {
  let start = ProcessInfo.processInfo.systemUptime
  defer { seconds[key, default: 0] += ProcessInfo.processInfo.systemUptime - start }
  return try action()
}

func process(_ index: Int, _ row: Input, root: URL) throws -> Frame {
  let data = try timed("readHash") {
    try Data(contentsOf: root.appendingPathComponent(row.path))
  }
  let digest = timed("readHash") {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  guard digest == row.sha256 else { return Frame(error: "digestMismatch") }
  let image = try timed("decode") {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 960,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetType(source) as String? == "public.jpeg",
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { throw PoseError.decode }
    return image
  }
  let pose = VNDetectHumanBodyPoseRequest()
  pose.revision = 1
  let rects = VNDetectRectanglesRequest()
  rects.revision = 1
  rects.maximumObservations = 8
  try timed("vision2D") { try VNImageRequestHandler(cgImage: image).perform([pose, rects]) }
  var frame = Frame(pitch: pitch(rects.results ?? []), size: [image.width, image.height])
  frame.people = try (pose.results ?? []).compactMap { try subject($0, image) }
  for i in frame.people.indices {
    let prefix = "view-\(index)-\(i)"
    do {
      try timed("vision3DAndRender") {
        try mannequin(frame.people[i], image: image, group: frame.people.count > 1, prefix: prefix)
      }
      frame.people[i].render = prefix
    } catch {
      frame.people[i].failure = (error as? PoseError).map { String(describing: $0) } ?? "vision3D"
    }
  }
  return frame
}

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let rows = try JSONDecoder().decode(
  [Input].self, from: Data(contentsOf: URL(fileURLWithPath: "rows.json")))
var frames = [String: Frame]()
var latencies = [Double]()
for (i, row) in rows.enumerated() {
  let start = ProcessInfo.processInfo.systemUptime
  frames[row.path] = autoreleasepool {
    do { return try process(i, row, root: root) } catch PoseError.decode {
      return Frame(error: "decode")
    } catch { return Frame(error: "readOrVision") }
  }
  latencies.append(ProcessInfo.processInfo.systemUptime - start)
}
seconds["first"] = latencies.first
seconds["p95"] = latencies.sorted()[Int(ceil(Double(rows.count) * 0.95)) - 1]
try timed("write") {
  try JSONEncoder().encode(frames).write(to: URL(fileURLWithPath: "frames.json"))
}
try JSONEncoder().encode(seconds).write(to: URL(fileURLWithPath: "seconds.json"))
