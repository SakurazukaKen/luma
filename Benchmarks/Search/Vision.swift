import CryptoKit
import Foundation
import Vision

struct Copy: Decodable {
    let path, sha256: String
}

struct Measurement: Encodable {
    var weights: [String: Int] = [:]
    var decode = 0.0
    var inference = 0.0
    var error: String?
}

enum Problem: Error { case digestMismatch, invalidImage }

func measure(_ copy: Copy) -> Measurement {
    var result = Measurement()
    do {
        let start = ProcessInfo.processInfo.systemUptime
        let data = try Data(contentsOf: URL(fileURLWithPath: copy.path))
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard copy.sha256 == hash else { throw Problem.digestMismatch }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw Problem.invalidImage }
        let decoded = ProcessInfo.processInfo.systemUptime
        result.decode = decoded - start
        let request = VNClassifyImageRequest()
        request.revision = VNClassifyImageRequestRevision2
        try VNImageRequestHandler(cgImage: image).perform([request])
        for label in (request.results ?? []).prefix(32) {
            let weight = Int((label.confidence * 1_000_000).rounded())
            if weight > 0 { result.weights[label.identifier] = weight }
        }
        result.inference = ProcessInfo.processInfo.systemUptime - decoded
    } catch {
        result.error = String(describing: error)
    }
    return result
}

let input = FileHandle.standardInput.readDataToEndOfFile()
let copies = try JSONDecoder().decode([Copy].self, from: input)
let results = copies.map { copy in autoreleasepool { measure(copy) } }
FileHandle.standardOutput.write(try JSONEncoder().encode(results))
