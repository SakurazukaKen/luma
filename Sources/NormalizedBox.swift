import Foundation

// Preserve the existing wire representation [left, top, right, bottom].
// Only construct a rectangle after validating all four normalized coordinates.
struct NormalizedBox {
    let rect: CGRect

    init?(_ values: [Double]) {
        guard values.count == 4, values.allSatisfy({ (0...1).contains($0) }),
              values[0] < values[2], values[1] < values[3] else { return nil }
        rect = CGRect(x: values[0], y: values[1], width: values[2] - values[0], height: values[3] - values[1])
    }

    var area: CGFloat { rect.width * rect.height }

    func intersection(_ other: Self) -> CGFloat {
        let overlap = rect.intersection(other.rect)
        return overlap.isNull ? 0 : overlap.width * overlap.height
    }

    func pixels(width: Int, height: Int) -> CGRect {
        rect.applying(CGAffineTransform(scaleX: CGFloat(width), y: CGFloat(height)))
    }
}
