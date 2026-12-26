import Foundation

func testFaceGrouping(_ photos: [Shot]) throws {
    func face(_ x: Float, _ y: Float = 0, right: Bool = false) -> FaceDetection {
        var vector = [Float](repeating: 0, count: FaceDetection.dimensions)
        vector[0] = x
        vector[1] = y
        vector[2] = sqrt(1 - x * x - y * y)
        return FaceDetection(box: right ? [0.6,0.1,0.8,0.4] : [0.1,0.1,0.3,0.4],
                             eyes: [], confidence: 0.95, vector: vector)
    }
    func review(_ frames: [[FaceDetection]]) -> FaceReview {
        var result = FaceReview()
        for (index, faces) in frames.enumerated() {
            result.add(faces, on: photos[index % photos.count], frame: String(index), people: [])
        }
        return result
    }
    let anchors = [face(1), face(0, 1, right: true)]
    for (first, second, accepted): (Float, Float, Bool) in [
        (0.499, 0.1, false), (0.50, 0.47, true), (0.50, 0.471, false),
        (0.649, 0.63, false), (0.65, 0.64, true), (0.65, 0.641, false), (0.69, 0.69, false)
    ] {
        let groups = review([anchors, [face(first, second)]]).groups
        guard groups.map(\.members.count) == (accepted ? [2, 1] : [1, 1, 1]) else {
            throw fault("匿名分组不符合相似度和领先门槛 \(first) / \(second)")
        }
    }
    precondition(!FaceDetection.accepts(0.54, runnerUp: nil) && !FaceDetection.accepts(0.75, runnerUp: 0.71),
                 "模特样本不沿用匿名聚类阈值")
    print("PASS · 匿名分组与模特样本的门槛独立，并列不合并")

    let a = face(0.8), b = face(0.72, right: true)
    for order in [[a, b], [b, a]] {
        let groups = review([[face(1)], order]).groups
        guard groups.map(\.members.count) == [2, 1], groups[0].members.last?.detection == a else {
            throw fault("同框只有领先 0.08 的唯一首选可归组，与人脸顺序无关")
        }
    }
    for other in [face(0.725, right: true), face(0.8, right: true)] {
        precondition(review([[face(1)], [a, other]]).groups.count == 3)
    }
    // The second face prefers a different anchor but nearly ties for the first.
    let ambiguous = review([anchors, [face(0.66), face(0.6, 0.75, right: true)]])
    precondition(ambiguous.groups.map(\.members.count) == [1, 2, 1])
    // A view far from the first face, corroborated by two later views.
    let corroborated = review([[face(1)], [face(0.62)], [face(0.65)], [face(0.38)]]).groups
    precondition(corroborated.map(\.members.count) == [4], "多张一致的自动组样本应接纳偏离首张的侧脸")
    precondition(corroborated[0].scores(face(0.38)).best == 0.55, "新增样本不能盖过强直接匹配")
    let chain = review([[face(1)], [face(0.6)], [face(0)]])
    precondition(chain.groups.map(\.members.count) == [2, 1], "后续成员不能替换固定参照")
    print("PASS · 同框双向唯一与固定参照")

    let fixed = FaceRegion(group: UUID(), action: .rename("保留"), box: a.box)
    for (score, expected): (Float, [Int]) in [(0.76, [1, 1]), (0.86, [1, 1]), (0.90, [2])] {
        var restored = review([[face(1)]])
        restored.add([face(score, right: true), a], on: photos[1], frame: "1", people: [], corrections: [fixed])
        guard restored.groups.map(\.members.count) == expected,
              restored.manual[fixed.group]?.map(\.detection) == [a] else {
            throw fault("同框中的固定成员仍参与反向比较，且不改变人工归属")
        }
    }
    print("PASS · 已纠正的同框人脸仍参与反向比较")
}
