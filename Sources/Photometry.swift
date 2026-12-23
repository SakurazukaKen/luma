import Foundation
import CoreGraphics

// All statistics describe the displayed sRGB rendition, not incident
// illumination, physical exposure or white balance at the scene.
struct Photometry: Codable {
    static let version = "sRGB-contours1-v1"
    let model: String
    let camera: CameraGeometry
    let brightness, contrast, warmBias, saturation: Double
    let horizontal, vertical: Double  // right minus left, bottom minus top
    private let tiles: [Tile]
    private struct Tile: Codable {
        let center: CGPoint
        let mean, contrast: Double
    }

    var color: String { warmBias > 0.07 ? "偏暖" : warmBias < -0.07 ? "偏冷" : "冷暖不明显" }
    var lightBias: String {
        guard max(abs(horizontal), abs(vertical)) > 0.08 else { return "明暗方向不明显" }
        if abs(horizontal) > abs(vertical) { return horizontal > 0 ? "右侧较亮" : "左侧较亮" }
        return vertical > 0 ? "下方较亮" : "上方较亮"
    }

    struct Background {
        let mean, negativeSpace: Double
        let detail: Double
    }

    func background(excluding regions: [CGRect]) -> Background? {
        let outside = tiles.filter { tile in !regions.contains { $0.contains(tile.center) } }
        guard outside.count >= tiles.count / 20 else { return nil }
        let count = Double(outside.count)
        return Background(mean: outside.reduce(0) { $0 + $1.mean } / count,
                          negativeSpace: Double(outside.filter { $0.contrast < 0.045 }.count) / Double(tiles.count),
                          detail: outside.reduce(0) { $0 + $1.contrast } / count)
    }

    static func analyze(_ image: CGImage) throws -> Self {
        let n = 192, side = 16
        guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { throw CocoaError(.fileReadCorruptFile) }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: n, height: n))
        defer { withExtendedLifetime(ctx) {} }
        var tiles = [Tile]()
        var sum = 0.0, squares = 0.0, warm = 0.0, saturation = 0.0, dx = 0.0, dy = 0.0
        for y in stride(from: 0, to: n, by: side) {
            for x in stride(from: 0, to: n, by: side) {
                var total = 0.0, power = 0.0
                for row in y..<y+side {
                    for column in x..<x+side {
                        let p = bytes + (row*n + column)*4
                        let r = Double(p[0])/255, g = Double(p[1])/255, b = Double(p[2])/255
                        let luma = 0.2126*r + 0.7152*g + 0.0722*b
                        total += luma
                        power += luma*luma
                        warm += r - b
                        let peak = max(r,g,b)
                        if peak > 0 { saturation += 1 - min(r,g,b)/peak }
                    }
                }
                let count = Double(side*side), mean = total/count
                let point = CGPoint(x: Double(x + side/2)/Double(n), y: Double(y + side/2)/Double(n))
                tiles.append(Tile(center: point, mean: mean, contrast: sqrt(max(0, power/count - mean*mean))))
                sum += total
                squares += power
                dx += x < n/2 ? -total : total
                dy += y < n/2 ? -total : total
            }
        }
        let count = Double(n*n), mean = sum/count
        return Self(model: version, camera: try CameraGeometry.analyze(image),
                    brightness: mean, contrast: sqrt(max(0, squares/count - mean*mean)),
                    warmBias: warm/count, saturation: saturation/count,
                    horizontal: 2*dx/count, vertical: 2*dy/count, tiles: tiles)
    }
}
