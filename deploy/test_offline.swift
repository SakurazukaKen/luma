#if LUMA2 && LUMA_TESTING
import AppKit

// Interrupt the real TLS exchange after its first committed page. Every
// subsequent process uses the same private directory and pairing.
private struct InterruptedConnection: MacRatingDevice {
    let device: MacDevice
    var serviceID: String { device.serviceID }
    var pairingID: String { device.pairingID }
    func call(_ operation: String, _ payload: [String: Any]) throws -> [String: Any] {
        if operation == "library.sync" && payload["cursor"] != nil { throw DeviceFailure.connection }
        return try device.call(operation, payload)
    }
}

@main enum OfflineGallery {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4, let port = UInt16(args[1]), home.path.contains("/luma48-test."),
              [support, cacheBase].allSatisfy({ $0.path.hasPrefix(home.path + "/") })
        else { throw fault("仅允许在隔离图库中运行") }
        let phase = args[2], pairings = LocalPairings(parent: home)
        if phase == "interrupt" {
            let device = try MacDevice.pair(host: "127.0.0.1", port: port, code: readLine()!, name: "离线验收")
            try pairings.save(device, role: .mac)
        }
        guard let peer = try pairings.saved(.mac), peer.host == "127.0.0.1", peer.port == port else {
            throw fault("未找到隔离配对")
        }
        var settings = LibrarySettings()
        settings.source = home.appendingPathComponent("no-smb").path
        settings.receiveRated = false
        settings.save()
        let client = Browser(try Ratings(support.appendingPathComponent("ratings.sqlite")))
        if phase == "interrupt" {
            client.configureMacRatings(.automatic, pairing: peer.pairingID)
            client.folderPath = settings.source + "/" + args[3]
            client.ratingPeer = { InterruptedConnection(device: peer) }
        } else { client.ratingPeer = { peer } }
        client.startLibrary()
        func wait(_ condition: () -> Bool) throws {
            let end = Date().addingTimeInterval(15)
            while !condition() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            guard condition() else {
                throw fault("离线图库验收超时 " + client.sharedRatingStatus + " " + (client.accessibilityLabel() ?? ""))
            }
        }
        func searchByTime(_ expected: Int) throws {
            client.applySearch(PhotoSearch(include: [.day("2026-10-28 09:15:02", "2026-10-28 09:15:02")]))
            try wait { !client.searching && client.list.count == expected }
            client.applySearch(PhotoSearch(include: [.day("2026-10-28 09:15:03", "2026-10-28 09:16")]))
            try wait { !client.searching && client.list.isEmpty }
        }
        if phase == "interrupt" || phase == "offline" {
            try wait { client.indexCoverage == "共享索引 250 / 252（99%）" && !client.checkingProtection && !client.searching }
            try searchByTime(250)
            client.applySearch(PhotoSearch(include: [.text(args[3])]))
            try wait { !client.searching && client.current != nil && client.library.count == 250 }
            guard client.accessibilityLabel()?.contains("原片暂不可用") == true else { throw fault("未标明缺图") }
        } else {
            try wait { client.sharedCheckpoint?.complete == true && client.library.count == 252 && !client.searching }
            try searchByTime(250)
            client.applySearch(PhotoSearch(include: [.text("first.jpg")]))
            try wait { !client.searching && client.list.count == 1 }
            client.pipe.update(client.list, 0, 1, [], false, false)
            try wait { client.current.flatMap(client.visibleThumbnail)?.size.width == 480 }
        }
        print("PASS · 隔离配对 Mac · " + phase)
    }
}
#endif
