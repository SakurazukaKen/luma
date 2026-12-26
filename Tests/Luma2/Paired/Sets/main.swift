import AppKit

#if !LUMA_TESTING || !LUMA2
#error("Only run via the isolated Luma 2 build")
#endif

let env = ProcessInfo.processInfo.environment
guard let home = env["HOME"], home == env["CFFIXED_USER_HOME"],
      home.hasPrefix("/private/tmp/luma-paired."), home.hasSuffix("/home"),
      [support, cacheBase, defaultTarget].allSatisfy({ $0.path.hasPrefix(home + "/") || ("/private" + $0.path).hasPrefix(home + "/") }),
      let port = UInt16(CommandLine.arguments[1]), let code = readLine() else { exit(2) }
let originals = dir(home).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("originals")
NSApplication.shared.setActivationPolicy(.prohibited)

final class Peer: MacRatingDevice {
    let device: MacDevice
    var serviceID: String { device.serviceID }
    var pairingID: String { device.pairingID }
    init(_ device: MacDevice) { self.device = device }
    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        // Only explicitly reconnect. A long poll would occupy PGlite's sole session.
        if operation == "ratings.watch" { throw CancellationError() }
        return try device.call(operation, payload)
    }
}

let device = try MacDevice.pair(host: "127.0.0.1", port: port, code: code, name: "Test Mac")
MacDevice.loopbackPairing = device
let peer = Peer(device)
var settings = LibrarySettings()
settings.singlePhoto = false
settings.receiveRated = false
settings.source = originals.path
settings.save()
let db = try Ratings(support.appendingPathComponent("ratings.sqlite"))
let browser = Browser(db)
browser.root = originals.path
browser.unified = true
browser.firstOpen = false
browser.sharedDevice = { device }
browser.ratingPeer = { peer }
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 800),
                      styleMask: [.titled], backing: .buffered, defer: false)
window.contentView = browser
browser.configureMacRatings(.automatic, pairing: peer.pairingID)

func wait(_ ready: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(15)
    while !ready() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    if !ready() { throw fault("等待同步超时 " + browser.sharedRatingMessage) }
}

func reconnect(keepingDay: Bool = false) throws {
    if !keepingDay { browser.closeWorkspace() }
    browser.resumePairedLibrary()
    try wait {
        !browser.checkingProtection && !browser.checkingPeopleInventory && browser.scanning == nil &&
            !browser.searching && browser.sharedCheckpoint?.complete == true
    }
    // Only the generated gallery is mounted. Disconnecting the metadata
    // transport never makes these local test JPEGs unreadable.
    browser.online = true
    if browser.sharedRatingMessage.contains("待重试") { throw fault(browser.sharedRatingMessage) }
}

func openDay() throws -> PhotoSetSession {
    if let session = browser.workspace?.tool as? PhotoSetSession { return session }
    browser.showPhotoSets()
    guard let session = browser.workspace?.tool as? PhotoSetSession else { throw fault("套图未打开") }
    try wait { session.groups != nil || !session.issue.isEmpty }
    guard let day = session.days.first else { throw fault("缺少拍摄日 " + session.issue) }
    session.organize(day)
    try wait { session.organizer != nil }
    browser.ratingWakeup?.cancel()
    return session
}

func editCommand(_ args: [String]) throws -> String? {
    func shot(_ name: String) -> Shot {
        browser.combined.photos.first { $0.stem == name }!
    }
    switch args[0] {
    case "link":
        browser.closeWorkspace()
        try browser.linkEdit(shot(args[1]), to: shot(args[2]))
    case "unlink":
        browser.closeWorkspace()
        try browser.unlinkEdit(shot(args[1]))
    case "inspect":
        let edit = shot(args[1])
        return (browser.editSource(edit)?.stem ?? "-") + " " + String(browser.db.value(edit))
    default: return nil
    }
    browser.ratingWakeup?.cancel()
    return nil
}

