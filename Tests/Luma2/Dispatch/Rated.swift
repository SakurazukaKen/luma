import Foundation

// Only the mac owner may use jobs.rated. No inventory or photo fields are part
// of this protocol. The three modules may have different frame counts.
final class QueueOwner: MacRatingDevice {
    let serviceID = "test-service"
    var pairingID = "mac-owner"
    var policy = "2.1"
    var paused = false
    var writes = [Bool]()
    var backfillPaused = false
    var responseState: String?
    var beforeResponse: (() -> Void)?
    var processing = 1

    func call(_ operation: String, _ fields: [String: Any]) throws -> [String: Any] {
        guard !Thread.isMainThread, operation == "jobs.rated" else { throw fault("Expected only background jobs.rated") }
        if Set(fields.keys) == ["policy", "backfillPaused"], let value = fields["backfillPaused"] as? Bool {
            guard fields["policy"] as? String == policy else { return ["state": "stale"] }
            backfillPaused = value
            policy += ".1"
        } else if !fields.isEmpty {
            guard Set(fields.keys) == ["policy", "paused"], let value = fields["paused"] as? Bool else {
                throw fault("Unexpected queue fields")
            }
            writes.append(value)
            guard fields["policy"] as? String == policy else { return ["state": "stale"] }
            paused = value
            policy = "2.\(writes.count + 1)"
        }
        beforeResponse?()
        if let responseState { return ["state": responseState] }
        let workers: [[String: Any]] = [
            ["id": "a0000000-0000-4000-8000-000000000001", "name": "Studio", "online": true,
             "pressure": "editing", "active": 0, "compatible": true],
            ["id": "a0000000-0000-4000-8000-000000000002", "name": "Studio", "online": true,
             "pressure": "", "active": 1, "compatible": true],
            ["id": "b0000000-0000-4000-8000-000000000003", "name": "Mini", "online": false,
             "pressure": NSNull(), "active": 0, "compatible": false]]
        let modules: [[String: Any]] = [
            ["module": "face", "enabled": false, "total": 0, "waiting": 0, "active": 0,
             "completed": 0, "held": 0, "failed": 0, "workers": []],
            ["module": "gemma", "enabled": true, "total": 5, "waiting": 5, "active": 0,
             "completed": 0, "held": 0, "failed": 0, "workers": []],
            ["module": "pose", "enabled": true, "total": 8, "waiting": 2, "active": processing,
             "completed": 3, "held": 1, "failed": 1, "workers": workers]]
        return ["state": "ok", "paused": paused, "backfillPaused": backfillPaused, "policy": policy, "rated": 7, "modules": modules]
    }
}

