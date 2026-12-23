#if LUMA2
import Foundation

extension PhotoSearch {
    var usesMetadata: Bool {
        (include + exclude).contains {
            switch $0 {
            case .camera, .lens, .focalLength, .equivalent, .day: return true
            default: return false
            }
        }
    }
}

extension Shot {
    // Browsing can precede identity verification. Read only the metadata,
    // off the main thread, without manufacturing any transfer evidence.
    var searchCapture: Capture? {
        if let evidence { return evidence.capture }
        guard let browseVersion, let photoName else { return nil }
        return autoreleasepool {
            guard browseVersion.matches(self) else { return nil }
            var value = Capture.read(file(path(photoName)))
            if let stamp = browseVersion.jpeg?.stamp, let jpg, let extra = Capture.read(file(path(jpg))) {
                value = (value ?? Capture()).supplement(extra, stamp: stamp)
            }
            return browseVersion.matches(self) ? value : nil
        }
    }
}

extension Capture {
    // A date-only upper bound includes the entire day. Minutes work the same way.
    static func dateLimit(_ value: String, upper: Bool) -> String? {
        let parts = value.split(separator: " ")
        guard let first = parts.first, let day = canonicalDate(String(first)) else { return nil }
        if parts.count == 1 { return day }
        guard parts.count == 2 else { return nil }
        let fields = parts[1].split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(fields.count), fields.allSatisfy({ $0.count == 2 && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              fields[0] < "24", fields[1] < "60", fields.count == 2 || fields[2] < "60" else { return nil }
        return day + " " + parts[1] + (fields.count == 3 ? "" : upper ? ":59" : ":00")
    }

    var localTime: String? {
        guard let day else { return nil }
        guard let captured, captured.count >= 19 else { return day }
        return day + " " + captured.dropFirst(11).prefix(8)
    }

    func inRange(_ start: String?, _ end: String?) -> Bool? {
        guard let day else { return nil }
        if let start, start.count > 10 && start.hasPrefix(day) {
            guard let localTime, localTime != day else { return nil }
            if localTime < start { return false }
        } else if let start, day < start { return false }
        if let end, end.count > 10 && end.hasPrefix(day) {
            guard let localTime, localTime != day else { return nil }
            if localTime > end { return false }
        } else if let end, day > end { return false }
        return true
    }
}
#endif
