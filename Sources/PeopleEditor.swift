import AppKit
import Combine

// Drafts are local to this Browser. A crop and a manually detached copy
// each have their own annotation frame. Only an explicit save edits Ratings.
final class PeopleDrafts {
    struct Key: Hashable {
        let frame: String
        let person: UUID?
    }
    struct Entry {
        let prior: PeopleEdit?
        let draft: Occurrence
        let colors: SubjectColorDraft
        let profile: ModelProfile
        let profileBase: PeopleEdit?
        let pendingPose: String?
    }
    var edits = [Key: Entry]()
    var recent = [String: Key]()
}

final class PeopleEditor: ObservableObject {
    private weak var browser: Browser?
    let shot: Shot
    let frame: String
    let catalog: [CosEntry]
    private let drafts: PeopleDrafts
    private let db: Ratings
    @Published private(set) var scene: SceneMarks
    @Published var draft: Occurrence
    @Published var colors = SubjectColorDraft()
    @Published var pendingPose: String?
    @Published var profile = ModelProfile()
    @Published var people: [PeopleEdit]
    @Published var profiles: [PeopleEdit]
    @Published var prior: PeopleEdit?
    @Published var message = ""
    private var profileBase: PeopleEdit?
    @Published private(set) var verifiedImage: NSImage?
    @Published private(set) var unavailable = false
    private var dragging: (origin: NSPoint, bounds: R, original: [Double])?
    var hovering: UUID? { didSet { browser?.needsDisplay = true } }
    var changedBox: Bool { !draft.box.isEmpty && draft.box != prior?.person?.box }

