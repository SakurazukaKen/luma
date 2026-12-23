import CoreGraphics
import Foundation
import ImageIO

// Standalone aperture and amber preview marker, drawn without AppKit or a window.
let output = URL(fileURLWithPath: CommandLine.arguments[1])
func block(_ name: String, _ bytes: Data) -> Data {
    var length = UInt32(bytes.count + 8).bigEndian
    return Data(name.utf8) + Data(bytes: &length, count: 4) + bytes
}
var family = Data()
let colors = CGColorSpace(name: CGColorSpace.sRGB)!
for (type, pixels) in [("icp4", 16), ("icp5", 32), ("ic11", 32), ("ic12", 64),
                       ("ic07", 128), ("ic08", 256), ("ic13", 256), ("ic09", 512),
                       ("ic14", 512), ("ic10", 1024)] {
    let canvas = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                           bytesPerRow: 0, space: colors, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    canvas.scaleBy(x: CGFloat(pixels) / 100, y: CGFloat(pixels) / 100)
    let outline = CGPath(roundedRect: CGRect(x: 7, y: 7, width: 86, height: 86), cornerWidth: 20, cornerHeight: 20, transform: nil)
    canvas.addPath(outline)
    canvas.clip()
    let gradient = CGGradient(colorSpace: colors, colorComponents: [0.12,0.27,0.31,1, 0.04,0.06,0.13,1],
                              locations: [0,1], count: 2)!
    canvas.drawLinearGradient(gradient, start: CGPoint(x: 32,y: 93), end: CGPoint(x: 65,y: 7), options: [])
    canvas.translateBy(x: 50, y: 50)
    for blade in 0..<6 {
        canvas.setFillColor(red: 0.24 + CGFloat(blade) * 0.07, green: 0.93, blue: 0.84, alpha: 1)
        canvas.move(to: CGPoint(x: -13, y: 13))
        canvas.addLine(to: CGPoint(x: 10, y: 13))
        canvas.addLine(to: CGPoint(x: 20, y: 30))
        canvas.addLine(to: CGPoint(x: -3, y: 30))
        canvas.fillPath()
        canvas.rotate(by: .pi / 3)
    }
    canvas.setFillColor(red: 1, green: 0.74, blue: 0.2, alpha: 1)
    canvas.move(to: CGPoint(x: 2, y: -44))
    canvas.addLine(to: CGPoint(x: 44, y: -2))
    canvas.addLine(to: CGPoint(x: 44, y: -44))
    canvas.fillPath()
    let bytes = NSMutableData()
    let target = CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(target, canvas.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(target))
    family.append(block(type, bytes as Data))
}
try block("icns", family).write(to: output, options: .withoutOverwriting)
let source = CGImageSourceCreateWithURL(output as CFURL, nil)!
precondition(CGImageSourceGetCount(source) >= 7)