func checkRated() throws {
    func summary(_ module: String, outputs: Int?) throws -> String? {
        var row: [String: Any] = ["module": module, "enabled": true, "total": 8, "completed": 3,
                                  "waiting": 5, "active": 0, "held": 0, "failed": 0, "workers": []]
        row["outputs"] = outputs
        let data = try JSONSerialization.data(withJSONObject: row)
        return try JSONDecoder().decode(NASRatedQueue.Progress.self, from: data).outputSummary
    }
    guard try summary("pose", outputs: 2) == "有网格 2 张 · 未生成 1 张",
          try summary("face", outputs: 1) == "已有人脸结果 1 张",
          try summary("pose", outputs: nil) == nil, try summary("face", outputs: 4) == nil else {
        throw fault("Result coverage must count processed frames only and tolerate earlier servers")
    }
    let owner = QueueOwner()
    let panel = NASRatedSession(paired: { owner })
    panel.setVisible(true)
    try waitUntil { !panel.busy }
    guard let status = panel.report, status.rated == 7, status.modules.map(\.module) == [.pose, .gemma, .face],
          !status.paused, status.modules[0].total == 8, status.modules[0].completed == 3,
          status.modules[0].workers.first(where: { $0.active > 0 })?.id.hasSuffix("00000002") == true,
          !status.modules[2].enabled, owner.writes.isEmpty else {
        throw fault("Expected a read-only overview of rated photos and actual leases")
    }
    print("PASS · rated photos, frame totals and actual worker without inventory, selection or auto-enrollment")
    panel.setVisible(false)
    owner.processing = 3
    panel.setVisible(true)
    try waitUntil { !panel.busy }
    guard panel.report == nil, !panel.message.isEmpty else { throw fault("Mismatched counts allowed queue controls") }
    panel.setVisible(false)
    owner.processing = 1
    owner.policy = " "
    panel.setVisible(true)
    try waitUntil { !panel.busy }
    guard panel.report == nil else { throw fault("Empty queue control policy accepted") }
    panel.setVisible(false)
    print("PASS · inconsistent progress and invalid policy rejected")
    owner.policy = "2.1"
    panel.setVisible(true)
    try waitUntil { !panel.busy }
    guard let running = panel.report else { throw fault("Missing current queue") }
    panel.toggle(running)
    panel.toggle(running)
    try waitUntil { !panel.busy }
    guard let paused = panel.report, paused.paused, paused.modules[0].active == 1,
          paused.modules[0].completed == 3, owner.writes == [true] else {
        throw fault("A single pause must leave current work and progress intact")
    }
    panel.toggle(running)
    panel.toggle(paused)
    try waitUntil { !panel.busy }
    guard panel.report?.paused == false, owner.writes == [true, false] else {
        throw fault("Resuming must use the new policy, ignoring stale controls")
    }
    print("PASS · pause and resume with the displayed policy, no duplicate control")
    guard let report = panel.report else { throw fault("Missing Gemma policy") }
    panel.toggle(report, backfill: true)
    try waitUntil { !panel.busy }
    guard panel.report?.backfillPaused == true, panel.report?.paused == false, owner.writes == [true, false] else {
        throw fault("Pausing Gemma backfill should not pause other requests")
    }
    print("PASS · full-library Gemma backfill paused independently")
    guard let previous = panel.report else { throw fault("Missing running state") }
    owner.policy = "9.17"
    panel.toggle(previous)
    try waitUntil { !panel.busy }
    guard panel.report?.policy == "9.17", panel.report?.paused == false, owner.writes == [true, false, true],
          !panel.message.isEmpty else { throw fault("Stale toggle should only read the other owner's choice") }
    print("PASS · concurrent owner changes force a fresh read, never a replayed write")
    guard let approved = panel.report else { throw fault("Missing approved report") }
    owner.pairingID = "replacement"
    panel.toggle(approved)
    try waitUntil { !panel.busy }
    guard panel.report == nil, owner.writes.count == 3 else { throw fault("Old controls crossed a pairing change") }
    owner.beforeResponse = { owner.pairingID = "replacement-2" }
    panel.refresh()
    try waitUntil { !panel.busy }
    owner.beforeResponse = nil
    guard panel.report == nil else { throw fault("Late read belonged to a previous pairing") }
    panel.setVisible(false)
    print("PASS · replacement pairing rejects an old decision and the previous owner's late reply")
    owner.beforeResponse = { DispatchQueue.main.async { panel.setVisible(false) } }
    panel.setVisible(true)
    try waitUntil { !panel.busy }
    owner.beforeResponse = nil
    panel.refresh()
    guard !panel.busy, panel.report == nil else { throw fault("Hidden progress was refreshed or restored by a late reply") }
    panel.setVisible(true)
    try waitUntil { !panel.busy }
    guard panel.report?.policy == "9.17" else { throw fault("Returning to the app did not restore current progress") }
    panel.setVisible(false)
    print("PASS · hidden view ignores outstanding replies, refreshes upon return")
    let missing = NASRatedSession(paired: { nil })
    missing.setVisible(true)
    try waitUntil { !missing.busy }
    guard missing.needsPairing, missing.report == nil, missing.message.contains("配对") else {
        throw fault("An unpaired Mac needs a direct route to device settings")
    }
    missing.setVisible(false)
    let worker = NASRatedSession(paired: { throw DeviceFailure.forbidden })
    worker.setVisible(true)
    try waitUntil { !worker.busy }
    guard worker.report == nil, worker.needsPairing else { throw fault("Worker credentials cannot control owner queue") }
    worker.setVisible(false)
    for state in ["disabled", "offline", "invalid"] {
        owner.responseState = state
        panel.setVisible(true)
        try waitUntil { !panel.busy }
        guard panel.report == nil, !panel.message.isEmpty, !panel.needsPairing else {
            throw fault("Invalid control state for \(state)")
        }
        panel.setVisible(false)
    }
    print("PASS · pairing help stays separate from unavailable or unapproved service")
}
