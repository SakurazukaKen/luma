#if LUMA2
import Foundation
import ImageIO
import CoreImage

// The camera stores a second, screen-sized JPEG at the end of some photos.
// Only use an explicitly typed CIPA DC-007 large thumbnail. Other MP files
// can contain another viewpoint, an exposure or a gain map.
enum CameraPreview {
    // The display check also permits ImageIO's transient JPEG-only ctime
    // change. A paired RAW still needs the specific smbfs mtime substitution.
    static func currentAfterDecode(_ shot: Shot, onSMB: (String) -> Bool = BrowseDirectory.smbVolume) -> Bool {
        guard let expected = shot.browseVersion, let live = shot.browsed(nil).browseVersion else { return false }
        if expected == live { return true }
        guard shot.sharedDigests == nil, shot.sharedRevision == nil, shot.jpg != nil,
              expected.primary.stamp == live.primary.stamp,
              expected.jpeg?.stamp == live.jpeg?.stamp,
              !shot.paired || expected.primary.sameSMBRead(as: live.primary) ||
                  expected.verifiedPreview(shot, live: live) else { return false }
        return onSMB(shot.folder)
    }

    static func image(for shot: Shot, maxSide: Int = 2048, snapshot: ((Data) -> Void)? = nil,
                      onSMB: (String) -> Bool = BrowseDirectory.smbVolume) -> CGImage? {
        guard shot.sharedDigests == nil, shot.sharedRevision == nil, let name = shot.jpg, validMember(name, stem: shot.stem),
              let version = shot.browseVersion,
              let member = shot.paired ? version.jpeg : version.primary else { return nil }
        let path = BrowseDirectory.pinnedPath(shot.path(name))
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var smb = false
        func current() -> BrowseVersion.Member? {
            var info = stat()
            guard fstat(fd, &info) == 0, let live = BrowseVersion.Member(info) else { return nil }
            if live == member { return live }
            guard member.sameSMBRead(as: live), smb || onSMB(shot.folder) else { return nil }
            smb = true
            return live
        }
        guard let before = current() else { return nil }
        let result = image(size: Int(member.stamp.size), maxSide: maxSide, snapshot: snapshot) { range in
            var bytes = Data(count: range.count)
            let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(range.lowerBound)) }
            return n == range.count ? bytes : nil
        }
        guard let result, let after = current(), before.sameSMBRead(as: after) else { return nil }
        return result
    }

    static func image(size: Int, maxSide: Int = 2048, snapshot: ((Data) -> Void)? = nil,
                      read: (Range<Int>) -> Data?) -> CGImage? {
        let limit = min(128 * 1024, size / 3)
        guard limit >= 128, let header = read(0..<limit), header.count == limit,
              let index = mpIndex(header), let range = thumbnail(header, index: index, size: size),
              let original = CGImageSourceCreateWithData(header as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(original, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              let bytes = read(range), bytes.count == range.count else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        guard let image = secondary(bytes, maxSide, orientation, original: (width, height)) else { return nil }
        // Store the exact compressed secondary JPEG and the primary's EXIF
        // orientation. A grid visit can later supply the full camera frame.
        snapshot?(Data([UInt8(orientation)]) + bytes)
        return image
    }

    static func cached(_ data: Data, maxSide: Int) -> CGImage? {
        guard (129...1_048_577).contains(data.count), let orientation = data.first else { return nil }
        return secondary(data.dropFirst(), maxSide, Int(orientation))
    }

    private static func secondary(_ bytes: Data, _ maxSide: Int, _ orientation: Int,
                                  original: (Int, Int)? = nil) -> CGImage? {
        guard (1...8).contains(orientation), bytes.starts(with: [0xff, 0xd8]),
              bytes.suffix(2).elementsEqual([0xff, 0xd9]),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let small = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = small[kCGImagePropertyPixelWidth] as? Int,
              let h = small[kCGImagePropertyPixelHeight] as? Int,
              (1024...2048).contains(max(w, h)), min(w, h) >= 600 else { return nil }
        if let (width, height) = original {
            guard w < width, h < height, abs(w * height - h * width) * 100 <= h * width else { return nil }
        }
        guard let picture = decode(source, min(maxSide, max(w, h)), 1),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return oriented(picture, orientation)
    }

    static func oriented(_ picture: CGImage, _ orientation: Int) -> CGImage? {
        guard orientation != 1 else { return picture }
        // The second JPEG may have no EXIF. Apply the primary's transform
        // exactly once, including on systems without a GPU-backed CIContext.
        let transform = CIImage(cgImage: picture).orientationTransform(forExifOrientation: Int32(orientation))
        let bounds = CGRect(x: 0, y: 0, width: picture.width, height: picture.height)
        let target = bounds.applying(transform)
        guard let canvas = CGContext(data: nil, width: Int(target.width), height: Int(target.height),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        canvas.concatenate(transform)
        canvas.draw(picture, in: bounds)
        return canvas.makeImage()
    }

    // Walk actual JPEG segments, never search EXIF, ICC or compressed pixels
    // for the MPF signature. The returned range begins at the MP endian field.
    private static func mpIndex(_ header: Data) -> Range<Int>? {
        guard header.starts(with: [0xff, 0xd8]) else { return nil }
        var i = 2
        while i + 4 <= header.count {
            guard header[i] == 0xff else { return nil }
            let marker = header[i + 1]
            guard marker != 0xda, marker != 0xd9 else { return nil }
            let length = Int(header[i + 2]) << 8 | Int(header[i + 3])
            let end = i + 2 + length
            guard length >= 2, end <= header.count else { return nil }
            if marker == 0xe2, length >= 14, header[(i + 4)..<(i + 8)].elementsEqual("MPF\0".utf8) {
                return (i + 8)..<end
            }
            i = end
        }
        return nil
    }

    private static func thumbnail(_ header: Data, index: Range<Int>, size: Int) -> Range<Int>? {
        let bytes = header.subdata(in: index)
        let le = bytes.starts(with: [73, 73, 42, 0])
        guard le || bytes.starts(with: [77, 77, 0, 42]) else { return nil }
        func word(_ i: Int) -> Int {
            let a = Int(bytes[i]), b = Int(bytes[i + 1])
            return le ? b << 8 | a : a << 8 | b
        }
        func number(_ i: Int) -> Int {
            le ? word(i + 2) << 16 | word(i) : word(i) << 16 | word(i + 2)
        }
        let ifd = number(4)
        guard ifd >= 8, ifd + 2 <= bytes.count else { return nil }
        let end = ifd + 2 + word(ifd) * 12
        guard end + 4 <= bytes.count else { return nil }
        var version = false, twoImages = false, table = 0
        for i in stride(from: ifd + 2, to: end, by: 12) {
            switch word(i) {
            case 0xb000:
                guard !version, word(i + 2) == 7, number(i + 4) == 4,
                      bytes[(i + 8)..<(i + 12)].elementsEqual("0100".utf8) else { return nil }
                version = true
            case 0xb001:
                guard !twoImages, word(i + 2) == 4, number(i + 4) == 1, number(i + 8) == 2 else { return nil }
                twoImages = true
            case 0xb002:
                guard table == 0, word(i + 2) == 7, number(i + 4) == 32 else { return nil }
                table = number(i + 8)
            default: break
            }
        }
        guard version, twoImages, table >= end + 4, table + 32 <= bytes.count,
              [0x20030000, 0xa0030000].contains(number(table)), number(table + 8) == 0,
              [0x010002, 0x40010002].contains(number(table + 16)) else { return nil }
        let primarySize = number(table + 4), length = number(table + 20)
        let start = index.lowerBound + number(table + 24)
        guard primarySize >= index.upperBound, start >= primarySize, start + length <= size,
              (128...1024 * 1024).contains(length), start >= header.count else { return nil }
        return start..<(start + length)
    }
}
#endif
