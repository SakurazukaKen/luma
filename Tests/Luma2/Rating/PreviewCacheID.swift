import Foundation

func testPreviewCacheID(in folder: URL) {
    let pair = assemble([["", "A.ARW", "A.JPG"]], root: folder.path)[0]
    func opened(_ change: Int) -> Shot {
        pair.browsed(nil) { name in
            var info = stat()
            info.st_mode = S_IFREG
            info.st_dev = 2
            info.st_ino = name == "A.ARW" ? 42 : 43
            info.st_size = 256
            info.st_birthtimespec = timespec(tv_sec: 12, tv_nsec: 34)
            info.st_mtimespec = timespec(tv_sec: 56, tv_nsec: 78)
            info.st_ctimespec = info.st_mtimespec
            if name == "A.JPG" { info.st_ctimespec.tv_sec += change }
            return BrowseVersion.Member(info)
        }
    }
    let listed = opened(0), first = opened(1), next = opened(2)
    expect(first.cacheID != next.cacheID && first.browseID != listed.browseID,
           "浏览身份仍区分每次打开 SMB 配对图得到的 ctime")
    var pending = pair
    pending.unidentified = true
    expect(pending.usesPathPreview && [listed, first, next].allSatisfy { $0.previewCacheID == pending.previewCacheID },
           "SMB 配对 JPG 每次打开仅 ctime 变化时复用目录清单对应的磁盘预览")
    for row in [["other", "A.ARW", "A.JPG"], ["", "A.NEF", "A.JPG"], ["", "A.ARW", "A.jpeg"], ["", "A.ARW"]] {
        let other = assemble([row], root: folder.path)[0]
        expect(other.previewCacheID != pending.previewCacheID, "目录、主图或配对成员不同不能复用同一预览")
    }
    func strict(_ shot: Shot) -> Bool { !shot.usesPathPreview && shot.previewCacheID == shot.cacheID }
    var shared = first
    shared.sharedRevision = 1
    expect(strict(shared), "共享版本不能按路径读取预览")
    shared.sharedRevision = nil
    shared.sharedDigests = ["A.JPG": "shared"]
    expect(strict(shared), "共享摘要不能按路径读取预览")
    var verified = first
    verified.evidence = PhotoEvidence(digest: "raw", stamp: nil, changeSeconds: 0, changeNanos: 0)
    expect(strict(verified), "已有主图摘要时不能按路径读取预览")
    verified.evidence?.companions = ["A.JPG": PhotoEvidence(digest: "jpg", stamp: nil, changeSeconds: 0, changeNanos: 0)]
    expect(strict(verified) && verified.frameVersion == "raw.jpg", "已核验预览仍使用完整画面版本")
    print("PASS · SMB 重开复用磁盘预览，保留独立浏览身份")
}
