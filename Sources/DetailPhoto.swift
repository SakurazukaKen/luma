import AppKit

// A position belongs to one rendition only. No identity, vector or sample
// travels into the comparison window.
struct DetailPhoto {
    struct Person: Equatable {
        let face: CGPoint
        let eyes: CGPoint?

        init(_ detection: FaceDetection) {
            let b = detection.box
            face = CGPoint(x: (b[0] + b[2]) / 2, y: (b[1] + b[3]) / 2)
            let points = detection.eyes
            guard points.count == 2, detection.confidence >= 0.9,
                  points.allSatisfy({ (b[0]...b[2]).contains($0[0]) && (b[1]...b[3]).contains($0[1]) })
            else { eyes = nil; return }
            eyes = CGPoint(x: (points[0][0] + points[1][0]) / 2, y: (points[0][1] + points[1][1]) / 2)
        }
    }
    let image: CGImage
    let people: [Person]
    let stamps: [FileStamp]?

    private static func positions(_ frame: FaceFrame) -> [Person] {
        frame.detections.sorted { $0.box.lexicographicallyPrecedes($1.box) }.map(Person.init)
    }

    func current(_ shot: Shot, directory: URL, access: AnalysisAccess?) -> Bool {
        guard let access, let stamps, (try? access.stamps(shot)) == stamps,
              let index = try? SemanticIndex(directory: directory),
              let frame = try? index.faceFrame(on: shot, access: access)
        else { return false }
        return Self.positions(frame) == people
    }

    static func open(_ shot: Shot, directory: URL, access: AnalysisAccess?) throws -> Self {
        let before = try? access?.stamps(shot)
        var source: String?
        guard let image = render(Request(shot: shot, quality: .detail), opened: { path, _ in source = path })
        else { throw fault("原大不可用，请核对原片") }
        // Ordinary viewing remains available without AI permission. A RAW
        // embedded preview can have a different crop from the original.
        guard let access, let before, let index = try? SemanticIndex(directory: directory),
              let frame = try? index.faceFrame(on: shot, access: access),
              !frame.detections.isEmpty, frame.visual.source != .embedded,
              let input = try? access.verifiedInput(shot),
              input.version == frame.visual, source == shot.path(input.fileName),
              (try? access.stamps(shot)) == before,
              (try? index.policyToken()) == access.token
        else { return Self(image: image, people: [], stamps: nil) }
        return Self(image: image, people: positions(frame), stamps: before)
    }
}

struct DetailComparison {
    enum Target { case face, eyes }

    struct Pane {
        var person: DetailPhoto.Person?
        var center = CGPoint(x: 0.5, y: 0.5)
        var target = Target.face

        mutating func select(_ person: DetailPhoto.Person?) {
            self.person = person
            focus(target)
        }

        mutating func focus(_ target: Target) {
            self.target = target
            guard let person else { return }
            center = target == .eyes ? person.eyes ?? person.face : person.face
        }

        mutating func pan(_ delta: CGSize, in size: CGSize) {
            center.x = max(0, min(1, center.x - delta.width / size.width))
            center.y = max(0, min(1, center.y - delta.height / size.height))
        }
    }

    var reference = Pane(), candidate = Pane()
    var linked = true
    var zoom: CGFloat? // nil fits each image, 1 maps one pixel to one display pixel

    mutating func focus(_ target: Target) {
        reference.focus(target)
        candidate.focus(target)
        zoom = target == .eyes ? 2 : 1
    }

    mutating func changeCandidate() { candidate = Pane(target: candidate.target) }

    mutating func pan(_ delta: CGSize, in size: CGSize, locked: Bool) {
        if linked || locked { reference.pan(delta, in: size) }
        if linked || !locked { candidate.pan(delta, in: size) }
    }
}