while let command = readLine() {
    let args = command.components(separatedBy: " ")
    if let output = try editCommand(args) {
        print("ok " + output)
        fflush(stdout)
        continue
    }
    if args[0] == "seed" {
        try reconnect()
        let model = try db.saveProfile(ModelProfile(cn: "测试"))
        for shot in browser.list {
            let look = shot.stem <= "4" ? "红裙" : shot.stem <= "6" ? "蓝裙" : "绿裙"
            _ = try db.savePerson(.init(frame: db.annotationFrame(shot)!, box: [0,0,1,1], role: .primary,
                                        model: model.id.uuidString, look: look), on: shot)
        }
        try reconnect()
    }
    if args[0] == "sync" { try reconnect() }
    if args[0] == "sync-open" {
        try reconnect(keepingDay: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
    }
    if args[0] == "local" {
        browser.closeWorkspace()
        let shot = assemble([["", "9.jpg"]], root: home)[0].identified(nil)
        try db.index([shot], receipts: [:])
        // A locally indexed frame is eligible before its first NAS upload.
        let features = db.directory.appendingPathComponent(SemanticIndex.namespace + ".sqlite")
        let vector = "0000803f" + String(repeating: "00", count: SemanticEncoder.bytes - 4)
        _ = try SemanticIndex(directory: db.directory)
        try db.peopleSQL("ATTACH DATABASE ? AS seeded", [features.path])
        try db.peopleSQL("INSERT INTO seeded.image_eg2_560 VALUES('local',X'\(vector)')")
        try db.peopleSQL("INSERT INTO seeded.frame_eg2_560 VALUES(?,'local',X'00')", [shot.frameVersion])
        try db.peopleSQL("DETACH DATABASE seeded")
        browser.mac.photos = [shot]
        browser.recount()
        browser.applySearch(PhotoSearch())
        try wait { !browser.searching }
    }
    if args[0] == "offline" {
        browser.closeWorkspace()
        browser.online = false
        browser.offlineThumbnails.cancel()
        browser.pipe.reset(browser.root)
        for shot in browser.list {
            for quality in [Quality.tile, .view] {
                let cached = Request(shot: shot, quality: quality).cacheURL(browser.pipe.epoch)
                if fm.fileExists(atPath: cached.path) { try fm.removeItem(at: cached) }
            }
        }
        try fm.createDirectory(at: OfflineThumbnails.directory, withIntermediateDirectories: true)
        for shot in browser.list where args[1].contains(shot.stem) {
            let jpeg = originals.appendingPathComponent(shot.stem + ".jpg")
            try Data(contentsOf: jpeg).write(to: OfflineThumbnails.file(shot.frameVersion!))
        }
    }
    if args[0] == "rate" {
        let shot = browser.list.first { $0.stem == args[1] }!
        try db.set(shot, Int(args[2])!)
        browser.ratingWakeup?.cancel()
    }
    let session = try openDay()
    if args[0] == "undo" {
        session.undo()
        browser.ratingWakeup?.cancel()
    }
    if ["move", "split", "merge", "cover"].contains(args[0]) {
        func containing(_ name: String) -> SemanticPhotoSet {
            session.organizer!.groups.first { $0.photos.contains { $0.stem == name } }!
        }
        let source = containing(String(args[1].first!))
        session.openGroup(source.id)
        if args[0] == "merge" {
            session.merge(into: containing(args[2]).id)
        } else {
            for name in args[1] {
                session.toggle(source.photos.first { $0.stem == String(name) }!)
            }
            switch args[0] {
            case "cover": session.setCover()
            case "split": session.split()
            default: session.move(to: args[2] == "-" ? nil : containing(args[2]).id)
            }
        }
        browser.ratingWakeup?.cancel()
    }
    precondition(browser.transfers.jobs.isEmpty, "整理不得触发原片传输")
    let organizer = session.organizer!
    let identities = organizer.groups.flatMap { $0.photos.map(db.identity) }
    precondition(Set(identities).count == organizer.day.total && identities.count == session.visible)
    let result = organizer.groups.map { group -> String in
        if args[0] == "adjusted" {
            return group.photos.filter { group.adjusted.contains($0.cacheID) }.map(\.stem).joined()
        }
        if args[0] == "ids" { return group.isPending ? "-" : group.id }
        if !group.isPending && browser.online {
            precondition(group.photos.contains { $0.cacheID == group.coverPhoto?.cacheID })
        }
        return (group.isPending ? "-" : group.cover.stem) + "=" + group.photos.map(\.stem).joined()
    }
    print("ok " + result.joined(separator: " "))
    fflush(stdout)
}
