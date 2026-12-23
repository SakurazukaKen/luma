import CoreGraphics
import Vision

// Fit the change in slope between long, apparently vertical edges. This
// assumes rectilinear perspective, upright scenery and a centred crop. It
// cannot distinguish converging scenery from camera pitch on its own.
struct CameraGeometry: Codable {
    enum Pitch: String, Codable { case up = "仰拍", level = "平拍", down = "俯拍" }
    struct Line: Codable {
        let top, bottom: CGPoint  // upright, unit coordinates, y down
        var slope: Double { (bottom.x - top.x) / (bottom.y - top.y) }
        var intercept: Double { top.x + (0.5 - top.y) * slope }
    }
    let lines: [Line]
    var pitch: Pitch?
    var rollDegrees: Double? // clockwise positive
    var heightMeters: Double? { nil }
    var distanceMeters: Double? { nil }

    static func analyze(_ image: CGImage) throws -> Self {
        let request = VNDetectContoursRequest()
        request.revision = 1
        request.maximumImageDimension = 768
        try VNImageRequestHandler(cgImage: image).perform([request])
        guard let contours = request.results?.first else { return Self(lines: []) }
        let aspect = Double(image.width) / Double(image.height)
        var edges = [Line]()
        for i in 0..<contours.contourCount {
            let contour = try contours.contour(at: i)
            guard contour.pointCount >= 2 else { continue }
            let shape = try contour.polygonApproximation(epsilon: 0.004)
            let points = shape.normalizedPoints.map { CGPoint(x: Double($0.x), y: 1 - Double($0.y)) }
            for (a,b) in zip(points, points.dropFirst()) where abs(a.y-b.y) >= 0.28 {
                let edge = a.y < b.y ? Line(top: a, bottom: b) : Line(top: b, bottom: a)
                guard abs(edge.slope * aspect) < 0.45, (0.02...0.98).contains(edge.intercept)
                else { continue }
                edges.append(edge)
            }
        }
        let sorted = edges.sorted { $0.intercept < $1.intercept }
        var lines = [Line]()
        for edge in sorted {
            if let last = lines.last, edge.intercept - last.intercept < 0.045 { continue }
            lines.append(edge)
        }
        var result = Self(lines: lines)
        guard lines.count >= 3, lines.first!.intercept < 0.32, lines.last!.intercept > 0.68 else { return result }
        let n = Double(lines.count)
        let x = lines.reduce(0) { $0 + $1.intercept } / n
        let y = lines.reduce(0) { $0 + $1.slope } / n
        let covariance = lines.reduce(0) { $0 + ($1.intercept - x) * ($1.slope - y) }
        let variance = lines.reduce(0) { $0 + pow($1.intercept - x, 2) }
        let gradient = covariance / variance
        guard lines.allSatisfy({ abs($0.slope - y - ($0.intercept - x) * gradient) * aspect < 0.035 })
        else { return result }
        let centerSlope = y + (0.5 - x) * gradient
        result.rollDegrees = -atan(centerSlope * aspect) * 180 / .pi
        if abs(gradient) <= 0.06 { result.pitch = .level }
        if abs(gradient) >= 0.14 { result.pitch = gradient > 0 ? .up : .down }
        return result
    }
}
