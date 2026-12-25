#if LUMA2
import Foundation

// A browsing position belongs to a photo, independently of which copy is
// currently readable. Only the active folder/day keeps positions in memory.
struct BrowseOrder {
    struct Context: Equatable {
        let root, folder: String
        let day, source: String?
        let page: Int?
        let unified, onMac: Bool

        init(_ browser: Browser) {
            root = browser.root
            folder = browser.folderPath
            day = browser.day
            source = browser.currentSource?.folder.relative
            page = browser.currentSource?.page
            unified = browser.unified
            onMac = browser.onMac
        }
    }

    let context: Context
    private var positions = [String: Int]()

    init(context: Context) { self.context = context }

    // Never call searchCapture here: that may open an original. The NAS
    // index and the local evidence cache use the same camera-local fields.
    private struct Key {
        let day: String?
        let time: String?
        let name: String
        let path: String
        let shared: Bool

        init(_ shot: Shot, _ capture: Capture?) {
            day = capture?.day
            let value = capture?.localTime
            time = value == day ? nil : value
            name = shot.stem.lowercased()
            path = shot.id
            shared = shot.sharedRevision != nil
        }

        static func precedes(_ a: Self, _ b: Self) -> Bool {
            if a.day != b.day { return (a.day ?? "") > (b.day ?? "") }
            if a.time != b.time { return (a.time ?? "~") < (b.time ?? "~") }
            if a.time != nil {
                let order = a.name.compare(b.name, options: .numeric)
                if order != .orderedSame { return order == .orderedAscending }
            }
            if a.shared != b.shared { return a.shared }
            // Web uses descending location. Keep the original listing order
            // in a physical folder when neither file has an indexed time.
            return (a.shared || a.day != nil) && b.path.utf8.lexicographicallyPrecedes(a.path.utf8)
        }
    }

    // A name hint can position a preview but never authorize a rating or
    // transfer. Version verification still happens in SourceOrder.checked.
    static func preview(_ names: [Shot], cached: [String: PhotoEvidence]) -> [Shot] {
        guard names.contains(where: { cached[$0.id]?.capture?.day != nil }) else { return names }
        let keys = names.map { Key($0, cached[$0.id]?.capture) }
        return names.indices.sorted { Key.precedes(keys[$0], keys[$1]) }.map { names[$0] }
    }

    mutating func reservePreview(_ photos: [Shot], corrections: PhotoCorrections) {
        guard positions.isEmpty else { return }
        for shot in photos {
            let id = corrections.identity(shot)
            if positions[id] == nil { positions[id] = positions.count }
        }
    }

    mutating func arrange(_ matches: [Int], in source: [Shot], scope: SearchScope, flag: StopFlag) -> [Int] {
        func key(_ shot: Shot) -> String {
            scope.unified ? scope.ratings.corrections.identity(shot) : shot.id
        }
        // Reserve filtered-out identities too. Pick the same max(location)
        // NAS anchor as Web, independently of the copy selected for display.
        var pending = [(id: String, key: Key)]()
        var slots = [String: Int]()
        for (index, shot) in source.enumerated() {
            if index % 128 == 0 && flag.value { return [] }
            let id = key(shot)
            if positions[id] != nil { continue }
            if let previous = shot.browseVersion.flatMap({ positions.removeValue(forKey: $0.key) })
                ?? positions.removeValue(forKey: shot.id) {
                positions[id] = previous
                continue
            }
            if let slot = slots[id] {
                let other = pending[slot].key
                if shot.sharedRevision != nil && (!other.shared || other.path.utf8.lexicographicallyPrecedes(shot.id.utf8)) {
                    pending[slot].key = Key(shot, shot.capture)
                }
            } else {
                slots[id] = pending.count
                pending.append((id, Key(shot, shot.capture)))
            }
        }
        pending.sort { Key.precedes($0.key, $1.key) }
        for item in pending where positions[item.id] == nil { positions[item.id] = positions.count }

        var ordered = [Int?](repeating: nil, count: positions.count)
        for index in matches {
            guard let position = positions[key(source[index])], ordered[position] == nil else { return matches }
            ordered[position] = index
        }
        return ordered.compactMap { $0 }
    }
}
#endif
