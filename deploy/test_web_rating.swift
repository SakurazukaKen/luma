import Foundation

// Read the disposable photo through the native client and its own SQLite
// library. No NSApplication, saved credentials or mounted shares.
@main
enum TestWebRating {
    static func main() {
        do { try checkRating() }
        catch {
            print(error.localizedDescription)
            exit(1)
        }
    }

    static func checkRating() throws {
        let args = CommandLine.arguments
        let device = try MacDevice.pair(host: "127.0.0.1", port: UInt16(args[1])!,
                                        code: readLine()!, name: "Web 评分测试")
        if args.count > 4, args[4] == "poses-recover" {
            try Ratings(URL(fileURLWithPath: args[3])).exchangePoses(device)
            return
        }
        if args.count > 4, args[4] == "poses" {
            let url = URL(fileURLWithPath: args[3])
            do {
                let db = try Ratings(url)
                try db.exchangePoses(device)
                let original = try db.customPoses().first { $0.id.uuidString == args[2] }!
                precondition(original.name == "抬手" && original.snapshot.manual == ["leftWrist"])
                let newPose = CustomPose(name: "离线", snapshot: original.snapshot)
                var malformed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(newPose)) as! [String: Any]
                var snapshot = malformed["snapshot"] as! [String: Any]
                snapshot["body"] = newPose.snapshot.body.mapValues { _ in [0, 0, 0] }
                malformed["snapshot"] = snapshot
                let collapsed = try JSONDecoder().decode(CustomPose.self, from: JSONSerialization.data(withJSONObject: malformed))
                do { try db.savePose(collapsed); fatalError("collapsed pose accepted") } catch {}
                try db.savePose(newPose)
                try db.savePose(newPose)
                let versions = try db.customPoses()
                precondition(versions.filter { $0.id == newPose.id }.count == 1)
            }
            let saved = try Ratings(url)
            let rows = try saved.customPoses()
            precondition(rows.first?.name == "离线")
            let archive = saved.directory.appendingPathComponent("backup-poses")
            try Ratings.writeBackup(saved.db, to: archive)
            let restored = try Ratings(archive.appendingPathComponent("ratings.sqlite"))
            let recovered = try restored.customPoses()
            precondition(recovered.map(\.id) == rows.map(\.id))
            try saved.exchangePoses(device)
            try saved.exchangePoses(device)
            let synced = try saved.customPoses()
            precondition(synced.count == rows.count)
            return
        }
        let source = URL(fileURLWithPath: args[2])
        let raw = source.deletingPathExtension().appendingPathExtension("ARW")
        let names = ["", source.lastPathComponent] + (fm.fileExists(atPath: raw.path) ? [raw.lastPathComponent] : [])
        let shot = assemble([names],
                            root: source.deletingLastPathComponent().path)[0].identified(nil)
        let db = try Ratings(URL(fileURLWithPath: args[3]))
        try db.index([shot], receipts: [:])
        try db.identities.prepareSharing([shot.evidence!.digest], legacy: [:])
        if args.count > 4, args[4].hasPrefix("delayed-") {
            let photos = Set([shot.evidence!.digest])
            if args[4] == "delayed-offline" {
                try db.exchange(device, photos: photos)
                try db.set(shot, 3)
                guard try Ratings(db.url).knownStars(shot) == 3 else { throw fault("离线评分未落盘") }
                return
            }
            try db.exchange(device, photos: photos)
            try db.exchange(device, photos: photos)
            let saved = try Ratings(db.url)
            guard saved.knownStars(shot) == Int(args[5]), try saved.history(shot).count == 2
            else { throw fault("重启补传应保留双方历史并显示较晚的 Web 评分") }
            return
        }
        if args.count > 4, args[4].hasPrefix("manual-") {
            try db.exchangePeople(device, frames: [shot.annotationVersion!])
            let saved = try db.people(on: shot)[0]
            if args[4] == "manual-offline" {
                var edited = saved.person!
                edited.look = "Mac 离线修改"
                let local = try db.savePerson(edited, on: shot, replacing: saved)
                print(local.at!)
            } else {
                let conflict = try db.peopleConflict(saved)
                print(conflict == nil ? saved.person!.look : "待核对")
            }
            return
        }
        if args.count > 4, args[4].hasPrefix("views-") {
            let copy = db.directory.appendingPathComponent("A选.jpg")
            try Data("private".utf8).write(to: copy)
            let local = assemble([["", copy.lastPathComponent]], root: db.directory.path)[0].identified(nil)
            try db.index([local], receipts: [:])
            let photos = Set([shot.evidence!.digest])
            if args[4] == "views-add" {
                let search = PhotoSearch(include: [.filename("选"), .stars(0, 3)])
                try db.saveView(SavedView(name: "冲突", filter: .ratingConflict, search: search))
                try db.saveView(SavedView(name: "原片", search: search))
                try db.saveView(SavedView(search: search, photo: db.identity(local)))
                try db.exchangeViews(device, photos: photos)
                print(db.identity(local))
            } else {
                try db.exchangeViews(device, photos: photos)
                let saved = try Ratings(db.url)
                let views = try saved.savedViews()
                let bookmark = views.first { $0.name == nil }!
                let album = views.first { $0.name == "共享" }!
                precondition(bookmark.filter == .unrated && bookmark.order == .ascending)
                let scope = SearchScope(ratings: RatingSnapshot(saved), excluded: [], unified: true,
                                        connected: false, filter: .unrated, search: bookmark.search, order: bookmark.order)
                let matches = scope.run([shot, local], keep: nil, flag: StopFlag(), resume: bookmark.photo)!
                precondition(matches.photos.map(\.main) == ["A选.jpg", "Z选.jpg"] && matches.selected == 1)
                precondition(album.search == bookmark.search && saved.collections(shot).isEmpty)
                let browser = Browser(saved)
                browser.library = [shot]
                browser.mac.photos = [local]
                browser.combine()
                browser.grid = true
                browser.side = false
                browser.openView(bookmark)
                precondition(browser.unified && browser.filter == .unrated && browser.current?.id == shot.id)
                precondition(browser.grid && !browser.side && browser.list.count == 2)
                browser.rate(5)
                browser.openView(bookmark)
                precondition(browser.current?.id == local.id && browser.notice.contains("不再符合"))
                browser.library = []
                browser.combine()
                browser.openView(bookmark)
                precondition(browser.notice.contains("不可见"))
                precondition(views.contains { $0.photo == saved.identity(local) })
            }
            return
        }
        if args.count > 4, args[4].hasPrefix("people-") {
            if args[4] == "people-pose-add" {
                let frame = shot.annotationVersion!
                let left = try db.savePerson(Occurrence(frame: frame, box: [0, 0, 0.4, 1], role: .primary), on: shot)
                let right = try db.savePerson(Occurrence(frame: frame, box: [0.6, 0, 1, 1], role: .secondary), on: shot)
                try db.confirmPoseTags(["本机旧标注"], for: left, on: shot)
                try db.exchangePeople(device, frames: [frame])
                let posed = try db.confirmPoseTags(["坐姿", "扶帽"], for: right, on: shot, sharing: true)
                var annotated = posed.person!
                annotated.colors = ManualColors(subject: right.id, hair: ["黑"], clothing: ["金"], iris: [])
                _ = try db.savePerson(annotated, on: shot, replacing: posed)
                try db.exchangePeople(device, frames: [])
                return
            }
            if args[4] == "people-pose-send" {
                try db.exchangePeople(device, frames: [shot.annotationVersion!])
                let saved = try Ratings(db.url)
                let poses = try saved.subjectPoses(on: shot, access: nil)
                precondition(poses.contains { $0.manualTags == ["本机旧标注"] })
                precondition(poses.contains { $0.manualTags == ["坐姿", "扶帽"] })
                return
            }
            if args[4].hasPrefix("people-pose-") {
                let frames: Set = [shot.annotationVersion!]
                try db.exchangePeople(device, frames: frames)
                let pair = try db.people(on: shot).sorted { $0.person!.box[0] < $1.person!.box[0] }
                let left = pair[0], right = pair[1]
                if args[4] == "people-pose-rebind" {
                    let remote = try db.peopleConflict(left)!
                    precondition(remote.person?.box != left.person?.box)
                    let pending = try db.personIndex()
                    precondition(!PhotoSearch(include: [.pose("站姿")]).matches(shot, stars: nil, people: pending))
                    try db.resolvePeople(left, against: remote, keepLocal: true)
                    try db.exchangePeople(device, frames: frames)
                    return
                }
                if args[4] == "people-pose-recover" {
                    for edit in pair { try db.restorePeople(edit) }
                    try db.exchangePeople(device, frames: frames)
                    return
                }
                if args[4] == "people-pose-review" {
                    let poses = try db.subjectPoses(on: shot, access: nil)
                    precondition(poses.first { $0.id == left.id }?.manualTags == ["本机旧标注"])
                    precondition(poses.first { $0.id == right.id }?.manualTags == [])
                    let local = try db.personIndex()
                    precondition(PhotoSearch(include: [.pose("本机旧标注")], exclude: [.pose("侧身")])
                        .matches(shot, stars: nil, people: local))
                    try db.confirmPoseTags(nil, for: left, on: shot)
                    let revealed = try db.subjectPoses(on: shot, access: nil)
                    precondition(revealed.first { $0.id == left.id }?.manualTags == ["侧身"])
                    let shared = try db.personIndex()
                    precondition(PhotoSearch(include: [.pose("侧身")]).matches(shot, stars: nil, people: shared))
                    var updated = left.person!
                    updated.look = "夏季"
                    let pending = try db.savePerson(updated, on: shot, replacing: left)
                    try db.confirmPoseTags(["本机侧身"], for: pending, on: shot)
                    let withdrawn = try db.confirmPoseTags(nil, for: right, on: shot, sharing: true)
                    var revised = withdrawn.person!
                    revised.colors?.iris = ["橙", "蓝"]
                    _ = try db.savePerson(revised, on: shot, replacing: withdrawn)
                    return
                }
                let conflict = try db.peopleConflict(right)!
                precondition(conflict.person?.pose?.tags == ["持剑"] && right.person?.pose?.tags == nil)
                let pending = try db.personIndex()
                precondition(!PhotoSearch(include: [.pose("持剑")], candidates: true).matches(shot, stars: nil, people: pending))
                precondition(!PhotoSearch(include: [.pose("本机侧身")]).matches(shot, stars: nil, people: pending))
                precondition(!PhotoSearch(exclude: [.pose("坐姿")]).matches(shot, stars: nil, people: pending))
                precondition((try? db.confirmPoseTags([], for: right, on: shot, sharing: true)) == nil)
                try db.resolvePeople(left, against: db.peopleConflict(left)!, keepLocal: true)
                // The local role alone cannot hide a disputed shared subject
                // and make a whole-frame exclusion appear certain.
                var ignored = right.person!
                ignored.role = .ignored
                let hidden = try db.savePerson(ignored, on: shot, replacing: right)
                let disputed = try db.personIndex()
                guard !PhotoSearch(exclude: [.pose("持剑")]).matches(shot, stars: nil, people: disputed) else {
                    throw fault("主次人物与忽略的冲突未解决时，不能凭本机忽略排除共享姿势")
                }
                let restored = try db.savePerson(right.person!, on: shot, replacing: hidden)
                try db.resolvePeople(restored, against: conflict, keepLocal: true)
                try db.exchangePeople(device, frames: frames)
                let saved = try db.people(on: shot).first { $0.id == left.id }!
                let resolved = try db.personIndex()
                guard PhotoSearch(include: [.pose("本机侧身")]).matches(shot, stars: nil, people: resolved) else {
                    throw fault("同一人物框的妆造冲突解决后应保留本机姿势")
                }
                try db.confirmPoseTags(["站姿"], for: saved, on: shot, sharing: true)
                return
            }
            if args[4] == "people-search" {
                try db.exchange(device, photos: [shot.evidence!.digest])
                try db.exchangePeople(device, frames: [shot.annotationVersion!])
                let saved = try Ratings(db.url)
                try saved.exchangeViews(device, photos: [shot.evidence!.digest])
                let album = try saved.savedViews().first { $0.name == "金瞳" }!
                let scene = SceneMarks(saved, on: shot)
                let primary = try saved.people(on: shot).first { $0.person?.role == .primary }
                precondition(primary?.person?.pose?.tags == ["持剑", "举左手"])
                precondition(scene.pitch == .up && scene.backgrounds == ["月亮", "枫叶", "花朵"] && saved.knownStars(shot) == 4)
                precondition(album.search.collection == "tag:背景：月亮")
                precondition(album.search.include == [.model("甲"), .hair("深蓝"), .clothing("白"), .iris("金"), .stars(4, nil)])
                let index = try saved.personIndex()
                func matches(_ search: PhotoSearch) -> SearchScope.Results {
                    let scope = SearchScope(ratings: RatingSnapshot(saved), excluded: [], unified: true,
                                            connected: false, filter: .all, search: search, people: index)
                    return scope.run([shot], keep: nil, flag: StopFlag())!
                }
                var combined = album.search
                precondition(matches(combined).photos.count == 1)
                combined.collection = "tag:机位：仰拍"
                precondition(matches(combined).photos.count == 1)
                combined.include.append(.clothing("绿"))
                precondition(matches(combined).photos.isEmpty)
                guard let strict = try Ratings(db.url).savedViews().first(where: { $0.name == "月下枫叶" }) else {
                    throw fault("升级后应补齐含机位与背景的智能相册")
                }
                precondition(strict.search.collection == "album:秋景" && matches(strict.search).photos.count == 1)
                var draft = SearchDraft(PhotoSearch())
                let light = try draft.parse("四星以上、85mm、逆光仰拍、持剑的甘雨",
                                            parser: URL(fileURLWithPath: "web/conditions.js"), library: saved.cosLibrary)
                guard light == "逆光", try draft.search().include == [
                    .stars(4, nil), .focalLength(85, 85), .pitch(.up), .pose("持剑"), .character("甘雨")
                ], try matches(draft.search()).photos.count == 1 else {
                    throw fault("光影应保留为描述，严格条件须命中持剑的同一个人")
                }
                guard let posed = try Ratings(db.url).savedViews().first(where: { $0.name == "持剑的甘雨" }),
                      matches(posed.search).photos.count == 1 else { throw fault("升级后应补齐含姿势的智能相册") }
                let fixture = try Data(contentsOf: URL(fileURLWithPath: "people_search.json"))
                let cases = try JSONSerialization.jsonObject(with: fixture) as! [[Any]]
                for row in cases {
                    var draft = SearchDraft(PhotoSearch())
                    let text = row[0] as! String
                    let remainder = try draft.parse(text, parser: URL(fileURLWithPath: "web/conditions.js"),
                                                    library: saved.cosLibrary)
                    precondition(remainder.isEmpty)
                    draft.candidates = row.count > 2
                    let hits = matches(try draft.search())
                    precondition(hits.photos.count == row[1] as! Int, text)
                    if draft.candidates && !hits.photos.isEmpty {
                        let tentative = hits.evidence[shot.id]?.contains("人工候选 · Web · 服装 羽") == true
                        precondition(tentative == (row.count == 3), text)
                    }
                }
                let bookmark = SavedView(scope: .nas, order: .ascending, search: posed.search, photo: saved.identity(shot))
                try saved.confirmPoseTags(["本机旧标注"], for: primary!, on: shot)
                let privateAlbum = SavedView(name: "未同意", search: PhotoSearch(exclude: [.pose("本机旧标注")]))
                precondition((try? saved.saveView(privateAlbum)) == nil)
                try saved.saveView(bookmark, sharePoseTerms: true)
                try saved.exchangeViews(device, photos: [shot.evidence!.digest])
                return
            }
            if args[4] == "people-add" {
                try db.cosLibrary.add(CosEntry(id: "w", type: .work, name: "海"))
                try db.cosLibrary.add(CosEntry(id: "c", type: .character, name: "鱼", links: ["w"],
                    aliases: ["Fish"], traits: ["蓝色"], source: source.path,
                    authorized: true, image: Data(contentsOf: source)))
                try db.cosLibrary.add(CosEntry(id: "s", type: .costume, name: "银", links: ["c"], style: "私设"))
                let model = try db.saveProfile(ModelProfile(cn: "蓝"))
                let person = Occurrence(frame: shot.annotationVersion!, box: [0.1, 0.2, 1, 1], role: .primary,
                                        model: model.id.uuidString, look: "春季", session: "2025", representative: true,
                                        cos: CosSelection(work: "w", character: "c", costume: "s"))
                let edit = try db.savePerson(person, on: shot)
                try db.exchangePeople(device, frames: [])
                // The server accepts a revision, then the editor changes it
                // again before its echo arrives. A rollback must replay the
                // two revisions in causal order even though the echo came last.
                var payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(edit)) as! [String: Any]
                payload.removeValue(forKey: "source")
                let reply = try device.call("people.sync", ["edits": [payload]])
                guard reply["receipts"] as? [String] == ["accepted"] else { throw fault("人物首次送达失败") }
                var offline = edit.person!
                offline.look = "银色"
                _ = try db.savePerson(offline, on: shot, replacing: edit)
                try db.exchangePeople(device, frames: [])
                print(model.id.uuidString)
            } else {
                try db.exchangePeople(device, frames: [shot.annotationVersion!])
                let saved = try Ratings(URL(fileURLWithPath: args[3]))
                let local = try saved.people(on: shot)[0]
                if args[4] == "people-restore" {
                    let profiles = try saved.profiles()
                    precondition(profiles.contains { $0.id.uuidString == local.person?.model })
                    precondition(local.person?.look == "银色" && local.person?.cos?.costume == "s")
                    var offline = local.person!
                    offline.look = "金色"
                    _ = try saved.savePerson(offline, on: shot, replacing: local)
                    return
                }
                let shared = try saved.peopleConflict(local)!
                let confirmed = try saved.personIndex()
                precondition(confirmed.matchingSubjects(on: shot, rules: []).isEmpty)
                precondition(shared.source == "Web" && shared.person?.role == .secondary && shared.person?.look == "蓝色")
                precondition(local.person?.look == "金色" && local.person?.cos?.costume == "s")
                precondition(shared.person?.cos == CosSelection(work: "w"))
                let entry = try saved.cosLibrary.entries().first { $0.id == "c" }
                precondition(entry?.image != nil && entry?.source == source.path)
                try saved.resolvePeople(local, against: shared, keepLocal: false)
                try saved.exchangePeople(device, frames: [shot.annotationVersion!])
                let reconciled = try saved.people(on: shot)
                precondition(reconciled == [shared])
                let second = try Ratings(db.directory.appendingPathComponent("other/ratings.sqlite"))
                try second.exchangePeople(device, frames: [shot.annotationVersion!])
                let sharedEntry = try second.cosLibrary.entries().first { $0.id == "c" }
                precondition(sharedEntry?.name == "鱼" && sharedEntry?.image == nil && sharedEntry?.source == nil)
                let copy = try second.people(on: shot)
                precondition(copy == [shared])
            }
            return
        }
        if args.count > 4 {
            let photos = Set([shot.evidence!.digest])
            let copy = db.directory
                .appendingPathComponent("local.jpg")
            if args[4] == "scene-edit" {
                try db.exchange(device, photos: photos)
                let marks = SceneMarks(db, on: shot)
                precondition(marks.pitch == .up && marks.backgrounds == ["月亮"])
                // Another Mac is already looking at an empty strict result.
                let observer = Browser(try Ratings(db.directory.appendingPathComponent("observer/ratings.sqlite")))
                observer.root = source.deletingLastPathComponent().deletingLastPathComponent().path
                observer.sharedDevice = { device }
                func settle() throws {
                    let limit = Date().addingTimeInterval(10)
                    while observer.scanning != nil || observer.checkingProtection {
                        guard Date() < limit else { throw fault("等待共享场景同步超时") }
                        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                    }
                }
                observer.syncShared(using: device, showReport: false, mode: .automatic)
                try settle()
                guard observer.library.count == 1 else { throw fault(observer.notice) }
                observer.applySearch(PhotoSearch(include: [.pitch(.down), .background("枫叶")]))
                precondition(observer.list.isEmpty)
                let browser = Browser(db)
                browser.library = [shot]
                browser.rebuild()
                try browser.editScene(.pitch(.down), on: shot)
                try browser.editScene(.background("枫叶", true), on: shot)
                try db.exchange(device, photos: photos)
                observer.pollProtection()
                try settle()
                guard observer.current?.main == shot.main else { throw fault("自动同步未刷新机位与背景筛选") }
            } else if args[4] == "rollback-add" {
                try db.set(shot, 2)
                try db.exchange(device, photos: photos)
            } else if args[4] == "rollback-offline" {
                let last = try db.history(shot).last!
                _ = try db.undo(last, expecting: last.id)
                try db.set(shot, 3)
                try db.exchange(device, photos: photos)
                precondition(db.conflict(shot) == ["Web": 5, "Mac": 3])
                try db.mark(shot, "album:重连", true)
            } else if args[4] == "rollback-retry" {
                try db.exchange(device, photos: photos)
                let counts = try db.identities.ratingCounts(photos)
                precondition(!counts.missing.isEmpty && db.conflict(shot) == ["Web": 5, "Mac": 3])
            } else if args[4] == "batch" {
                try db.exchange(device, photos: photos)
                let counts = try db.identities.ratingCounts(photos)
                precondition(counts.conflicts == [RatingChange.key(shot.evidence!.digest, nil)])
                precondition(db.knownStars(shot) == 4 && !db.collections(shot).contains("tag:旅途"))
            } else if args[4] == "add" {
                try Data("local".utf8).write(to: copy)
                let local = assemble([["", copy.lastPathComponent]], root: copy.deletingLastPathComponent().path)[0].identified(nil)
                try db.index([local], receipts: [:])
                try db.mark(local, "album:仅本机", true)
                try db.set(shot, 5)
                for field in ["favorite", "tag:日出", "album:一", "album:二"] { try db.mark(shot, field, true) }
                try db.exchange(device, photos: photos)
                try db.mark(shot, "tag:离线", true)
                try db.mark(shot, "album:二", false)
            } else {
                try db.exchange(device, photos: photos)
                let saved = try Ratings(URL(fileURLWithPath: args[3]))
                precondition(saved.knownStars(shot) == 5)
                precondition(saved.collections(shot) == ["tag:清晨", "tag:离线", "album:三"])
                let duplicate = db.directory.appendingPathComponent("duplicate.jpg")
                try fm.copyItem(at: source, to: duplicate)
                let second = assemble([["", duplicate.lastPathComponent]], root: db.directory.path)[0].identified(nil)
                let search = PhotoSearch(collection: "album:三")
                let scope = SearchScope(ratings: RatingSnapshot(saved), excluded: [], unified: false,
                                        connected: false, filter: .all, search: search)
                let matches = scope.run([shot, second], keep: nil, flag: StopFlag())
                precondition(matches?.photos.count == 1 && saved.collections(second) == saved.collections(shot))
                let history = try saved.history(shot, field: "favorite")
                precondition(history.map(\.source) == ["Mac", "Web"])
                let batch = try saved.applyBatch(saved.batch([shot], stars: 3, mode: .append, tags: ["旅途"]))
                try saved.exchange(device, photos: photos)
                _ = try saved.undoBatch(batch)
            }
            return
        }
        let response = try device.call("ratings.sync")
        let page = try JSONDecoder().decode(RatingPage.self, from: JSONSerialization.data(withJSONObject: response))
        try db.identities.receiveRatings(page, after: nil)
        precondition(db.knownStars(shot) == 4)
        print("PASS · Web → Mac 4 星")
    }
}
