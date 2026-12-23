#if LUMA2
import Foundation

enum PeopleSource: String { case local = "本机", nas = "NAS" }

extension PeopleGroup {
    var title: String {
        if !name.isEmpty { return name }
        if cover.shot == nil, let number { return "人物 \(number)" }
        return "未命名"
    }
}

struct PeopleSelection {
    var groups = [PeopleGroup]()
    var mode = PeopleMode.all
}

// A face filter is a transient frame-level restriction. It never becomes a
// model label, shared album rule or part of a persisted search.
struct PeopleFilter {
    let source: PeopleSource
    let version: String
    let selection: PeopleSelection
    let matches: PeopleMatches?

    var title: String {
        guard matches != nil else { return "人物筛选已失效" }
        let names = selection.groups.prefix(2).map(\.title)
        let extra = selection.groups.count > 2 ? " 等 \(selection.groups.count) 人" : ""
        return names.joined(separator: selection.mode == .all ? " + " : " / ") + extra
    }

    var detail: String {
        guard let matches else { return "请重新选择人物或清除筛选" }
        let absent = matches.total - matches.represented
        return absent > 0 ? "\(absent) 张未载入" : ""
    }
}

extension Browser {
    func applyPeople(_ filter: PeopleFilter?, search: PhotoSearch, semantic: SemanticQuery? = nil, grouped: Bool = false) {
        peopleFilter = filter
        applySearch(search, semantic: semantic, grouped: grouped, preservingPeople: true)
    }

    func invalidatePeople() {
        guard let previous = peopleFilter, previous.matches != nil else { return }
        peopleFilter = PeopleFilter(source: previous.source, version: "", selection: PeopleSelection(), matches: nil)
        rebuild()
    }

    func peopleAccessChanged(except inventory: StopFlag? = nil) {
        peopleCache?.clear()
        let active = workspace?.tool as? PeopleSession
        if let active, inventory == nil || active.inventory !== inventory { active.invalidate() }
        if let draft = searchSession?.people, draft !== active, inventory == nil || draft.inventory !== inventory {
            draft.invalidate()
        }
        invalidatePeople()
    }

    func localFacesChanged() {
        peopleCache?.clear()
        if let draft = searchSession?.people, draft.source == .local { draft.invalidate() }
        if peopleFilter?.source == .local { invalidatePeople() }
    }

    func showFaceManagement() {
        let session = PeopleSession(self, managing: true)
        openWorkspace("全部人脸管理", tool: session, PeopleManager(session: session))
        session.start()
    }

    func showPeopleDirectory() {
        let draft = inspectorMode == .search ? searchSession?.people : nil
        let session = draft ?? PeopleSession(self)
        openWorkspace("人物", tool: session, PeopleManager(session: session))
        session.start()
    }

    func showPeopleMatches(_ matches: PeopleFilter) {
        closeWorkspace(forSelection: true)
        openInspector(nil)
        if !singlePhoto {
            stopSourceNavigation()
            if !unified || onMac { cancelWarm(); history.removeAll() }
            unified = true
            onMac = false
            day = nil
            locationFilter = .all
            filter = .all
            pipe.source = root
        }
        applyPeople(matches, search: PhotoSearch())
    }
}
#endif
