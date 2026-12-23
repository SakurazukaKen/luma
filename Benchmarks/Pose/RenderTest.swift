import Foundation

@main
struct RenderTest {
  static func main() throws {
    var joints: [String: SIMD3<Float>] = [
      "root": .zero, "centerHead": [0, 0.73, 0], "centerShoulder": [0, 0.53, 0],
    ]
    for (side, s) in [("left", Float(1)), ("right", Float(-1))] {
      joints[side + "Shoulder"] = [s * 0.18, 0.53, 0]
      joints[side + "Elbow"] = [s * 0.3, 0.28, 0]
      joints[side + "Wrist"] = [s * 0.3, 0.28, 0.27]
      joints[side + "Hip"] = [s * 0.11, 0, 0]
      joints[side + "Knee"] = [s * 0.14, -0.42, 0]
      joints[side + "Ankle"] = [s * 0.15, -0.84, 0]
    }
    try render(joints, prefix: ".build/test", size: [320, 400], root: [160, 200], scale: 200)
    let front = try Data(contentsOf: URL(fileURLWithPath: ".build/test-front.png"))
    let side = try Data(contentsOf: URL(fileURLWithPath: ".build/test-side.png"))
    precondition(front.count > 3000 && side.count > 3000 && front != side)
  }
}
