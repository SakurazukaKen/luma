import Foundation

let env = ProcessInfo.processInfo.environment
guard let path = env["CFFIXED_USER_HOME"], path.hasPrefix("/private/tmp/"), env["HOME"] == path else { exit(2) }
// The next process in this same home must see a clean, unconfigured library.
LibrarySettings.inheritSourceIfNeeded()
guard LibrarySettings().source.isEmpty else { print("FAIL · 测试不得读取旧版或其他进程的图库"); exit(1) }
if CommandLine.arguments.contains("--check-fresh") {
    print("PASS · 测试进程不沿用上一次保存的照片来源")
    exit(0)
}
var selected = LibrarySettings()
selected.source = path + "/Fixture"
selected.save()
guard LibrarySettings().source == selected.source else { print("FAIL · 进程内可恢复已保存来源"); exit(1) }

let store = TestPreferences()
let root = "/Volumes/SyntheticShare/Albums"
let excluded = ["A", "B", "C", "D"].map { root + "/" + $0 }
let address = "smb://studio.invalid/SyntheticShare"
let old: [String: Any] = [
    "root": root, "sourceName": "相机存档", "smbAddress": address, "excludedFolders": excluded,
    "extraRoots": ["/Volumes/DoNotImport"], "target": "/DoNotImport",
    "ratingCatalog": "/DoNotImport.lrcat", "ratingSyncMode": "自动", "auto": true
]
LibrarySettings.inheritSourceIfNeeded(store) { old }
let settings = LibrarySettings(store)
guard settings.source == root, settings.name == "相机存档", settings.address == address,
      settings.exclusions == excluded, settings.aiExclusions == excluded else {
    print("FAIL · 继承来源，并在旧版未配置 AI 排除时用四条已有排除规则初始化")
    exit(1)
}
guard settings.destination == defaultTarget.path, settings.localRoots.isEmpty,
      store.object(forKey: "ratingCatalog") == nil, store.object(forKey: "ratingSyncMode") == nil,
      store.object(forKey: "auto") == nil else { print("FAIL · 不继承目标、目录、自动同步或选片偏好"); exit(1) }
print("PASS · 只继承旧版照片来源和排除规则，离线路径照常保留")

var draft = settings
draft.source = path + "/Selected"
draft.name = "新选来源"
draft.save(store)
LibrarySettings.inheritSourceIfNeeded(store) { old }
guard LibrarySettings(store).source == draft.source, LibrarySettings(store).name == draft.name else {
    print("FAIL · 新版主动选择的图库必须优先")
    exit(1)
}
LibrarySettings.reset(store)
LibrarySettings.inheritSourceIfNeeded(store) { old }
guard LibrarySettings(store).source.isEmpty else { print("FAIL · 重置后不得重复继承旧配置"); exit(1) }

let explicit = TestPreferences()
draft.singlePhoto = true
draft.save(explicit)
LibrarySettings.inheritSourceIfNeeded(explicit) { old }
guard LibrarySettings(explicit).singlePhoto && explicit.string(forKey: "root") == nil else {
    print("FAIL · 不为已选择单张照片的用户追加旧图库")
    exit(1)
}
print("PASS · 新版修改、单张选择和显式重置都优先于旧版偏好")

for address in ["smb://name:secret@studio.invalid/Share", "smb://name@studio.invalid/Share",
                "smb://name%3Asecret%40studio.invalid/Share", "smb://studio.invalid/Share?password=secret",
                "smb://studio.invalid/Share%3Fpassword%3Dsecret", "smb://studio.invalid:65536/Share",
                "smb://studio.invalid/Share#secret", "file:///Volumes/Other"] {
    let isolated = TestPreferences()
    var sample = old
    sample["smbAddress"] = address
    sample["aiExcludedFolders"] = [root + "/Private"]
    LibrarySettings.inheritSourceIfNeeded(isolated) { sample }
    let result = LibrarySettings(isolated)
    guard result.source == root && result.address.isEmpty && result.aiExclusions == [root + "/Private"] else {
        print("FAIL · 拒绝附带凭据或无效的 SMB 地址，同时保留独立 AI 排除规则")
        exit(1)
    }
}
for unsafe in ["/", home.path, "relative", "/Volumes/SyntheticShare/..", "smb://name@studio.invalid/Share", "//host/Share"] {
    let isolated = TestPreferences()
    LibrarySettings.inheritSourceIfNeeded(isolated) { ["root": unsafe] }
    guard LibrarySettings(isolated).source.isEmpty else { print("FAIL · 旧来源必须为具体绝对路径"); exit(1) }
}
print("PASS · 只接受无凭据 SMB 地址和具体的绝对路径，已有 AI 排除保持独立")

// This Luma 2 installation has already checked the old source. Its transfer
// destination may only be used to validate the matching legacy receipts.
let migrated = TestPreferences()
migrated.set(root, forKey: "root")
migrated.set(true, forKey: "checkedOriginalSource")
let priorTarget = path + "/Imported"
func previous(_ oldRoot: String = root, _ target: String? = priorTarget) -> String? {
    LibrarySettings(migrated).previousTarget(migrated) {
        var values = ["root": oldRoot]
        values["target"] = target
        return values
    }
}
guard previous() == priorTarget, LibrarySettings(migrated).localRoots.isEmpty,
      LibrarySettings(migrated).destination == defaultTarget.path,
      previous(root, nil) == nil, previous(root, "/") == nil, previous(root, "/Users/..") == nil,
      previous(root + "/Other") == nil else {
    print("FAIL · 只将同一来源的已配置接收目录用于核对旧回执，不继承为新目标"); exit(1)
}
print("PASS · 已启动的新版也可定位同源的旧回执，保持新版接收目录和扫描范围不变")
migrated.set(path + "/Single.jpg", forKey: "selectedPhoto")
guard previous() == nil else { print("FAIL · 打开单张不读取旧回执"); exit(1) }
migrated.removeObject(forKey: "selectedPhoto")
var removed = LibrarySettings(migrated)
removed.folders = [priorTarget]
removed.save(migrated)
removed.folders = []
removed.save(migrated)
guard previous() == nil else { print("FAIL · 主动移除的目录不得经旧回执重新加入"); exit(1) }
LibrarySettings.reset(migrated)
migrated.set(root, forKey: "root")
guard previous() == nil else { print("FAIL · 重置后选择同一目录也不再沿用旧配置"); exit(1) }
print("PASS · 单张、移除本机目录和手动重置优先于旧回执")

for old in ["Luma", "Luma 2"] {
    let stored = TestPreferences()
    stored.set(home.path + "/Pictures/" + old, forKey: "target")
    let updated = LibrarySettings(stored)
    updated.save(stored)
    guard updated.destination == home.path + "/ImportPhotos", LibrarySettings(stored).localRoots.isEmpty else {
        print("FAIL · 旧默认目录停止接收，新默认目录尚未获准扫描"); exit(1)
    }
}
let custom = TestPreferences()
custom.set(home.path + "/Selected/Luma", forKey: "target")
guard LibrarySettings(custom).localRoots == [home.path + "/Selected/Luma"] else {
    print("FAIL · 保留自定义接收目录"); exit(1)
}
print("PASS · 两个旧默认目录停止接收，保留明确选择的自定义目录")
