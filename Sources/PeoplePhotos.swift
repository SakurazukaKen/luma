#if LUMA2
import SwiftUI

struct PeoplePhotos: NSViewRepresentable {
    @ObservedObject var session: PeopleSession
    let parent: Browser

    func makeNSView(context: Context) -> Browser {
        let view = Browser(people: session, parent: parent)
        DispatchQueue.main.async { [weak view] in
            guard let view, view.faceSession?.detail != nil else { return }
            view.window?.makeFirstResponder(view)
        }
        return view
    }

    func updateNSView(_ view: Browser, context: Context) {
        view.online = parent.online
        if view.displayedRevision != session.photoRevision {
            let old = view.current?.cacheID
            view.displayedRevision = session.photoRevision
            view.displayedFaces = session.photos
            view.list = view.displayedFaces.compactMap(\.shot)
            view.index = view.displayedFaces.firstIndex { $0.id == session.focusedFace } ?? 0
            // Appending a page must not recenter the grid or the filmstrip.
            if old != view.current?.cacheID {
                view.stopSlide()
                view.zoom = false
                view.offset = .zero
                if !view.grid { view.reveal() }
            }
        }
        view.needsDisplay = true
    }

    static func dismantleNSView(_ view: Browser, coordinator: ()) {
        view.stopSlide()
        if let parent = view.faceSession?.browser, parent.memberViewer === view {
            parent.memberViewer = nil
            if view.window?.firstResponder === view { parent.window?.makeFirstResponder(parent) }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Browser, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

extension PeopleFace {
    func outline(in image: R) -> R? {
        guard let box = NormalizedBox(box) else { return nil }
        return box.rect.applying(CGAffineTransform(a: image.width, b: 0, c: 0, d: image.height,
                                                   tx: image.minX, ty: image.minY))
    }
}

extension Browser {
    func requestMoreMembers(visible: [Int]) {
        guard let session = faceSession, !requestingMembers, session.mergeDraft == nil,
              session.detail != nil, !session.paging, !session.busy, session.issue.isEmpty,
              !session.members.isEmpty, session.members.count < session.memberTotal else { return }
        let end = max(visible.last ?? -1, grid ? -1 : index)
        guard list.count - end <= max(8, columns * 2) else { return }
        requestingMembers = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            requestingMembers = false
            guard session.browser?.memberViewer === self, session.detail != nil, session.mergeDraft == nil,
                  session.photoRevision == displayedRevision, !session.busy, !session.paging else { return }
            session.nextPage()
        }
    }

    func memberMenu(at point: NSPoint) -> NSMenu? {
        guard let session = faceSession, !session.busy, session.photoRevision == displayedRevision else { return nil }
        let position: Int
        if !grid && media.contains(point) {
            position = index
        } else {
            guard let i = list.indices.first(where: { thumbnailFrame($0).contains(point) }) else { return nil }
            position = i
        }
        guard displayedFaces.indices.contains(position) else { return nil }
        select(position)
        let face = displayedFaces[position]
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector) {
            let option = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            option.target = self
            option.representedObject = face.id
        }
        if face.id != session.detail?.cover.id { item("设为封面", #selector(memberCover)) }
        item("在原图中标注此人", #selector(memberAnnotation))
        if session.managing { item("忽略这张人脸", #selector(memberIgnore)) }
        return menu
    }

    private func menuFace(_ item: NSMenuItem) -> PeopleFace? {
        guard let session = faceSession, !session.busy, session.photoRevision == displayedRevision,
              let id = item.representedObject as? String else { return nil }
        return session.photos.first { $0.id == id }
    }

    @objc private func memberCover(_ item: NSMenuItem) {
        if let face = menuFace(item) { faceSession?.cover(face) }
    }
    @objc private func memberAnnotation(_ item: NSMenuItem) {
        if let face = menuFace(item) { faceSession?.annotate(face) }
    }
    @objc private func memberIgnore(_ item: NSMenuItem) {
        if let face = menuFace(item) { faceSession?.ignore(face) }
    }
}
#endif
