#if LUMA2
import AppKit

protocol MacRatingDevice: LibraryDevice {
    var pairingID: String { get }
    var smbHost: String? { get }
}
extension MacRatingDevice { var smbHost: String? { nil } }
extension MacDevice: MacRatingDevice { var smbHost: String? { host } }

struct MacRatingGrant: Codable, Equatable {
    let source: String
    let pairing: String
    let mode: SharedRatingMode
}

extension Browser {
    private var ratingScope: String { hashName(db.url.path + "\0" + root) }

    var macRatingGrant: MacRatingGrant? {
        guard !singlePhoto, !root.isEmpty, let data = prefs.object(forKey: "macRatingGrant") as? Data,
              let saved = try? JSONDecoder().decode(MacRatingGrant.self, from: data),
              saved.source == ratingScope else { return nil }
        return saved
    }

    var macRatingMode: SharedRatingMode {
        if let state = sharedCheckpoint, state.root == root { return state.ratingMode ?? .manual }
        return macRatingGrant?.mode ?? .automatic
    }

    func configureMacRatings(_ mode: SharedRatingMode, pairing: String) {
        guard sharedCheckpoint == nil, !singlePhoto, !root.isEmpty, root == LibrarySettings().source else { return }
        let grant = MacRatingGrant(source: ratingScope, pairing: pairing, mode: mode)
        ratingWakeup?.cancel()
        ratingExchange?.stop()
        sharedRatingMessage = ""
        prefs.set(try? JSONEncoder().encode(grant), forKey: "macRatingGrant")
    }
}
#endif
