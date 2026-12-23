import AppKit

func checkCosCandidates(_ base: URL, encoder: SemanticEncoder) throws {
    let refs = base.appendingPathComponent("references")
    try fm.createDirectory(at: refs, withIntermediateDirectories: true)
    func sample(_ url: URL, _ colors: [CGColor]) {
        let context = CGContext(data: nil, width: 320 * colors.count, height: 320, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for (i, color) in colors.enumerated() {
            context.setFillColor(color)
            context.fill(CGRect(x: 320 * i, y: 0, width: 320, height: 320))
        }
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(dest))
    }
    let red = CGColor(red: 1, green: 0, blue: 0, alpha: 1)
    let blue = CGColor(red: 0, green: 0, blue: 1, alpha: 1)
    sample(base.appendingPathComponent("pair.jpg"), [red, blue])
    let shot = assemble([["", "pair.jpg"]], root: base.path)[0].identified(nil)
    let db = try Ratings(base.appendingPathComponent("ratings.sqlite"))
    try db.index([shot], receipts: [:])
    let library = db.cosLibrary
    let access = AnalysisAccess(folders: [])
    for (name, color) in [("red", red), ("blue", blue)] {
        try library.add(CosEntry(id: name, type: .work, name: name))
        try library.add(CosEntry(id: name + "-role", type: .character, name: name, links: [name]))
        try library.add(CosEntry(id: name + "-look", type: .costume, name: name, links: [name + "-role"], style: "同人"))
        let url = refs.appendingPathComponent(name + ".jpg")
        sample(url, [color])
        try library.authorize(url, for: name + "-look", kind: name == "red" ? .art : .photo,
                              source: "synthetic " + name, access: access)
    }
    let frame = db.annotationFrame(shot)!
    let left = Occurrence(frame: frame, box: [0, 0, 0.5, 1], role: .primary, cos: CosSelection(work: "blue"))
    let right = Occurrence(frame: frame, box: [0.5, 0, 1, 1], role: .secondary)
    let prior = try db.savePerson(left, on: shot)
    let matcher = CosMatcher(library: library, access: access, encoder: encoder)
    let a = try matcher.candidates(on: shot, person: left)
    let b = try matcher.candidates(on: shot, person: right)
    let mixed = PhotoSearch(include: [.work("blue"), .character("red")], candidates: true)
    let proposed = try db.candidateIndex([shot], search: mixed, access: access, encoder: encoder)
    precondition(!proposed.matches([(.work,"blue"), (.character,"red")], on: shot, any: false, candidates: true))
    precondition(a.work.matches.first?.id == "red" && a.character.matches.first?.id == "red-role")
    precondition(a.costume.matches.first?.id == "red-look" && a.costume.matches.first?.reference.kind == .art)
    precondition(b.work.matches.first?.id == "blue" && b.character.matches.first?.id == "blue-role")
    precondition(b.costume.matches.first?.reference.source == "synthetic blue")
    precondition(b.costume.matches.first?.reference.kind == .photo && b.costume.matches.first?.image.width == 320)
    let saved = try db.people(on: shot)
    precondition(saved == [prior])
    print("PASS · per-person Cos crops, artwork/photo evidence and preserved manual selection")
    let rankOnly = encoder.profile == .gemma560
    if rankOnly {
        guard a.character.accepted.isEmpty, b.costume.accepted.isEmpty,
              a.character.unknown == .rankOnly,
              a.character.matches.count == 2 else { throw fault("Gemma 只提供角色候选排名，不能沿用旧的接受门槛") }
        print("PASS · Gemma-only character, outfit and work suggestions without a legacy score gate")
    }
    try library.add(CosEntry(id: "z", type: .work, name: "关注"))
    try library.authorize(refs.appendingPathComponent("red.jpg"), for: "z", kind: .art,
                          source: "synthetic crossover", access: access)
    try library.focus("z", enabled: true)
    let tie = try matcher.candidates(on: shot, person: left)
    precondition(tie.work.unknown == (rankOnly ? .rankOnly : .tie) && tie.work.matches.map(\.id).prefix(2) == ["z", "red"])
    precondition(tie.character.unknown == (rankOnly ? .rankOnly : nil) && tie.character.matches.first?.id == "red-role")
    let discovery = try matcher.candidates(on: shot, person: right)
    precondition(discovery.work.matches.first?.id == "blue")
    precondition(tie.work.accepted.isEmpty && discovery.work.accepted.first?.id == (rankOnly ? nil : "blue"))
    print("PASS · independent work abstention, focus and non-focused work discovery")
    let second = try db.savePerson(right, on: shot)
    sample(base.appendingPathComponent("solo.jpg"), [red])
    let solo = assemble([["", "solo.jpg"]], root: base.path)[0].identified(nil)
    let uncertain = try db.savePerson(Occurrence(frame: db.annotationFrame(solo)!, box: [0,0,1,1], role: .primary), on: solo)
    func review() throws -> ReviewQueue {
        try Ratings(db.url).reviewQueue([shot, shot, solo], access: access, encoder: encoder)
    }
    let inbox = try review()
    precondition(inbox.items(.cos).count == 3 && inbox.items(.cos).first?.edit == uncertain)
    if rankOnly {
        precondition(!inbox.items(.low).contains { $0.edit == uncertain })
        precondition(inbox.items(.cos).contains { $0.edit == uncertain && $0.evidence.joined().contains("仅按相关性排序") })
    } else {
        precondition(inbox.items(.low).contains { $0.edit == uncertain && $0.evidence.joined().contains("候选接近") })
    }
    precondition(inbox.items(.conflict).contains { $0.edit == prior && $0.evidence.joined().contains("synthetic red") })
    precondition(inbox.items(.unknown).contains { $0.edit == second })
    let visible = try db.people(on: shot)
    precondition(Set(visible.map(\.version)) == [prior.version, second.version])
    try db.keepUnknown(inbox.items(.cos).first { $0.edit == second }!, access: access)
    let remaining = try review()
    precondition(remaining.items(.cos).compactMap(\.edit) == [uncertain, prior])
    precondition(remaining.items(.retained).first?.edit == second)
    try db.keepUnknown(remaining.items(.retained)[0], access: access, enabled: false)
    let restored = try review()
    precondition(restored.items(.cos).count == 3)
    print("PASS · focused ties, conflicting evidence, per-person review, keep unknown and restore")
    let denied = AnalysisAccess(folders: [refs.path])
    let hidden = try CosMatcher(library: library, access: denied, encoder: encoder).candidates(on: shot, person: left)
    precondition(hidden.work.unknown == .missing && hidden.skipped == 3)
    precondition(cacheBase.path.hasPrefix(home.path + "/") && home.path != "/Users/" + NSUserName())
    try fm.createDirectory(at: cacheBase, withIntermediateDirectories: true)
    let cache = cacheBase.appendingPathComponent(UUID().uuidString + ".jpg")
    defer { try? fm.removeItem(at: cache) }
    sample(cache, [blue])
    let alias = base.appendingPathComponent("alias.jpg")
    let original = refs.appendingPathComponent("red.jpg")
    try fm.createSymbolicLink(at: alias, withDestinationURL: original)
    for url in [original, cache, alias] {
        do {
            try library.authorize(url, for: "red", kind: .art, source: "invalid", access: denied)
            preconditionFailure("不能授权被排除的原图、缓存或链接")
        } catch {}
    }
    let redGrant = a.costume.matches.first!.reference
    try library.revoke(redGrant.id)
    let after = try matcher.candidates(on: shot, person: left)
    precondition(!after.character.matches.contains { $0.id == "red-role" } && after.work.matches.first?.id == "z")
    try fm.removeItem(at: original)
    sample(refs.appendingPathComponent("blue.jpg"), [red])
    let expired = try matcher.candidates(on: shot, person: right)
    precondition(expired.character.unknown == .missing && expired.work.matches.isEmpty && expired.skipped == 2)
    do {
        let disabled = CosMatcher(library: library, access: AnalysisAccess(folders: [base.path]), encoder: encoder)
        _ = try disabled.candidates(on: shot, person: right)
        preconditionFailure("不能分析被排除的合照")
    } catch {}
    print("PASS · revoked, missing, replaced and excluded references, cache and link bypass denied")
    var value = right
    value.cos = CosSelection(work: "blue", character: "blue-role", costume: "blue-look")
    let approved = try db.savePerson(value, on: shot, replacing: second)
    try db.authorizeReference(approved, on: shot, source: "synthetic pair", access: access)
    sample(base.appendingPathComponent("test.jpg"), [blue])
    let other = assemble([["", "test.jpg"]], root: base.path)[0].identified(nil)
    try db.index([shot, other], receipts: [:])
    let test = Occurrence(frame: db.annotationFrame(other)!, box: [0, 0, 1, 1], role: .primary)
    let target = try db.savePerson(test, on: other)
    let manager = LocalAnalysis(db: db, access: access, authorized: { true },
                                settings: SemanticSettings(runtime: encoder.runtime, selected: encoder.profile), resources: encoder.resources)
    let checked = try manager.run(.cos, .retry, on: [other, other])
    precondition(checked.total == 1 && checked.covered == 1 && checked.failed.isEmpty)
    // A coverage check cannot consume the reviewer's new candidate indicators.
    let history = try db.recheckCos([other, other, shot], matcher: matcher)
    precondition(history.rows.count == 1 && history.rows[0].edit.id == target.id)
    precondition(history.rows[0].added == ["blue", "blue-role", "blue-look"])
    let again = try Ratings(db.url).recheckCos([other], matcher: matcher)
    precondition(again.rows.count == 1 && again.rows[0].added.isEmpty)
    precondition(again.rows[0].labels == history.rows[0].labels)
    let search = PhotoSearch(include: [.character("blue")], candidates: true)
    func lookup(_ policy: AnalysisAccess = access) throws -> SearchScope.Results {
        let candidates = try db.candidateIndex([other], search: search, access: policy, encoder: encoder)
        let scope = SearchScope(ratings: RatingSnapshot(db), excluded: [], unified: true,
                                connected: true, filter: .all, search: search, people: candidates)
        return scope.run([other], keep: nil, flag: StopFlag(), access: policy)!
    }
    let found = try lookup()
    precondition(found.photos.first?.id == other.id && found.evidence[other.id]?.first?.contains("AI 候选") == true)
    let excluded = try lookup(AnalysisAccess(folders: [base.path]))
    precondition(excluded.photos.isEmpty)
    let unchanged = try db.people(on: shot)
    precondition(Set(unchanged.map(\.version)) == [prior.version, approved.version])
    print("PASS · historic recheck deduplicates copies and preserves manual corrections across restart")
    try db.rejectCos("blue-role", for: target, on: other)
    let vetoed = try lookup()
    precondition(vetoed.photos.isEmpty)
    var correction = test
    correction.cos = CosSelection(work: "red")
    let corrected = try db.savePerson(correction, on: other, replacing: target)
    try AnalysisLifecycle(directory: db.directory).clear()
    let filtered = try Ratings(db.url).recheckCos([other], matcher: matcher)
    precondition(filtered.rows.count == 1 && filtered.rows[0].labels == ["blue-look"])
    let savedAfter = try db.people(on: other)
    precondition(savedAfter == [corrected])
    print("PASS · manual veto and corrected work survive analysis clearing and recheck")
    let fromPhoto = try matcher.candidates(on: other, person: test, confirmed: db.referenceIsCurrent)
    let match = fromPhoto.character.matches.first
    precondition(match?.id == "blue-role" && match?.reference.kind == .photo && match?.image.width == match?.image.height)
    let same = try matcher.candidates(on: shot, person: left, confirmed: db.referenceIsCurrent)
    precondition(same.character.matches.isEmpty)
    let published = refs.appendingPathComponent("new.jpg")
    sample(published, [blue])
    let old = b.costume.matches.first!.reference
    let before = try db.recheckCos([shot], matcher: matcher)
    precondition(before.rows.isEmpty)
    do {
        try library.updateReference(old.id, with: published, source: "public v2", access: denied)
        preconditionFailure("不能用被排除的公开图片刷新授权")
    } catch {}
    try library.updateReference(old.id, with: published, source: "public v2", access: access)
    let updated = try library.references()
    precondition(updated.count == 3 && !updated.contains { $0.id == old.id })
    let replacement = updated.first { $0.source == "public v2" }!
    let current = try db.recheckCos([shot], matcher: matcher)
    precondition(current.rows.first?.suggestions.first?.reference == replacement.id)
    precondition(current.rows.first?.added == ["blue-role", "blue-look"])
    let onlyPhoto = try db.recheckCos([shot, other], matcher: CosMatcher(library: library, access: denied, encoder: encoder))
    precondition(onlyPhoto.rows.first?.suggestions.first?.reference == match!.reference.id)
    try library.revoke(replacement.id)
    let revoked = try db.recheckCos([shot, other], matcher: matcher)
    precondition(revoked.rows.first?.suggestions.first?.reference == match!.reference.id)
    print("PASS · explicit public reference update, exclusion and revocation preserve independent photo grant")
    value.cos = CosSelection()
    var changed: PeopleEdit?
    let interrupted = Result {
        try db.recheckCos([other], matcher: matcher, progress: { done in
            if done == 1, changed == nil {
                changed = try? db.savePerson(value, on: shot, replacing: approved)
            }
        })
    }
    precondition(changed != nil)
    if case .success(let result) = interrupted {
        precondition(result.rows.isEmpty, "重查期间已失效的实拍授权不得继续展示")
    }
    let stale = try matcher.candidates(on: other, person: test, confirmed: db.referenceIsCurrent)
    precondition(stale.work.matches.isEmpty)
    print("PASS · confirmed photo grant uses the selected crop, skips self and stops after correction")
}