    // A pipeline preview may be embedded in the RAW or be an offline
    // thumbnail. Human regions must use the verified oriented rendition.
    func verifyPreview() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
            guard let self, self.active else { return }
            let shot = self.shot
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let image = shot.personPreview()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active else { return }
                    self.verifiedImage = image.map { NSImage(cgImage: $0, size: .zero) }
                    self.unavailable = image == nil
                    self.browser?.needsDisplay = true
                }
            }
        }
    }

    func draw(in area: R) -> Bool {
        guard active, let image = verifiedImage else { return false }
        picture(image, area)
        let r = pictureFrame(image, area)
        let values = hovering.flatMap { id in people.first { $0.id == id }?.person?.box }
            ?? (changedBox ? draft.box : [])
        if let normalized = NormalizedBox(values) {
            let region = normalized.pixels(width: Int(r.width), height: Int(r.height))
                .offsetBy(dx: r.minX, dy: r.minY)
            border(region, bg.withAlphaComponent(0.75), 4, 4)
            border(region.insetBy(dx: 1, dy: 1), hovering == nil ? gold : accent, 3, 2)
        }
        return true
    }

    func beginBox(at point: NSPoint, in area: R) {
        guard active, let image = verifiedImage else { return }
        let rect = pictureFrame(image, area)
        guard rect.contains(point), !rect.isEmpty else { return }
        hovering = nil
        dragging = (point, rect, draft.box)
    }

    func dragBox(to point: NSPoint) {
        guard active, let (start, rect, _) = dragging else { return }
        guard abs(point.x - start.x) > 3, abs(point.y - start.y) > 3 else { return }
        guard prior == nil || !colors.hasChanges(from: prior), pendingPose == nil else {
            message = "请先保存或还原颜色与姿势，再重新框选。"
            dragging = nil
            return
        }
        let x = min(rect.maxX, max(rect.minX, point.x))
        let y = min(rect.maxY, max(rect.minY, point.y))
        draft.box = [(min(start.x, x) - rect.minX) / rect.width, (min(start.y, y) - rect.minY) / rect.height,
                     (max(start.x, x) - rect.minX) / rect.width, (max(start.y, y) - rect.minY) / rect.height]
        browser?.needsDisplay = true
    }

    func endBox(cancel: Bool = false) {
        if cancel, let dragging { draft.box = dragging.original }
        dragging = nil
    }

    var key: PeopleDrafts.Key { .init(frame: frame, person: prior?.id) }
    var model: PeopleEdit? { profiles.first { $0.id.uuidString == draft.model } }
    var canEditColors: Bool {
        draft.role.isSubject && (prior == nil || (prior?.person?.role.isSubject == true && prior?.person?.box == draft.box))
    }
    var hasProfileChanges: Bool { profile != (profileBase?.profile ?? ModelProfile()) }
    var hasPersonChanges: Bool {
        colors.hasChanges(from: prior) || draft != (prior?.person ?? Occurrence(frame: frame, box: [], role: .primary))
    }
    var hasChanges: Bool { hasPersonChanges || hasProfileChanges || pendingPose != nil }
    var active: Bool {
        browser?.peopleEditor === self && browser?.current?.cacheID == shot.cacheID && db.annotationFrame(shot) == frame
    }

    init(_ browser: Browser, shot: Shot, selected: UUID?, initialBox: [Double]) throws {
        db = browser.db
        guard let frame = db.annotationFrame(shot) else { throw fault("请先核验当前照片与配对文件") }
        self.browser = browser
        self.frame = frame
        self.shot = shot
        drafts = browser.peopleDrafts
        scene = SceneMarks(browser.db, on: shot)
        draft = Occurrence(frame: frame, box: [], role: .primary)
        catalog = try db.cosLibrary.entries()
        profiles = try db.profiles()
        people = try Self.sorted(db.people(on: shot))
        if let selected {
            guard let row = people.first(where: { $0.id == selected }) else { throw fault("所选人物已变化，请刷新") }
            load(row)
        } else if !initialBox.isEmpty {
            load(nil)
            if draft.box.isEmpty { draft.box = initialBox }
            else if draft.box != initialBox { message = "已保留未保存的人物框，保存或还原后可重新框选。" }
        } else if let recent = drafts.recent[frame], drafts.edits[recent] != nil {
            load(drafts.edits[recent]?.prior)
        } else {
            load(people.first { $0.person?.role == .primary } ?? people.first)
        }
    }

    private static func sorted(_ rows: [PeopleEdit]) -> [PeopleEdit] {
        rows.sorted { ($0.person?.box.first ?? 0) < ($1.person?.box.first ?? 0) }
    }

    func stash() {
        if hasChanges {
            drafts.edits[key] = .init(prior: prior, draft: draft, colors: colors, profile: profile,
                                      profileBase: profileBase, pendingPose: pendingPose)
            drafts.recent[frame] = key
        } else {
            drafts.edits[key] = nil
            if drafts.recent[frame] == key { drafts.recent[frame] = nil }
        }
    }

    private func load(_ row: PeopleEdit?) {
        endBox(cancel: true)
        prior = row
        let saved = drafts.edits[key]
        prior = saved?.prior ?? row
        draft = saved?.draft ?? row?.person ?? Occurrence(frame: frame, box: [], role: .primary)
        colors = saved?.colors ?? SubjectColorDraft(row?.person?.colors)
        pendingPose = saved?.pendingPose
        profileBase = saved?.profileBase ?? model
        profile = saved?.profile ?? model?.profile ?? ModelProfile()
        message = saved == nil ? "" : "已恢复此人的未保存修改"
        if let prior, !people.contains(prior) { message = "人物版本已变化。请核对草稿，还原后加载最新记录。" }
        browser?.needsDisplay = true
    }

    func choose(_ row: PeopleEdit?) {
        guard active else { return }
        stash()
        load(row)
    }

    func revert() {
        guard active else { return }
        do {
            people = try Self.sorted(db.people(on: shot))
            profiles = try db.profiles()
            drafts.edits[key] = nil
            if drafts.recent[frame] == key { drafts.recent[frame] = nil }
            load(people.first { $0.id == prior?.id })
        } catch { message = error.localizedDescription }
    }

    func swatches(_ field: WritableKeyPath<SubjectColorDraft, String>) -> [String] {
        colors[keyPath: field].components(separatedBy: CharacterSet(charactersIn: "、,，"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    func toggleSwatch(_ color: String?, for field: WritableKeyPath<SubjectColorDraft, String>) {
        guard active && canEditColors else { return }
        guard let color else { colors[keyPath: field] = ""; return }
        var names = swatches(field)
        if let index = names.firstIndex(where: { ManualColors.key($0) == color }) {
            names.remove(at: index)
        } else {
            guard names.count < 8 else { message = "每项最多选八种颜色。"; return }
            names.append(color)
        }
        colors[keyPath: field] = names.joined(separator: "、")
    }

    func changeModel(_ id: String) {
        guard !hasProfileChanges else { message = "请先保存档案或还原修改"; return }
        draft.model = id
        profileBase = model
        profile = model?.profile ?? ModelProfile()
        if model == nil { draft.representative = false }
    }

    func refreshScene() {
        guard active else { return }
        let latest = SceneMarks(db, on: shot)
        if latest.fields != scene.fields || latest.conflicts != scene.conflicts { scene = latest }
    }

    func editScene(_ edit: SceneEdit) throws {
        guard active, let browser else { throw fault("照片已变化，请重新核对") }
        try browser.editScene(edit, on: shot)
        refreshScene()
        browser.window?.makeFirstResponder(browser)
    }

    func saveModel() {
        do {
            guard active, model == profileBase else { throw fault("档案已变化，请核对后重新打开") }
            let saved = try db.saveProfile(profile, replacing: profileBase)
            profiles = try db.profiles()
            draft.model = saved.id.uuidString
            profileBase = saved
            profile = saved.profile ?? ModelProfile()
            message = "档案已保存。请保存此人以绑定档案。"
            browser?.peopleChanged()
        } catch { message = error.localizedDescription }
    }

    // A new subject and its first color decision are a single user action.
    // Sync requires the decision to reference an already recorded box.
    private func persist(_ person: Occurrence) throws -> PeopleEdit {
        guard prior == nil, canEditColors, colors.hasChanges(from: nil) else {
            return try db.savePerson(person, on: shot, replacing: prior)
        }
        var saved: PeopleEdit?
        try db.peopleTransaction {
            let binding = try db.savePerson(person, on: shot)
            var colored = person
            colored.colors = try colors.decision(for: binding)
            saved = colored.colors == nil ? binding : try db.savePerson(colored, on: shot, replacing: binding)
        }
        guard let saved else { throw fault("未能保存此人，请重试") }
        return saved
    }

    func savePerson() throws {
        guard active else { throw fault("照片已变化，请重新核对") }
        var person = draft
        if person.cos == nil { person.cos = CosSelection() }
        if let prior, canEditColors { person.colors = try colors.decision(for: prior) }
        let saved = try persist(person)
        drafts.edits[key] = nil
        if drafts.recent[frame] == key { drafts.recent[frame] = nil }
        prior = saved
        draft = saved.person!
        colors = SubjectColorDraft(saved.person?.colors)
        people = try Self.sorted(db.people(on: shot))
        message = "人物已保存到本机，匹配共享画面后同步。"
        browser?.peopleChanged()
        browser?.window?.makeFirstResponder(browser)
    }

    func savedPose(_ edit: PeopleEdit) {
        guard active, prior?.id == edit.id else { return }
        prior = edit
        draft.pose = edit.person?.pose
        people = people.map { $0.id == edit.id ? edit : $0 }
        message = "姿势已保存，将随共享图库同步。"
        browser?.peopleChanged()
    }
}

extension Browser {
    func peopleChanged() {
        needsDisplay = true
        if photoSearch.usesPeople { rebuild(current?.id, at: index) }
    }
}
