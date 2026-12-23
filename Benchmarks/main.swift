import AppKit

let args = CommandLine.arguments
let base = URL(fileURLWithPath: fm.currentDirectoryPath).resolvingSymlinksInPath()
let library = base.appendingPathComponent("mac")
let ratings = try Ratings(base.appendingPathComponent("ratings.sqlite"))
let count = Int(args[2])!

func photos(_ folder: URL) throws -> [Shot] {
    assemble(try scan(folder.path, progress: { _ in }, cancelled: { false }), root: folder.path)
}

switch args[1] {
case "generate":
    let folder = dir(args[3]).appendingPathComponent("DCIM/260101")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    for i in 0..<count {
        try autoreleasepool {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 192, bitsPerPixel: 0)!
            // Encode session and frame as large blocks so JPEG compression preserves differences.
            for y in 0..<64 {
                for x in 0..<64 {
                    let offset = (y * 64 + x) * 3
                    bitmap.bitmapData![offset] = (i >> (x / 4)) & 1 == 1 ? 255 : 0
                    bitmap.bitmapData![offset + 1] = UInt8(y * 4)
                    bitmap.bitmapData![offset + 2] = UInt8(truncatingIfNeeded: i / 6 * 97)
                }
            }
            try bitmap.representation(using: .jpeg, properties: [:])!.write(
                to: folder.appendingPathComponent("P\(i).JPG"), options: .withoutOverwriting)
        }
    }
case "import":
    let volume = dir(args[3])
    let source = volume.appendingPathComponent("DCIM")
    let items = try photos(source).map { BatchInput(photo: $0, rating: 0, catalogDate: "2026-01-01") }
    var task = TransferJob(route: .card, source: source.path, destination: library.path,
                           items: items, cardID: cardIdentity(volume))
    try task.execute(TransferMeter(StopFlag()) { _,_,_ in }, limit: 32_000_000_000,
                     records: base.appendingPathComponent("records"), validate: { _ in }, accepted: { _,_ in })
    guard task.complete && items.count == count else { throw fault("导入失败 \(task.failures)") }
case "rate", "offline", "cold":
    let shots = try photos(library).map { $0.identified(ratings.identities.cached[$0.id]) }
    try ratings.index(shots, receipts: [:])
    if args[1] == "rate" {
        func number(_ shot: Shot) -> Int { Int(shot.stem.dropFirst())! }
        for shot in shots.sorted(by: { number($0) < number($1) }) {
            try ratings.set(shot, number(shot) % 6)
        }
        break
    }
    var seen = [String: Int]()
    for shot in shots {
        autoreleasepool {
            if render(Request(shot: shot, quality: .view)) != nil {
                seen[String(shot.path(shot.main).dropFirst(base.path.count + 1))] = ratings.value(shot)
            }
        }
    }
    try JSONEncoder().encode(seen).write(to: base.appendingPathComponent(args[1] + ".json"))
default: fatalError()
}
