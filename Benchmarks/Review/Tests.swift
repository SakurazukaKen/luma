import Foundation

@main
struct Tests {
  static func main() throws {
    assert(
      throwsError {
        _ = try Copies(
          root: URL(fileURLWithPath: "/tmp"),
          rows: [
            Copy(path: "../outside.jpg", authorization: "synthetic-v1", sha256: "0")
          ])
      })
    let run = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("forms")
    try FileManager.default.createDirectory(at: run, withIntermediateDirectories: false)

    try Data("a".utf8).write(to: run.appendingPathComponent("1.jpg"))
    let copies = try Copies(
      root: run,
      rows: [
        Copy(
          path: "1.jpg", authorization: "synthetic-v1",
          sha256: "ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb")
      ])
    assert((try? copies.verified("1.jpg")) == Data("a".utf8))
    try Data("b".utf8).write(to: run.appendingPathComponent("1.jpg"))
    assert(throwsError { _ = try copies.verified("1.jpg") })
    assert(throwsError { _ = try copies.verified("unlisted.jpg") })
    let poseSpace = ImageSpace(size: [960, 640], area: CGSize(width: 480, height: 320))
    assert(poseSpace.point(CGPoint(x: 300, y: 255)) == [600, 510])
    let normalized = ImageSpace(size: [1, 1], area: CGSize(width: 400, height: 200))
    assert(
      normalized.box(from: CGPoint(x: 500, y: 150), to: CGPoint(x: 100, y: -15)) == [
        0.25, 0, 0.75, 0.75,
      ])
    let template = run.appendingPathComponent("review.json")
    let ballot = Data(
      #"""
      {"snapshot":"one","judgements":[
        {"query":"s","text":"草地","path":"1.jpg","reference":null,"relevant":null},
        {"query":"r","text":"相似","path":"2.jpg","reference":"1.jpg","relevant":null}]}
      """#.utf8)
    try ballot.write(to: template)
    do {
      let session = try Session(run: run)
      try session.save(.vote(true), at: 0)
    }
    let resumed = try Session(run: run)
    let result = try Data(contentsOf: run.appendingPathComponent("review-filled.json"))
    let json = try JSONSerialization.jsonObject(with: result) as! NSDictionary
    let votes = json["judgements"] as! [NSDictionary]
    assert(votes[0]["reference"] is NSNull && votes[0]["relevant"] as? Bool == true)
    assert(votes[1]["relevant"] is NSNull && resumed.nextPending() == 1)
    assert((try? Data(contentsOf: template)) == ballot)
    let another = try Session(run: run)
    try resumed.save(.vote(false), at: 1)
    assert(throwsError { try another.save(.vote(nil), at: 0) })
    try resumed.save(.vote(nil), at: 1)
    let faces = Data(
      #"""
      {"snapshot":"two","photos":{"1.jpg":{"reviewed":false,"detected":[
        {"box":[0.1,0.2,0.3,0.4],"label":null}],"missed":[]}},"splitVerified":false}
      """#.utf8)
    try faces.write(to: template)
    assert(throwsError { try resumed.save(.vote(false), at: 1) })
    let people = try Session(run: run)
    var photo = people.form.photos!["1.jpg"]!
    photo.reviewed = true
    assert(throwsError { try people.save(.photo(photo), at: 0) })
    photo.detected![0].label = Face(kind: "poster")
    photo.missed = [Face(kind: "subject", person: "P1", makeup: "M1", costume: "C1", clear: false)]
    try people.save(.photo(photo), at: 0)
    let saved = try Session(run: run)
    assert(saved.form.photos?["1.jpg"] == photo && saved.nextPending() == nil)
    photo.detected = []
    assert(throwsError { try people.save(.photo(photo), at: 0) })
    let draft = try Session(run: run, reviewer: "B")
    assert(draft.nextPending() == 0)

    let cos = Data(
      #"""
      {"snapshot":"three","splitVerified":false,"heldOutRoles":[],"sampleVerified":false,
       "photos":{"1.jpg":{"reviewed":false,"subjects":[]}}}
      """#.utf8)
    try cos.write(to: template)
    let roles = try Session(run: run, reviewer: "C")
    var role = roles.form.photos!["1.jpg"]!
    role.subjects = [
      Subject(box: [0.2, 0.3, 0.8, 0.7], person: "P1", work: "作品", role: "R1", tags: ["mirror"])
    ]
    role.reviewed = true
    try roles.save(.photo(role), at: 0)
    let cosJSON =
      try JSONSerialization.jsonObject(with: Data(contentsOf: roles.destination)) as! NSDictionary
    let cosPhotos = cosJSON["photos"] as! [String: NSDictionary]
    assert((cosPhotos["1.jpg"]!["subjects"] as! [NSDictionary])[0]["costume"] is NSNull)
    let pose = Data(
      #"""
      {"snapshot":"four","photos":{"1.jpg":{"reviewed":false,"subjects":[],"size":[960,640],"pitch":null}},"splitVerified":false}
      """#.utf8)
    try pose.write(to: template)
    assert(throwsError { _ = try Session(run: run, reviewer: "../D") })
    try FileManager.default.createSymbolicLink(
      at: run.appendingPathComponent("filled-X.json"), withDestinationURL: template)
    assert(throwsError { _ = try Session(run: run, reviewer: "X") })
    let poses = try Session(run: run, reviewer: "D")
    var picture = poses.form.photos!["1.jpg"]!
    picture.reviewed = true
    picture.subjects = [
      Subject(
        box: [0, 0, 960, 640], clear: true, back: false, cropped: false, occluded: false,
        visible: ["leftKnee": [600, 510]])
    ]
    try poses.save(.photo(picture), at: 0)
    let restored = try Session(run: run, reviewer: "D")
    assert(restored.form.photos?["1.jpg"] == picture)
    picture.subjects![0].visible!["leftKnee"] = [1024, 832]
    assert(throwsError { try poses.save(.photo(picture), at: 0) })
  }

  static func throwsError(_ block: () throws -> Void) -> Bool {
    do {
      try block()
      return false
    } catch { return true }
  }
}
