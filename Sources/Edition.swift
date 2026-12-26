import Foundation

let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser
#if LUMA_PREVIEW && LUMA2
#error("Luma 2 and Luma Preview must be built separately")
#elseif LUMA2
let applicationName = "Luma 2"
let applicationFolder = "Luma2"
#elseif LUMA_PREVIEW
let applicationName = "Luma Preview"
let applicationFolder = "LumaSpec26Preview"
#else
let applicationName = "Luma"
let applicationFolder = "Luma"
#endif
let applicationID = "local.sakura." + applicationFolder

#if LUMA_TESTING
// Neither a redirected HOME nor a random suite isolates the system defaults daemon.
final class TestPreferences {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    func string(forKey key: String) -> String? { object(forKey: key) as? String }
    func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    func removeObject(forKey key: String) { set(nil, forKey: key) }
}
typealias PreferenceStore = TestPreferences
let prefs = TestPreferences()
#else
typealias PreferenceStore = UserDefaults
#if LUMA2 || LUMA_PREVIEW
let prefs = UserDefaults(suiteName: applicationID + ".preferences")!
#else
let prefs = UserDefaults.standard
#endif
#endif

#if LUMA2
let bridgeName = "Luma2Bridge"
#else
let bridgeName = "LumaBridge"
#endif
let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(
    applicationFolder, isDirectory: true)
let cacheBase = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(
    applicationID, isDirectory: true)

let retiredTargets = ["Luma", "Luma 2"].map {
    fm.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent($0, isDirectory: true).standardizedFileURL.path
}

func retiredImportRoot(_ url: URL) -> Bool {
    retiredTargets.contains(url.standardizedFileURL.path)
}

let retiredImportNotice = "旧默认目录已停止接收。请使用新的接收目录重新发起传输。"

#if LUMA_PREVIEW
let defaultTarget = support.appendingPathComponent("DisabledImports", isDirectory: true)
func importRoot(_ stored: String?) -> URL { defaultTarget }
#else
let defaultTarget = home.appendingPathComponent("ImportPhotos", isDirectory: true)
func importRoot(_ stored: String?) -> URL {
    guard let stored, !stored.isEmpty else { return defaultTarget }
    let url = URL(fileURLWithPath: stored, isDirectory: true).standardizedFileURL
    return retiredImportRoot(url) ? defaultTarget : url
}

#endif

struct LibrarySettings {
    #if LUMA_PREVIEW
    static let demo = Bundle.main.resourceURL!.appendingPathComponent("Demo", isDirectory: true).path
    // A directory picked in this process is never reopened after relaunch.
    private static let lock = NSLock()
    private static var sessionSource = demo
    var ratingsURL: URL {
        let directory = source == Self.demo ? support : support.appendingPathComponent("Private", isDirectory: true)
        return directory.appendingPathComponent("ratings.sqlite")
    }
    #endif
    #if LUMA2
    // Keep file and directory grants distinct even if a path changes type.
    var receiveRated = true
    var minimumFreeGB = 20
    var previewGB = 20.0
    var singlePhoto = false
    var browseByFolder: Bool { !singlePhoto && !source.isEmpty }
    var source: String { didSet { singlePhoto = false } }
    // The suggested destination isn't permission to inventory an existing folder.
    private(set) var destinationSelected = false
    var destination: String { didSet { destinationSelected = true } }
    var localRoots: [String] { folders + (destinationSelected ? [destination] : []) }

    static func resumeFolder(_ store: PreferenceStore = prefs) -> Bool {
        guard store.string(forKey: "selectedPhoto") != nil,
              let folder = store.string(forKey: "root"), !folder.isEmpty else { return false }
        // Returning from a single file grants a directory listing, never a recursive scan.
        store.removeObject(forKey: "selectedPhoto")
        return true
    }

    #if LUMA_TESTING
    static let originalPreferences = TestPreferences()
    #endif

