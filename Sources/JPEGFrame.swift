import CryptoKit
import Foundation
import ImageIO

// Cross-platform paired-JPEG coordinate key, also implemented in ingest.py.
// Hash the encoded picture (including ICC and all scan data) plus orientation.
// Ignore EXIF/XMP, IPTC and comments. If the header cannot be identified in
// the first block, keep the stricter whole-file version instead.
final class JPEGFrame {
    private var hash = SHA256()
    private var started = false
    private var available = false

    func update(_ data: Data) {
        if started {
            if available { hash.update(data: data) }
            return
        }
        started = true
        guard data.starts(with: [0xff, 0xd8]) else { return }
        var start = 0, offset = 2
        while offset + 4 <= data.count && data[offset] == 0xff {
            let marker = data[offset + 1]
            if marker == 0xda {
                hash.update(data: data[start...])
                available = true
                return
            }
            let length = Int(data[offset + 2]) * 256 + Int(data[offset + 3])
            let end = offset + 2 + length
            guard length >= 2 && end <= data.count else { return }
            if marker == 0xe1 || marker == 0xed || marker == 0xfe {
                hash.update(data: data[start..<offset])
                start = end
            }
            offset = end
        }
    }

    func digest(_ url: URL) -> String? {
        guard available, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return digest(orientation: exifOrientation(source))
    }

    func digest(orientation: Int) -> String? {
        guard available, (1...8).contains(orientation) else { return nil }
        if orientation != 1 { hash.update(data: Data([UInt8(orientation)])) }
        return Data(hash.finalize()).base64EncodedString()
    }
}
