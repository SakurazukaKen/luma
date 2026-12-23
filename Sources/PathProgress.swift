#if LUMA2
import Foundation

struct PathProgress {
    var total = 0, done = 0, review = 0, undone = 0
    var phase = ""
    let reversing: Bool
    var processed: Int { done + review }
    var summary: String {
        if reversing { return "\(phase) · 已撤销 \(undone) 组 · 待核对 \(review) · 剩余 \(total - processed)" }
        return "\(phase) · 已整理 \(done - undone) 组 · 已撤销 \(undone) · 待核对 \(review) · 剩余 \(total - processed)"
    }
    init(_ batch: PathBatch, phase: String = "整理记录", undo: Bool = false) {
        self.phase = phase
        reversing = undo
        if undo {
            total = batch.moves.lazy.filter { $0.complete && !$0.undone }.count
            return
        }
        total = batch.moves.count
        for move in batch.moves { count(move, 1) }
    }
    mutating func update(from before: PathMove, to after: PathMove) {
        if reversing {
            if after.issue != nil || after.undone { count(after, 1) }
        } else {
            count(before, -1)
            count(after, 1)
        }
    }
    private mutating func count(_ move: PathMove, _ delta: Int) {
        if move.issue != nil { review += delta }
        else if move.complete {
            done += delta
            if move.undone { undone += delta }
        }
    }
}

// Keep an excluded subset separate on mixed days. Never extend its rule
// to unrelated originals that happen to share a capture date.
struct PathRules: Codable, Equatable {
    let ai: Bool, keep: Bool
    var label: String {
        [ai ? "不参与 AI 分析" : "", keep ? "保留本机副本" : ""].filter { !$0.isEmpty }.joined(separator: "、")
    }
    var folder: String { "Luma · " + label }
    var active: Bool { ai || keep }
}

extension Browser {
    func pathRules(_ folder: String) -> PathRules {
        PathRules(ai: aiExclusion(folder) != nil, keep: exclusion(folder) != nil)
    }

    func preserveRules(_ rule: PathRules, at dest: URL) throws {
        let current = pathRules(dest.path)
        guard current != rule else { return }
        guard dest.lastPathComponent == rule.folder, !current.active,
              !fm.fileExists(atPath: dest.path) else {
            throw fault("目标已有不同的保护设置，请重新扫描 · " + dest.path)
        }
        if rule.ai {
            localAIExcluded.insert(dest.path)
            prefs.set(localAIExcluded.sorted(), forKey: "aiExcludedFolders")
        }
        if rule.keep {
            excluded.insert(dest.path)
            prefs.set(excluded.sorted(), forKey: "excludedFolders")
        }
    }
}
#endif
