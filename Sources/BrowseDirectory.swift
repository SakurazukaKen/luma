#if LUMA2
import Foundation

// Ask the filesystem for names and file stamps in the same directory
// batches. A separate stat for each RAW and JPG is costly on a mounted share.
// No image data or EXIF is needed to make the first browsing list.
struct BrowseDirectory {
    var folders = [String]()
    var files = [String]()
    var members = [String: BrowseVersion.Member]()

    static func pinnedPath(_ path: String) -> String {
        // Foundation may abbreviate /private/tmp as /tmp. Leave all
        // user-selected components untouched for O_NOFOLLOW_ANY.
        path.hasPrefix("/tmp/") ? "/private" + path : safeParentPath(path)
    }

    static func smbVolume(_ directory: String) -> Bool {
        var volume = statfs()
        guard statfs(BrowseDirectory.pinnedPath(directory), &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) == 0 else { return false }
        return withUnsafeBytes(of: &volume.f_fstypename) {
            $0.prefix(while: { $0 != 0 }).elementsEqual("smbfs".utf8)
        }
    }

    static func read(_ path: String, flag: StopFlag) throws -> Self {
        let pinned = pinnedPath(path)
        let fd = open(pinned, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw fault("无法打开照片文件夹") }
        defer { close(fd) }
        if let result = try bulk(fd, path: path, flag: flag) { return result }
        // Some volumes don't implement the requested attribute set.
        try flag.checkpoint()
        let names = try photoFolderContents(pinned, pinned: true) { flag.value }
        return Self(folders: names.folders, files: names.files)
    }

    private static func bulk(_ fd: Int32, path: String, flag: StopFlag) throws -> Self? {
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) |
            UInt32(ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME |
                   ATTR_CMN_MODTIME | ATTR_CMN_CHGTIME | ATTR_CMN_FILEID)
        attrs.fileattr = UInt32(ATTR_FILE_DATALENGTH)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 128 * 1024, alignment: 8)
        defer { buffer.deallocate() }
        var result = Self(), markers = Set<String>()
        while true {
            try flag.checkpoint()
            let count = getattrlistbulk(fd, &attrs, buffer.baseAddress!, buffer.count, UInt64(FSOPT_PACK_INVAL_ATTRS))
            guard count >= 0 else { return nil }
            if count == 0 { break }
            var offset = 0
            for _ in 0..<count {
                guard offset + 4 <= buffer.count else { return nil }
                let size = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard size > 0, offset + size <= buffer.count else { return nil }
                let row = UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + size)])
                offset += size
                // Packed attributes follow the bit order, with returned
                // attributes first. Records are only four-byte aligned.
                var index = 4
                func take<T>(_ type: T.Type) -> T? {
                    let next = index + MemoryLayout<T>.size
                    guard next <= row.count else { return nil }
                    defer { index = next }
                    return row.loadUnaligned(fromByteOffset: index, as: type)
                }
                guard let returned = take(attribute_set_t.self),
                      returned.commonattr & attrs.commonattr == attrs.commonattr else { return nil }
                let start = index
                guard let reference = take(attrreference_t.self),
                      let device = take(dev_t.self), let type = take(fsobj_type_t.self),
                      let birth = take(timespec.self), let modified = take(timespec.self),
                      let changed = take(timespec.self), let inode = take(ino_t.self) else { return nil }
                let lower = start + Int(reference.attr_dataoffset)
                let upper = lower + Int(reference.attr_length)
                guard lower >= index, upper > lower + 1, upper <= row.count, row[upper - 1] == 0,
                      let name = String(bytes: row[lower..<(upper - 1)], encoding: .utf8),
                      !name.utf8.contains(0), !name.contains("/") else { return nil }
                if name.hasPrefix(".luma-transfer-") { markers.insert(name) }
                if name.hasPrefix(".") { continue }
                if type == VDIR.rawValue && name.lowercased() != "#recycle" { result.folders.append(name) }
                guard type == VREG.rawValue else { continue }
                let suffix = ext(name)
                guard rawTypes.contains(suffix) || otherTypes.contains(suffix) || ["xmp", "acr"].contains(suffix) else { continue }
                result.files.append(name)
                guard returned.fileattr & attrs.fileattr == attrs.fileattr,
                      let length = take(off_t.self) else { continue }
                var info = stat()
                info.st_mode = S_IFREG
                info.st_dev = device
                info.st_ino = inode
                info.st_birthtimespec = birth
                info.st_mtimespec = modified
                info.st_ctimespec = changed
                info.st_size = length
                result.members[name] = BrowseVersion.Member(info)
            }
        }
        result.folders.sort(by: >)
        result.files = TransferReceipt.visible(result.files, in: path, markers: markers)
        return result
    }
}
#endif
