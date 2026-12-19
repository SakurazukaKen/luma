import AppKit
import QuartzCore

// One deliberate trackpad stroke moves one photo. Inertial events never start another stroke.
struct Stroke {
    var x: CGFloat = 0, y: CGFloat = 0
    var vertical: Bool?
    var last: TimeInterval = 0
    var speed: CGFloat = 0
    var distance: CGFloat { vertical == true ? y : x }
    var step: Int { distance < 0 ? 1 : -1 }
    mutating func move(_ dx: CGFloat, _ dy: CGFloat, _ time: TimeInterval) {
        x += dx
        y += dy
        if vertical == nil && max(abs(x), abs(y)) >= 6 { vertical = abs(y) > abs(x) }
        if last > 0 && time > last {
            let v = (vertical == true ? dy : dx) / CGFloat(max(0.004, time - last))
            speed = 0.65 * v + 0.35 * speed
        }
        last = time
    }
    func commit(at time: TimeInterval) -> Bool {
        guard vertical != nil else { return false }
        return abs(distance) >= 52
            || (abs(distance) >= 18 && time - last < 0.09 && abs(speed) > 470 && speed * distance > 0)
    }
}

// Two preview textures move together on the compositor. No decoding or full-window redraw per animation frame.
final class Slide {
    let mask = CALayer(), track = CALayer()
    let outgoing = CALayer(), incoming = CALayer()
    let step: Int, vertical: Bool
    let from: String, to: String?
    let travel: CGFloat
    init(host: CALayer, area: R, step: Int, vertical: Bool, from: Shot, to: Shot?, image: NSImage, next: NSImage?)
    {
        self.step = step
        self.vertical = vertical
        self.from = from.id
        self.to = to?.id
        let frame = R(origin: .zero, size: area.size)
        let inset = frame.insetBy(dx: 14, dy: 12)
        func span(_ im: NSImage) -> CGFloat {
            let scale = min(inset.width / im.size.width, inset.height / im.size.height)
            return scale * (vertical ? im.size.height : im.size.width)
        }
        travel = round((span(image) + span(next ?? image)) / 2 + 30)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = area
        mask.backgroundColor = bg.cgColor
        mask.masksToBounds = true
        mask.isGeometryFlipped = true
        track.frame = frame
        mask.addSublayer(track)
        func add(_ im: NSImage, _ tile: CALayer, at offset: CGFloat) {
            tile.frame = pictureFrame(im, inset).offsetBy(dx: vertical ? 0 : offset, dy: vertical ? offset : 0)
            tile.contentsGravity = .resize
            tile.contents = im.cgImage(forProposedRect: nil, context: nil, hints: nil)
            track.addSublayer(tile)
        }
        add(image, outgoing, at: 0)
        incoming.opacity = 0
        if let next { add(next, incoming, at: CGFloat(step) * travel) }
        host.addSublayer(mask)
        CATransaction.commit()
    }
    func drag(_ distance: CGFloat) {
        let amount = min(travel * 0.92, abs(distance) * (to == nil ? 0.18 : 1))
        let value = -CGFloat(step) * amount
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let t = to == nil ? 0 : amount / travel
        outgoing.opacity = Float(1 - t * t)
        incoming.opacity = Float(t * (2 - t))
        track.setAffineTransform(CGAffineTransform(translationX: vertical ? 0 : value, y: vertical ? value : 0))
        CATransaction.commit()
    }
    func finish(_ advance: Bool, duration: TimeInterval, completion: @escaping () -> Void) {
        let target = advance ? -CGFloat(step) * travel : 0
        let previous = track.affineTransform()
        let anim = CABasicAnimation(keyPath: vertical ? "transform.translation.y" : "transform.translation.x")
        anim.fromValue = vertical ? previous.ty : previous.tx
        anim.toValue = target
        anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.20, 0.68, 0.24, 1)
        anim.duration = duration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.setAffineTransform(CGAffineTransform(translationX: vertical ? 0 : target, y: vertical ? target : 0))
        CATransaction.setCompletionBlock(completion)
        // A portrait can leave the preceding image visible in the side margin even after the move.
        // Resolve both opacities to their final values before handing off to the view.
        for (tile, alpha) in [(outgoing, advance ? Float(0) : 1), (incoming, advance ? Float(1) : 0)] {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = tile.opacity
            fade.toValue = alpha
            fade.duration = duration
            fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.24, 0.48, 0.27, 1)
            tile.opacity = alpha
            tile.add(fade, forKey: "blend")
        }
        track.add(anim, forKey: "slide")
        CATransaction.commit()
    }
    func remove() { mask.removeFromSuperlayer() }
}

