import Foundation

func checkArchiveSamples(_ root: URL) throws {
    let local = root.appendingPathComponent("Mac"), nas = root.appendingPathComponent("NAS")
    let day = nas.appendingPathComponent("day"), bin = root.appendingPathComponent("bin")
    for folder in [local, day] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let db = try Ratings(root.appendingPathComponent("cache.sqlite"))
    let store = try SharedLibrary(db.url)
    let peer = StarPeer()
    peer.archiveRoot = nas
    let bytes = Data((0..<1048577).map { UInt8($0 % 251) })
    let expected = "9VQ4eRS/HBZYgklPv5Tn9guHVkFRPjPIsE0FQ0rFYN8="
    var entries = [BinEntry]()
    for i in 0..<10 {
        let name = "A\(i).ARW"
        let original = local.appendingPathComponent(name), copy = day.appendingPathComponent(name)
        var data = bytes
        data[0] = UInt8(i)
        try data.write(to: original)
        try data.write(to: copy)
        let digest = try streamHash(original)
        let a = try BinMember(original: original, stamp: FileStamp.read(original), digest: digest)
        let b = try BinMember(original: copy, stamp: FileStamp.read(copy), digest: digest)
        entries.append(BinEntry(members: [a], retained: [b]))
        peer.groups.append(["location": "day/a\(i)", "revision":1,
                            "files": [["path":"day/" + name, "sha256":digest.base64EncodedString()]]])
    }
    func verifier(_ device: LibraryDevice? = peer) -> ArchiveVerification {
        ArchiveVerification(root: nas.path, database: db.url, groups: entries.map { $0.retained.map(\.original) }, peer: device)
    }
    _ = try store.receive(peer, root: nas.path)
    expect((try? entries[0].store(in: bin, verification: verifier())) == nil, "本机同步未完成时禁止回收")
    _ = try store.receive(peer, root: nas.path)
    peer.archiveCurrent = false
    expect((try? entries[0].store(in: bin, verification: verifier())) == nil, "过期游标禁止回收")
    peer.archiveCurrent = true
    let verify = verifier()
    let count = peer.archiveCalls
    for entry in entries { try entry.store(in: bin, verification: verify) }
    expect(peer.archiveCalls == count + 1, "批量读取 NAS 抽样")
    let cached = try store.sample(for: entries[0].members[0].digest.base64EncodedString())
    expect(cached?.value.base64EncodedString() == expected, "Mac 缓存与 NAS 抽样格式一致")
    var volumes = TransferVolumes()
    volumes.mount = { $0.hasPrefix(nas.path) ? .smb(host: "nas", root: "photos") : .local }
    func purge(_ i: Int, _ context: ArchiveVerification) throws {
        try entries[i].purge(allowLastCopy: false, in: bin, nasRoot: nas.path, volumes: volumes, verification: context)
    }
    func kept(_ i: Int) -> Bool {
        fm.fileExists(atPath: entries[i].members[0].location(entries[i].id).path)
    }
    peer.archiveOnline = false
    expect((try? purge(0, verifier())) == nil && kept(0), "SMB 可读但服务离线时保留")
    expect((try? purge(0, verifier(nil))) == nil && kept(0), "无配对服务时不得降级")
    peer.archiveOnline = true
    peer.archiveCurrent = false
    expect((try? purge(0, verifier())) == nil && kept(0), "NAS 索引领先时禁止清理")
    peer.archiveCurrent = true
    let key = OriginalMount.key(peer.serviceID, path: nas.path)
    prefs.set(volumes.mount(nas.path)!.identifier, forKey: key)
    defer { prefs.removeObject(forKey: key) }
    peer.archiveLegacy = true
    func legacy() -> ArchiveVerification {
        ArchiveVerification(root: nas.path, database: db.url, groups: entries.map { $0.retained.map(\.original) },
                            peer: peer, volumes: volumes)
    }
    peer.archiveCurrent = false
    expect((try? purge(5, legacy())) == nil && kept(5), "SMB 回退仍要求特征库同步")
    peer.archiveCurrent = true
    try purge(5, legacy())
    expect(!kept(5), "旧服务确认同步和特征后可通过 SMB 核验")
    try Data([0]).write(to: day.appendingPathComponent("A6.XMP"))
    expect((try? purge(6, legacy())) == nil && kept(6), "SMB 回退复核实际成员")
    peer.archiveLegacy = false
    peer.groups.remove(at: 1)
    peer.archiveChanges["day/A2.ARW"] = Data(repeating: 0, count: 32).base64EncodedString()
    try Data(repeating: 5, count: bytes.count).write(to: entries[3].retained[0].original, options: .atomic)
    let purgeCheck = verifier()
    try purge(0, purgeCheck)
    expect(!kept(0) && fm.fileExists(atPath: entries[0].retained[0].original.path), "仅移除测试回收文件")
    for i in 1...3 {
        expect((try? purge(i, purgeCheck)) == nil && kept(i), "NAS 失效、抽样不符或换件时保留")
    }
    let last = BinEntry(members: entries[4].members, retained: [])
    expect(try !verifier().verify(last, trash: true), "最后一份不能走快速比对")
    volumes.mount = { $0.hasPrefix(nas.path) ? nil : .local }
    let hidden = entries[9].members[0].location(entries[9].id)
    let parked = root.appendingPathComponent("parked")
    try fm.moveItem(at: hidden, to: parked)
    expect(try verifier().verify(entries[9], trash: true), "特征命中不读本机原片")
    expect((try? purge(9, verifier())) == nil, "本机目标丢失时禁止实际删除")
    try fm.moveItem(at: parked, to: hidden)
    let server = verifier()
    let before = peer.archiveCalls
    try purge(7, server)
    try purge(8, server)
    expect(!kept(7) && !kept(8) && peer.archiveCalls == before + 1, "同批核验只读服务端，不访问 SMB 子目录")
    print("PASS · NAS 在线与同步均为回收和清理前提，SMB 回退复核同步和实际成员，双端特征命中批量核验")
}
