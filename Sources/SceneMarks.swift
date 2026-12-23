import AppKit

// These are user-managed tags on the photo identity. Never copy an estimate
// from a particular crop, rotation or subject into one of these fields.
enum SceneEdit {
    case pitch(CameraGeometry.Pitch?)
    case background(String, Bool)
    case clearBackgrounds
}

struct SceneMarks {
    static let pitches: [CameraGeometry.Pitch] = [.down, .level, .up]
    static func pitchTag(_ pitch: CameraGeometry.Pitch) -> String { "机位：" + pitch.rawValue }
    static let backgroundPrefix = "背景："
    let fields, conflicts: Set<String>

    init(_ db: Ratings, on shot: Shot) {
        self.init(RatingSnapshot(db), on: shot)
    }

    init(_ ratings: RatingSnapshot, on shot: Shot) {
        let photo = ratings.corrections.identity(shot)
        var active = Set<String>(), disputed = Set<String>()
        for field in ratings.fields[photo] ?? [] {
            guard let state = ratings.current[RatingChange.key(photo, field)] else { continue }
            if state.conflict != nil { disputed.insert(field) }
            else if state.stars == 1 { active.insert(field) }
        }
        fields = active
        conflicts = disputed
    }

    var selectedPitches: [CameraGeometry.Pitch] {
        Self.pitches.filter { fields.contains("tag:" + Self.pitchTag($0)) }
    }
    var otherFields: Set<String> {
        fields.subtracting(selectedPitches.map { "tag:" + Self.pitchTag($0) })
            .subtracting(backgrounds.map { "tag:" + Self.backgroundPrefix + $0 })
    }
    var pitchConflict: Bool {
        Self.pitches.contains { conflicts.contains("tag:" + Self.pitchTag($0)) }
    }
    var pitch: CameraGeometry.Pitch? {
        guard !pitchConflict else { return nil }
        let selected = selectedPitches
        return selected.count == 1 ? selected.first : nil
    }
    var backgrounds: Set<String> { values(for: Self.backgroundPrefix) }
    var props: Set<String> { values(for: "道具：") }
    var backgroundConflict: Bool {
        conflicts.contains { $0.hasPrefix("tag:" + Self.backgroundPrefix) }
    }

    // Each element has its own edit history. A cleared list means unknown.
    func matchesBackground(_ name: String) -> Bool? {
        guard !conflicts.contains("tag:" + Self.backgroundPrefix + name) else { return nil }
        let known = backgrounds
        return known.isEmpty ? nil : known.contains(name)
    }

    private func values(for prefix: String) -> Set<String> {
        let key = "tag:" + prefix
        return Set(fields.compactMap {
            $0.hasPrefix(key) && $0.count > key.count ? String($0.dropFirst(key.count)) : nil
        })
    }
}

extension Browser {
    func addBackground(to shot: Shot) {
        guard current?.cacheID == shot.cacheID else { return }
        showCollections(background: true)
    }

    func chooseScene(_ edit: SceneEdit, on shot: Shot) {
        do { try editScene(edit, on: shot) }
        catch { toast(error.localizedDescription) }
    }

    func editScene(_ edit: SceneEdit, on shot: Shot) throws {
        guard shot.evidence != nil, current?.cacheID == shot.cacheID else {
            throw fault("照片已变化，请重新核对")
        }
        let marks = SceneMarks(db, on: shot)
        var rows = [BatchRow]()
        switch edit {
        case .pitch(let pitch):
            guard !marks.pitchConflict else { throw fault("请先在「收藏、标签与普通相册」核对机位冲突") }
            let others = SceneMarks.pitches.filter { $0 != pitch }
            rows += try db.batch([shot], mode: .remove, tags: others.map(SceneMarks.pitchTag))
            if let pitch {
                rows += try db.batch([shot], mode: .append, tags: [SceneMarks.pitchTag(pitch)])
            }
        case .background(let input, let present):
            let name = present ? input.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping : input
            let tag = SceneMarks.backgroundPrefix + name
            guard !name.isEmpty, PhotoCollection.valid("tag:" + tag) else { throw fault("背景名称限 1–77 个可见字符") }
            guard !marks.conflicts.contains("tag:" + tag) else { throw fault("请先在「收藏、标签与普通相册」核对背景冲突") }
            rows = try db.batch([shot], mode: present ? .append : .remove, tags: [tag])
        case .clearBackgrounds:
            guard !marks.backgroundConflict else { throw fault("请先在「收藏、标签与普通相册」核对背景冲突") }
            guard !marks.backgrounds.isEmpty else { return }
            rows = try db.batch([shot], mode: .remove, tags: marks.backgrounds.map { SceneMarks.backgroundPrefix + $0 })
        }
        // Changing pitch may touch several independent fields. Commit the
        // differences as one undo step without replacing unrelated tags.
        let changes = rows.filter { !$0.edits.isEmpty }
        guard !changes.isEmpty else { return }
        history.append(contentsOf: try db.applyBatch(changes))
        if photoSearch.collection != nil || photoSearch.usesScene { rebuild(shot.id, at: index) }
        needsDisplay = true
    }

    func sceneOption(_ rect: R, _ text: String, selected: Bool, action: @escaping () -> Void) {
        let inset = rect.insetBy(dx: 2, dy: 2)
        box(inset, selected ? active : rect.contains(hover) ? over : bg, 6)
        if selected { border(inset, accent, 6) }
        label(text, inset, 12, selected ? accent : ink, .medium, .center)
        hit(rect, action)
    }
}
