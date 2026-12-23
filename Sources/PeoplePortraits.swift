#if LUMA2
import AppKit

// Cache only for the current authorized directory. Serializing cache misses
// keeps fast scrolling from issuing a batch of full-size reads over SMB.
actor PeoplePortraits {
    private let access: AnalysisAccess
    private let faces = NSCache<NSString, CGImage>()
    private let frames = NSCache<NSString, CGImage>()

    init(access: AnalysisAccess) {
        self.access = access
        faces.totalCostLimit = 32 * 1024 * 1024
        frames.totalCostLimit = 40 * 1024 * 1024
    }

    func image(_ face: PeopleFace, preview: CGImage?, file: URL?) -> CGImage? {
        guard !Task.isCancelled, let shot = face.shot, shot.frameVersion == face.frame,
              access.allows(shot), let box = NormalizedBox(face.box) else { return nil }
        let key = (face.id + "." + face.frame) as NSString
        if let crop = faces.object(forKey: key) { return crop }
        let source = shot.cacheID as NSString
        let image: CGImage
        if let cached = frames.object(forKey: source) ?? preview {
            image = cached
        } else {
            if let file, let data = try? Data(contentsOf: file),
               let src = CGImageSourceCreateWithData(data as CFData, nil), let cached = decode(src, 2560) {
                image = cached
            } else {
                guard !Task.isCancelled, let input = try? access.verifiedInput(shot),
                      input.fileName == (shot.jpg ?? shot.photoName) else { return nil }
                image = input.image
            }
            frames.setObject(image, forKey: source, cost: image.bytesPerRow * image.height)
        }
        guard !Task.isCancelled else { return nil }
        let rect = box.pixels(width: image.width, height: image.height)
        let side = min(CGFloat(min(image.width, image.height)), max(1, ceil(max(rect.width, rect.height) * 1.52)))
        let x = min(CGFloat(image.width) - side, max(0, floor(rect.midX - side / 2)))
        let y = min(CGFloat(image.height) - side, max(0, floor(rect.midY - side * 0.53)))
        // A subimage retains the entire source. Draw a separate small bitmap.
        let size = 256
        guard let part = image.cropping(to: CGRect(x: x, y: y, width: side, height: side)),
              let bitmap = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.interpolationQuality = .high
        bitmap.draw(part, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let portrait = bitmap.makeImage() else { return nil }
        faces.setObject(portrait, forKey: key, cost: portrait.bytesPerRow * portrait.height)
        return portrait
    }
}
#endif