extension Browser {
    func stopSlide() {
        slide?.remove()
        slide = nil
        stroke = nil
    }
    func prepareSlide(_ old: Shot, _ next: Shot?, step: Int, vertical: Bool) {
        if slide?.from == old.id && slide?.to == next?.id && slide?.step == step && slide?.vertical == vertical {
            return
        }
        slide?.remove()
        slide = nil
        guard !grid, !zoom, !media.isEmpty, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            let layer, let im = pipe.get(old, .view) ?? pipe.get(old, .tile)
        else { return }
        let incoming = next.flatMap { pipe.get($0, .view) ?? pipe.get($0, .tile) }
        if next != nil && incoming == nil { return }
        slide = Slide(
            host: layer, area: convertToLayer(media), step: step, vertical: vertical, from: old, to: next,
            image: im, next: incoming)
    }
    func settle(_ advance: Bool) {
        stroke = nil
        guard let slide else { return }
        let duration = advance ? 0.21 : 0.16
        slide.finish(advance, duration: duration) { [weak self, weak slide] in
            guard let self, let slide, self.slide === slide else { return }
            self.needsDisplay = true
            self.displayIfNeeded()
            guard self.slide === slide else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak self, weak slide] in
                guard let self, let slide, self.slide === slide else { return }
                self.stopSlide()
            }
            let dissolve = CABasicAnimation(keyPath: "opacity")
            dissolve.fromValue = 1
            dissolve.toValue = 0
            dissolve.duration = 0.085
            dissolve.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            slide.mask.opacity = 0
            slide.mask.add(dissolve, forKey: "handoff")
            CATransaction.commit()
        }
    }
    func animateChange(from old: Shot?, to new: Shot?, step: Int, gesture: Bool) {
        let now = CACurrentMediaTime()
        if !gesture { stopSlide() }
        guard let old, let new, old.id != new.id else {
            stopSlide()
            return
        }
        let rapid = now - lastSwitch < 0.185
        lastSwitch = now
        if rapid && !gesture { return }
        prepareSlide(old, new, step: step, vertical: stroke?.vertical ?? false)
        settle(true)
    }
    func swipeDelta(
        _ dx: CGFloat, _ dy: CGFloat, phase: NSEvent.Phase, momentum: NSEvent.Phase, time: TimeInterval
    ) {
        guard !grid, !zoom, let current else {
            stopSlide()
            return
        }
        if !momentum.isEmpty { return }
        if phase.contains(.mayBegin) { return }
        if phase.contains(.began) {
            stopSlide()
            stroke = Stroke()
        }
        if phase.contains(.cancelled) {
            if stroke != nil { settle(false) }
            return
        }
        let ended = phase.contains(.ended)
        if stroke == nil {
            if ended { return }
            stopSlide()
            stroke = Stroke()
        }
        if dx != 0 || dy != 0 { stroke?.move(dx, dy, time) }
        guard let s = stroke else { return }
        let step = s.step
        let next = list.indices.contains(index + step) ? list[index + step] : nil
        if ended {
            if s.commit(at: time), next != nil { select(index + step, gesture: true) } else { settle(false) }
            return
        }
        if let vertical = s.vertical {
            prepareSlide(current, next, step: step, vertical: vertical)
            slide?.drag(s.distance)
        }
        // Some pointing devices deliver precise deltas without gesture phases.
        if phase.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.085) { [weak self] in
                guard let self, self.stroke?.last == time else { return }
                self.swipeDelta(0, 0, phase: .ended, momentum: [], time: time + 0.085)
            }
        }
    }
}
