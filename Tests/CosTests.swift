import Foundation

func checkCos(_ base: URL, _ jpg: Data) throws {
    let url = base.appendingPathComponent("cos.json")
    let library = CosLibrary(file: url)
    try library.add(CosEntry(id: "a", type: .work, name: "蓝色星源"))
    let first = try CosLibrary(file: url).entries()
    precondition(first.count == 1 && first[0].name == "蓝色星源")
    precondition(first[0].pending && first[0].candidates == ["蓝色星原：旅谣"])
    let batch = """
    [{"id":"s","type":"系列","name":"星"},
     {"id":"b","type":"作品","name":"蓝色星原：旅谣","links":["s"]},
     {"id":"c","type":"角色","name":"月","links":["a","b"],"aliases":["Moon","つき"],
      "traits":["白发"],"source":"自绘","authorized":true,"image":"\(jpg.base64EncodedString())"},
     {"id":"d","type":"角色","name":"月","alternatives":["月神"]}]
    """
    try library.importJSON(Data(batch.utf8))
    for style in ["官方","活动","联动","同人","私设","未知"] {
        try library.add(CosEntry(id: style, type: .costume, name: "冬", links: ["c","b"], style: style))
    }
    let all = try CosLibrary(file: url).entries()
    precondition(all.count == 11 && all[0].pending && all[4].pending)
    precondition(all[2].links == ["s"] && all[3].links == ["a","b"])
    precondition(all[3].image == jpg && all[3].source == "自绘")
    precondition(all[3].traits == ["白发"] && all[3].aliases == ["Moon","つき"])
    precondition(Set(all.compactMap(\.style)).count == 6)

    for invalid in [CosEntry(id: "x", type: .work, name: "作品", source: "官网", image: jpg),
                    CosEntry(id: "a", type: .work, name: "重复"),
                    CosEntry(id: "x", type: .character, name: "角色", links: ["s"])] {
        let data = try JSONEncoder().encode([CosEntry(id: "ok", type: .series, name: "新"), invalid])
        do {
            try library.importJSON(data)
            preconditionFailure("无效资料不应入库")
        } catch {}
        let unchanged = try library.entries()
        precondition(unchanged.count == 11)
    }
}
