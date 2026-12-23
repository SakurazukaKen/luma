#if LUMA2
import CoreGraphics
import Foundation

// Geometry is supplied by the same layout that draws the controls. No
// hit-testing, view traversal, key text or pointer history on the hot path.
struct MacWorkerInput {
    var gallery: Bool
    let taskButton, taskTab: CGRect
    var tasks: CGRect

    func pointer(at point: CGPoint) -> Bool {
        gallery && !taskButton.contains(point) && !taskTab.contains(point) && !tasks.contains(point)
    }

    func key(_ code: UInt16, command: Bool = false, taskControl: Bool = false) -> Bool {
        guard gallery, !taskControl else { return false }
        // Command shortcuts go through Main.act, except the source shortcuts
        // intercepted by Browser.performKeyEquivalent.
        if command { return code == 18 || code == 19 }
        if !tasks.isEmpty && code == 53 { return false }
        return true
    }
}

// Opt-in is bound to this GUI worker pairing, never to a replacement,
// the library device or the independent command-line worker.
struct MacWorkerRegistration {
    let store: PreferenceStore
    private let identity = "idleWorkerPairing"
    private let pauseKey = "idleWorkerPaused"

    var paused: Bool { store.bool(forKey: pauseKey) }
    var pairing: String? { store.string(forKey: identity) }

    func enabled(for id: String) -> Bool { pairing == id && !paused }

    func enable(_ id: String) {
        store.set(id, forKey: identity)
        store.set(false, forKey: pauseKey)
    }

    func pause() { store.set(true, forKey: pauseKey) }

    func forget() {
        store.removeObject(forKey: identity)
        store.removeObject(forKey: pauseKey)
    }
}

// The event monitor only touches this tiny, memory-only gate. Never hold its
// lock while calling a socket, disk, Process, AppKit or a model.
final class MacWorkerActivity {
    private let lock = NSLock()
    private let now: () -> TimeInterval
    private var manual = true, battery = false
    private var idleAt = 0.0
    private var generation: UInt64 = 0
    private var interrupted = "manual"

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    var ticket: UInt64 { lock.withLock { generation } }

    private func invalidate(_ reason: String) {
        generation &+= 1
        interrupted = reason
    }

    func resume() {
        lock.withLock {
            manual = false
            idleAt = now() + 15
        }
    }

    func pause() {
        lock.withLock {
            manual = true
            invalidate("manual")
        }
    }

    func editing() {
        lock.withLock {
            guard !manual else { return }
            idleAt = now() + 15
            invalidate("editing")
        }
    }

    func onBattery(_ value: Bool) {
        lock.withLock {
            if value && !battery { invalidate("battery") }
            battery = value
        }
    }

    func pressure(since ticket: UInt64? = nil) -> String {
        lock.withLock {
            if manual { return "manual" }
            if battery { return "battery" }
            if let ticket, ticket != generation { return interrupted }
            return now() < idleAt ? "editing" : ""
        }
    }
}
#endif