    private static func originalSource() -> [String: Any] {
        #if LUMA_TESTING
        var values = [String: Any]()
        for key in ["root", "target"] { values[key] = originalPreferences.object(forKey: key) }
        return values
        #else
        let keys = ["root", "sourceName", "smbAddress", "excludedFolders", "aiExcludedFolders", "target"]
        return CFPreferencesCopyMultiple(keys as CFArray, "local.sakura.Luma" as CFString,
                                         kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
        #endif
    }

    private static func concretePath(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.contains("//") && !path.hasSuffix("/") &&
            ![home.path, "/Volumes", "/Users"].contains(path) &&
            path.rangeOfCharacter(from: .controlCharacters) == nil &&
            !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }

    // Read this only to scope receipts. Never add it to localRoots or target.
    func previousTarget(_ store: PreferenceStore = prefs, legacy: () -> [String: Any] = originalSource) -> String? {
        guard browseByFolder, store.bool(forKey: "checkedOriginalSource"),
              !store.bool(forKey: "previousCopiesDisabled"), Self.concretePath(source) else { return nil }
        let values = legacy()
        guard values["root"] as? String == source, let target = values["target"] as? String,
              Self.concretePath(target), target != source, !destinationSelected || target == destination else { return nil }
        return target
    }

    static func inheritSourceIfNeeded(_ store: PreferenceStore = prefs, legacy: () -> [String: Any] = originalSource) {
        guard !store.bool(forKey: "checkedOriginalSource"), store.object(forKey: "root") == nil,
              store.object(forKey: "selectedPhoto") == nil else { return }
        defer { store.set(true, forKey: "checkedOriginalSource") }
        let values = legacy()
        // Validate the spelling only. Looking up an offline root here can mount a share.
        guard let path = values["root"] as? String, Self.concretePath(path),
              values["excludedFolders"] == nil || values["excludedFolders"] is [String],
              values["aiExcludedFolders"] == nil || values["aiExcludedFolders"] is [String] else { return }
        let exclusions = values["excludedFolders"] as? [String] ?? []
        let ai = values["aiExcludedFolders"] as? [String] ?? exclusions
        if store.object(forKey: "sourceName") == nil, let name = values["sourceName"] as? String,
           !name.contains("://"), !name.contains("@"), name.rangeOfCharacter(from: .controlCharacters) == nil {
            store.set(name, forKey: "sourceName")
        }
        if store.object(forKey: "smbAddress") == nil, let address = values["smbAddress"] as? String,
           validatedShare(address) != nil { store.set(address, forKey: "smbAddress") }
        if store.object(forKey: "excludedFolders") == nil { store.set(exclusions, forKey: "excludedFolders") }
        if store.object(forKey: "aiExcludedFolders") == nil { store.set(ai, forKey: "aiExcludedFolders") }
        store.removeObject(forKey: "previousCopiesDisabled")
        store.set(path, forKey: "root")
    }
    #else
    var source: String
    var destination: String
    #endif
    var folders: [String]
    var name: String
    var address: String
    var exclusions: [String]
    var aiExclusions: [String]

    mutating func includeExistingExclusions() {
        aiExclusions = Set(aiExclusions + exclusions).sorted()
    }

    init(_ store: PreferenceStore = prefs) {
        #if LUMA_PREVIEW
        source = Self.lock.withLock { Self.sessionSource }
        destination = defaultTarget.path
        folders = []
        name = source == Self.demo ? "内置示例" : ""
        address = ""
        #else
        source = store.string(forKey: "root") ?? ""
        destination = importRoot(store.string(forKey: "target")).path
        #if LUMA2
        receiveRated = !store.bool(forKey: "disableRatedDownloads")
        if let gb = store.object(forKey: "previewGB") as? Double, (0...100_000).contains(gb) { previewGB = gb }
        if let gb = store.object(forKey: "minimumFreeGB") as? Int, (1...100_000).contains(gb) { minimumFreeGB = gb }
        if let selected = store.string(forKey: "selectedPhoto"), !selected.isEmpty {
            source = selected
            singlePhoto = true
        }
        // A previous default does not authorize a scan of the new location.
        if let stored = store.string(forKey: "target"), !stored.isEmpty {
            destinationSelected = !retiredImportRoot(URL(fileURLWithPath: stored, isDirectory: true))
        }
        #endif
        folders = store.stringArray(forKey: "extraRoots") ?? []
        name = store.string(forKey: "sourceName") ?? ""
        address = store.string(forKey: "smbAddress") ?? ""
        #endif
        exclusions = store.stringArray(forKey: "excludedFolders") ?? []
        aiExclusions = store.stringArray(forKey: "aiExcludedFolders") ?? []
    }

    var share: URL? { Self.validatedShare(address) }

    private static func validatedShare(_ address: String) -> URL? {
        guard let parts = URLComponents(string: address), parts.scheme?.lowercased() == "smb",
            let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
            parts.query == nil, parts.fragment == nil, !host.contains("@"),
            !parts.path.split(separator: "/").isEmpty
        else { return nil }
        #if LUMA2
        let authority = address.dropFirst("smb://".count).prefix { $0 != "/" }
        guard !authority.isEmpty, !authority.contains("%"), !authority.contains("@"), authority.last != ":",
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              address.rangeOfCharacter(from: .controlCharacters) == nil,
              parts.path.rangeOfCharacter(from: CharacterSet(charactersIn: "?#@:%\\")) == nil,
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        #endif
        return parts.url
    }

    func saveExclusions(_ store: PreferenceStore = prefs) {
        store.set(exclusions, forKey: "excludedFolders")
    }

    func save(_ store: PreferenceStore = prefs) {
        saveExclusions(store)
        store.set(aiExclusions, forKey: "aiExcludedFolders")
        #if LUMA_PREVIEW
        Self.lock.withLock { Self.sessionSource = source }
        #else
        #if LUMA2
        store.set(!receiveRated, forKey: "disableRatedDownloads")
        store.set(minimumFreeGB, forKey: "minimumFreeGB")
        store.set(previewGB, forKey: "previewGB")
        // A removal revokes the previous edition's implicit scope as well.
        if !(store.stringArray(forKey: "extraRoots") ?? []).allSatisfy(folders.contains) {
            store.set(true, forKey: "previousCopiesDisabled")
        }
        if singlePhoto {
            store.set(source, forKey: "selectedPhoto")
        } else {
            store.set(source, forKey: "root")
            store.set(name, forKey: "sourceName")
            store.removeObject(forKey: "selectedPhoto")
        }
        if destinationSelected { store.set(destination, forKey: "target") }
        #else
        store.set(source, forKey: "root")
        store.set(name, forKey: "sourceName")
        store.set(destination, forKey: "target")
        #endif
        store.set(folders, forKey: "extraRoots")
        store.set(address, forKey: "smbAddress")
        #endif
    }

    static func reset(_ store: PreferenceStore = prefs) {
        #if LUMA_PREVIEW
        lock.withLock { sessionSource = demo }
        #endif
        #if LUMA2
        store.set(true, forKey: "checkedOriginalSource")
        store.set(true, forKey: "previousCopiesDisabled")
        store.removeObject(forKey: "macRatingGrant")
        for key in ["selectedPhoto", "browseByFolder", "recycleCatalog", "ratingSyncCatalog", "ratingSyncMode", "disableRatedDownloads", "minimumFreeGB", "previewGB"] { store.removeObject(forKey: key) }
        #endif
        for key in ["root", "target", "extraRoots", "sourceName", "smbAddress", "excludedFolders", "ratingCatalog"] {
            store.removeObject(forKey: key)
        }
    }
}

// Check at the file-operation boundary as well as hiding unavailable commands.
func requireLiveLibrary() throws {
    #if LUMA_PREVIEW
    throw fault("试用版仅允许只读浏览原片，已停用传输、回收和 Lightroom。")
    #endif
}
