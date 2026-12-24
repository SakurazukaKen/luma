// Stand-in for the external model process. Only accepts the synthetic
// 512-pixel frame and the same stdin/argv contract as the bundled runtime.
import Foundation

let args = CommandLine.arguments
let photo = args.last == "--photo-session"
let png: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
let surface = args.last == "--surface"
guard args.count >= 8, args[4] == "--model", args[6] == "--metal", args[7] == "--sam3d" else { exit(2) }
func response() -> String? { try? String(contentsOfFile: args[5] + "/response", encoding: .utf8) }
let mode = response()
// A test may explicitly opt into counting process launches. Never log any payload.
if let log = FileHandle(forWritingAtPath: args[5] + "/launches") {
    try log.seekToEnd()
    let operation = photo ? "photo" : surface ? "surface" : "detect"
    try log.write(contentsOf: Data((operation + " " + FileManager.default.currentDirectoryPath + "\n").utf8))
    try log.close()
}
func holdWorker() throws {
    let path = FileManager.default.currentDirectoryPath
    try Data(path.utf8).write(to: URL(fileURLWithPath: args[5] + "/started"), options: .atomic)
    Thread.sleep(forTimeInterval: 5)
}
func delayedReply() throws {
    let started = URL(fileURLWithPath: args[5] + "/started")
    try Data().write(to: started, options: .withoutOverwriting)
    let deadline = Date().addingTimeInterval(5)
    while FileManager.default.fileExists(atPath: started.path) {
        guard Date() < deadline else { exit(4) }
        Thread.sleep(forTimeInterval: 0.01)
    }
}
let lens = mode == "focal" || mode == "held-focal" ? ["--focal35", "85.0"] : []
guard Array(args.dropFirst(8)) == lens + (photo ? ["--photo-session"] : surface ? ["--surface"] : []) else { exit(2) }
func body(_ x: Double, guided: Bool) -> [String: Any] {
    var joints = [String: Any](), guide = ["nose": [x, 0.1, 1]]
    for side in ["left", "right"] {
        let u = x + (side == "left" ? 0.08 : -0.08)
        for (i, name) in ["Shoulder","Elbow","Wrist","Hip","Knee","Ankle"].enumerated() {
            let y = 0.2 + Double(i) * 0.12
            joints[side + name] = ["x": u, "y": y, "confidence": 0.9, "visibility": "visible"]
            guide[side + name] = [u, y, 1]
        }
    }
    return guided ? ["joints": joints, "guide": guide] : ["joints": joints]
}
let stdinHandle = FileHandle.standardInput
let input: Data
if photo {
    let size = stdinHandle.readData(ofLength: 4)
    guard size.count == 4 else { exit(2) }
    let count = Int(size.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
    guard (1...32 * 1024 * 1024).contains(count) else { exit(2) }
    input = stdinHandle.readData(ofLength: count)
    guard input.count == count else { exit(2) }
} else {
    input = stdinHandle.readDataToEndOfFile()
}
var people: [[String: Any]] = []
if !surface {
    guard input.starts(with: png) else { exit(2) }
    if mode == "held-detect" { try delayedReply() }
    if mode == "slow-detect" { try holdWorker() }
    if mode == "detect-failed" { exit(1) }
    if mode == "single" {
        var person = body(0.5, guided: true)
        var joints = person["joints"] as! [String: Any]
        joints["nose"] = ["x": 0.5, "y": 0.1, "confidence": 0.9, "visibility": "visible"]
        person["joints"] = joints
        person["turn"] = "left"
        people = [person]
    } else if mode == "pair" {
        people = [body(0.8, guided: true), body(0.2, guided: true)]
    } else {
        people = [body(0.8, guided: true), body(0.5, guided: false), body(0.2, guided: mode != "first-unguided")]
    }
    var data = try JSONSerialization.data(withJSONObject: ["width": 512, "height": 512, "bodies": people])
    if photo && mode == "oversize" { data.append(Data(repeating: 32, count: 512 * 1024)) }
    if photo { data.append(10) }
    if photo && mode == "ignores-stop" { signal(SIGTERM, SIG_IGN) }
    FileHandle.standardOutput.write(data)
    if !photo { exit(0) }
    if mode == "ignores-stop" { try holdWorker(); exit(0) }
}
func nextLine() throws -> Data {
    var data = Data()
    while data.count < 8192, let byte = try stdinHandle.read(upToCount: 1)?.first {
        data.append(byte)
        if byte == 10 { return data }
    }
    exit(3)
}

while photo || surface {
    let requestData = photo ? try nextLine() : input
    let mode = response()
    guard let newline = requestData.firstIndex(of: 10),
          !photo || newline < 8192,
          photo ? newline + 1 == requestData.count : input.dropFirst(newline + 1).starts(with: png),
          let request = try JSONSerialization.jsonObject(with: requestData.prefix(newline)) as? [String: Any],
          let guide = request["guide"] as? [String: [Double]],
          let x = guide["nose"]?.first, guide == body(x, guided: true)["guide"] as? [String: [Double]]
    else { exit(3) }
    if photo && !people.contains(where: { ($0["guide"] as? [String: [Double]]) == guide }) { exit(3) }
    let more = request["more"] as? String
    if let more {
        guard photo, request.count == 2, UUID(uuidString: more)?.uuidString == more else { exit(3) }
    } else {
        guard request.count == 1, !photo || stdinHandle.readDataToEndOfFile().isEmpty else { exit(3) }
    }
    let vertex: [Float] = [Float(x), 0, 1]
    var vertices = Array(repeating: vertex, count: 18439).flatMap { $0 }
    var faces = (0..<(36874 * 3)).map { UInt16($0 % 18439) }
    switch mode {
    case "held-focal", "held-mesh": try delayedReply()
    case "slow": try holdWorker()
    case "nonfinite": vertices[0] = .nan
    case "behind": vertices[2] = 0
    case "depth": vertices[2] = 16.1
    case "outlier": vertices[1] = -17
    case "scale": vertices = vertices.map { $0 * 2 }
    case "badFace": faces[0] = 18439
    case "short": faces.removeLast()
    case "unavailable": print("null"); exit(0)
    case "failed": exit(1)
    default: break
    }
    var result: [String: Any] = [
        "format": "mhr-lod1-v1", "width": 512, "height": 512,
        "vertices": vertices.withUnsafeBytes { Data($0).base64EncodedString() },
        "faces": faces.withUnsafeBytes { Data($0).base64EncodedString() }
    ]
    switch mode {
    case "extra": result["source"] = "unexpected"
    case "wrong": result["format"] = "future"
    case "frame": result["height"] = 511
    case "encoding": result["vertices"] = "#" + (result["vertices"] as! String).dropFirst()
    default: break
    }
    if let more, mode != "no-token" {
        result = ["more": mode == "wrong-token" ? UUID().uuidString : more, "surface": result]
    }
    var data = try JSONSerialization.data(withJSONObject: result, options: photo ? .withoutEscapingSlashes : [])
    if photo { data.append(10) }
    if photo && mode == "extra-line" { data.append(Data("null\n".utf8)) }
    FileHandle.standardOutput.write(data)
    if more == nil { exit(0) }
}
