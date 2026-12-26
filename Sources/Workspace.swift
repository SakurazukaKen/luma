import SwiftUI

protocol WorkspaceTool: AnyObject {
    func handle(_ event: NSEvent) -> Bool
    func stop()
}

extension WorkspaceTool {
    func handle(_ event: NSEvent) -> Bool { false }
    func stop() {}
}

// Tools requiring two or more columns share the existing content view.
// Leave the filmstrip, zoom, search and inspector mounted for the return.
struct Workspace {
    let title: String
    let content: NSView
    let editsPeople: Bool
    let tool: WorkspaceTool?
}

extension Browser {
    var workspaceFrame: R {
        R(x: 0, y: 54, width: bounds.width, height: max(0, bounds.height - 54))
    }

    func openWorkspace<Content: View>(_ title: String, editsPeople: Bool = false, tool: WorkspaceTool? = nil, _ content: Content) {
        #if LUMA2
        closeNASDispatch()
        #endif
        stopSlide()
        #if LUMA2
        if !(tool is TaskWorkspace) { cancelPhotoPose() }
        #else
        cancelPhotoPose()
        #endif
        window?.makeFirstResponder(self)
        workspace?.tool?.stop()
        workspace?.content.removeFromSuperview()
        #if LUMA2
        searchPanel?.isHidden = true
        #endif
        searchField.isHidden = true
        inspectorView?.isHidden = true
        let host = NSHostingView(rootView: content
            .tint(Color(nsColor: accent))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: panelColor)))
        host.sizingOptions = []
        host.frame = workspaceFrame
        workspace = Workspace(title: title, content: host, editsPeople: editsPeople, tool: tool)
        addSubview(host)
        needsDisplay = true
    }

    func closeWorkspace(forSelection: Bool = false) {
        guard let page = workspace else { return }
        window?.makeFirstResponder(self)
        workspace = nil
        page.tool?.stop()
        page.content.removeFromSuperview()
        #if LUMA2
        searchPanel?.isHidden = setPicker != nil
        #endif
        searchField.isHidden = setPicker != nil
        inspectorView?.isHidden = setPicker != nil || inspectorMode == .tasks
        needsLayout = true
        needsDisplay = true
        if !forSelection && page.editsPeople {
            if inspectorMode == .people { refreshPeople(selected: peopleEditor?.prior?.id) }
            peopleChanged()
        }
    }

    func drawWorkspaceHeader(_ page: Workspace) {
        box(R(x: 0, y: 0, width: bounds.width, height: 54), bar)
        let sets = page.tool as? PhotoSetSession
        let organizing = sets?.organizer != nil
        button(R(x: 85, y: 11, width: 116, height: 32), "chevron.left", organizing ? "返回套图列表" : "返回选片") { [unowned self] in
            if organizing { sets?.backToWall() }
            else { closeWorkspace() }
        }
        label(page.title, R(x: 204, y: 0, width: bounds.width - 408, height: 54), 15, ink, .semibold, .center)
        label("Esc  返回", R(x: bounds.width - 150, y: 0, width: 126, height: 54), 12, dim, .medium, .right)
        box(R(x: 0, y: 53, width: bounds.width, height: 1), line)
    }
}

// Never let a slow original at the top of the wall hold up cached tiles
// further down. Skip queued work when SwiftUI recycles the card.
private enum WorkspaceTileReader {
    private static func queue(_ count: Int) -> OperationQueue {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = count
        queue.qualityOfService = .userInitiated
        return queue
    }
    private static let cached = queue(4)
    private static let originals = queue(2)

    private static func read(on queue: OperationQueue, _ work: @escaping () -> CGImage?) async -> CGImage? {
        let cancellation = Progress(totalUnitCount: 1)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.addOperation {
                    continuation.resume(returning: cancellation.isCancelled ? nil : autoreleasepool(invoking: work))
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    static func thumbnail(_ shot: Shot, stamp: String) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        if let tile = await read(on: cached, {
            for quality in [Quality.tile, .view] {
                let url = Request(shot: shot, quality: quality).cacheURL(stamp)
                if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                   let thumbnail = decode(source, 480) { return thumbnail }
            }
            return nil
        }) { return tile }
        // A transient cell should never open a remote original.
        do { try await Task.sleep(nanoseconds: 90_000_000) } catch { return nil }
        return await read(on: originals) { render(Request(shot: shot, quality: .tile)) }
    }
}

struct WorkspaceThumbnail: View {
    let pipeline: Pipeline
    let shot: Shot
    var fill = false
    var onFailure: ((Shot) -> Void)?
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Color(nsColor: bg)
            if let image, fill {
                GeometryReader { geometry in
                    let size = geometry.size
                    let scale = max(size.width / image.size.width, size.height / image.size.height)
                    let width = image.size.width * scale, height = image.size.height * scale
                    Image(nsImage: image).resizable().frame(width: width, height: height)
                        .offset(x: (size.width - width) * 0.5, y: (size.height - height) * 0.34)
                }
            } else if let image { Image(nsImage: image).resizable().scaledToFit() }
            else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }.clipShape(RoundedRectangle(cornerRadius: fill ? 0 : 5)).task(id: shot.cacheID) {
            image = pipeline.get(shot, .tile) ?? pipeline.get(shot, .view)
            if image == nil, let tile = await WorkspaceTileReader.thumbnail(shot, stamp: pipeline.epoch), !Task.isCancelled {
                #if LUMA2
                image = pipeline.storeTile(tile, for: shot)
                #else
                image = NSImage(cgImage: tile, size: .zero)
                #endif
            }
            if image == nil && !Task.isCancelled { onFailure?(shot) }
        }
    }
}
