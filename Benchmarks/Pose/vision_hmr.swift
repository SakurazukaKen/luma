import Foundation

// Offline reference for the two existing, frozen Mac worker profiles.
// The benchmark passes one checksum-verified public JPEG through stdin.
@main enum VisionReference {
    static func main() throws {
        let bytes = FileHandle.standardInput.readDataToEndOfFile()
        guard PoseWorker.supports(bytes),
              let input = try AnalysisAccess.decodeInput(name: "input.jpg", verified: bytes, raw: false, jpeg: true)
        else { throw PoseWorker.Failure.invalidResult }
        var results: [String: Any] = [:]
        for version in [PoseWorker.Version.v1, .v2] {
            results[version.rawValue] = try PoseWorker.analyze(input.image, digest: input.version.digest, version: version)
        }
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: results))
    }
}
