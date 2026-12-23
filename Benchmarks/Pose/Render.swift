import Foundation
import ImageIO
import simd

typealias V = SIMD3<Float>
enum PoseError: Error { case incomplete, render, decode }

private struct Body {
  var parts: [(V, V, Float)] = []

  init(_ joints: [String: V]) throws {
    func direction(_ from: String, _ to: String) throws -> V {
      guard let a = joints[from], let b = joints[to], simd_distance(a, b) > 0.001
      else { throw PoseError.incomplete }
      return simd_normalize(b - a)
    }
    let up = try direction("root", "centerShoulder")
    let across = try direction("rightShoulder", "leftShoulder")
    let forward = simd_cross(across, up)
    let neck = up * 0.52
    let head = try direction("centerShoulder", "centerHead")
    parts = [
      (-up * 0.03, up * 0.39, 0.132), (up * 0.18, neck, 0.16),
      (neck, neck + head * 0.17, 0.061), (neck + head * 0.13, neck + head * 0.268, 0.096),
      (neck + head * 0.19 + forward * 0.084, neck + head * 0.18 + forward * 0.111, 0.017),
    ]
    for (side, sign) in [("left", Float(1)), ("right", Float(-1))] {
      let shoulder = neck + across * (sign * 0.18)
      let hip = try direction("rightHip", "leftHip") * (sign * 0.105)
      let elbow = try shoulder + direction(side + "Shoulder", side + "Elbow") * 0.30
      let arm = try direction(side + "Elbow", side + "Wrist")
      let wrist = elbow + arm * 0.26
      let knee = try hip + direction(side + "Hip", side + "Knee") * 0.425
      let ankle = try knee + direction(side + "Knee", side + "Ankle") * 0.42
      parts += [
        (neck, shoulder, 0.076), (shoulder, elbow, 0.06),
        (elbow, wrist, 0.047), (wrist, wrist + arm * 0.135, 0.046),
        (.zero, hip, 0.093), (hip, knee, 0.087),
        (knee, ankle, 0.061), (ankle, ankle - up * 0.035 + forward * 0.185, 0.059),
      ]
    }
  }
}

// Orthographic ray intersections with solid ellipsoids. Positive Z faces the viewer.
private func draw(_ parts: [(V, V, Float)], path: String, width: Int, height: Int) throws {
  var depth = [Float](repeating: -.infinity, count: width * height)
  var pixels = [UInt8](repeating: 52, count: width * height)
  let light = simd_normalize(V(-0.5, -0.8, 0.65))
  for (a, b, r) in parts {
    let axis = b - a
    let length = simd_length(axis)
    guard length > 0, length.isFinite, r > 0 else { throw PoseError.incomplete }
    let unit = axis / length
    let middle = (a + b) * 0.5
    let major = length * 0.5 + r * 0.58
    // Metric of an ellipsoid whose long axis follows the body segment.
    let k = (r * r) / (major * major) - 1
    func metric(_ v: V) -> V { v + unit * (k * simd_dot(v, unit)) }
    let z = metric([0, 0, 1])
    let lo = simd_clamp(simd_min(a, b) - r, .zero, V(Float(width), Float(height), 0))
    let hi = simd_clamp(simd_max(a, b) + r, .zero, V(Float(width), Float(height), 0))
    for y in Int(lo.y)..<Int(ceil(hi.y)) {
      for x in Int(lo.x)..<Int(ceil(hi.x)) {
        var p = V(Float(x) - middle.x, Float(y) - middle.y, 0)
        let halfB = simd_dot(p, z)
        let discriminant = halfB * halfB - z.z * (simd_dot(p, metric(p)) - r * r)
        guard discriminant > 0 else { continue }
        p.z = (sqrt(discriminant) - halfB) / z.z
        let i = y * width + x
        guard middle.z + p.z > depth[i] else { continue }
        depth[i] = middle.z + p.z
        let normal = simd_normalize(metric(p))
        pixels[i] = UInt8(141 + 110 * max(0, simd_dot(normal, light)))
      }
    }
  }
  let url = URL(fileURLWithPath: path)
  guard depth.contains(where: { $0.isFinite }),
    let provider = CGDataProvider(data: Data(pixels) as CFData),
    let image = CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
      bitmapInfo: [], provider: provider, decode: nil,
      shouldInterpolate: false, intent: .defaultIntent),
    let dst = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)
  else { throw PoseError.render }
  CGImageDestinationAddImage(dst, image, nil)
  guard CGImageDestinationFinalize(dst) else { throw PoseError.render }
}

func render(
  _ joints: [String: V], prefix: String, size: SIMD2<Int>, root: SIMD2<Float>, scale: Float
) throws {
  let body = try Body(joints)
  for side in [false, true] {
    let zoom = side ? Float(175) : scale
    func screen(_ v: V) -> V {
      if side { return V(-v.z, -v.y, v.x) * zoom + V(200, 200, 0) }
      return V(v.x, -v.y, v.z) * zoom + V(root.x, root.y, 0)
    }
    try draw(
      body.parts.map { (screen($0.0), screen($0.1), $0.2 * zoom) },
      path: prefix + (side ? "-side.png" : "-front.png"),
      width: side ? 400 : size.x, height: side ? 400 : size.y)
  }
}
