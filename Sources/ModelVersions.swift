import Foundation

struct SemanticInstallation: Codable, Equatable {
    let profile: SemanticProfile
    let runtime: URL

    func encoder(resources: URL, access: AnalysisAccess) throws -> SemanticEncoder {
        try access.checkRuntime(runtime)
        return SemanticEncoder(runtime: runtime, resources: resources, profile: profile)
    }
}

struct ModelComparison {
    struct Sample {
        let installation: SemanticInstallation
        let photos: [Shot]
        let queryMS: Double
    }
    let current, candidate: Sample
    let query: String
    fileprivate let settings: SemanticSettings
    fileprivate let access: AnalysisAccess
}

// Comparisons run on the analysis queue. Searches keep using the published
// pair until an explicit switch. No staged job can select itself after a crash.
extension SemanticService {
    func compare(_ shots: [Shot], query: String, runtime: URL, profile: SemanticProfile? = nil,
                 access: AnalysisAccess, flag: StopFlag = StopFlag()) throws -> ModelComparison {
        try flag.checkpoint()
        guard let settings, !settings.paused, !shots.isEmpty, shots.count <= 24,
              shots.allSatisfy(access.allows),
              RecycledCopies(directory: directory).visible(shots).count == shots.count
        else { throw fault("请启用分析并选择 1–24 张允许分析的照片") }
        let candidate = SemanticInstallation(profile: profile ?? settings.profile.other, runtime: runtime)
        func authorized() -> Bool { !flag.value && self.settings == settings }
        func run(_ model: SemanticInstallation) throws -> ModelComparison.Sample {
            let index = try SemanticIndex(directory: directory, profile: model.profile)
            guard try index.policyToken() == access.token else { throw fault("共享授权已变化") }
            let encoder = try model.encoder(resources: resources, access: access)
            _ = try encoder.text("校验")
            for shot in shots {
                try flag.checkpoint()
                try autoreleasepool {
                    _ = try access.stamps(shot)
                    try index.analyze(shot, access: access, encoder: encoder, authorized: authorized)
                }
            }
            let start = ProcessInfo.processInfo.systemUptime
            let hits = try index.rank(shots, query: encoder.text(query), flag: flag)
            let ms = 1000 * (ProcessInfo.processInfo.systemUptime - start)
            guard authorized(), hits.coverage == shots.count, try index.policyToken() == access.token
            else { throw fault("样本或授权已变化，请重新比较") }
            return ModelComparison.Sample(installation: model, photos: hits.photos, queryMS: ms)
        }
        return try ModelComparison(current: run(settings.installation), candidate: run(candidate), query: query,
                                   settings: settings, access: access)
    }

    func activate(_ trial: ModelComparison, access: AnalysisAccess,
                  authorized: () throws -> Bool = { true }) throws {
        guard trial.access == access, settings == trial.settings, try authorized() else {
            throw fault("授权或设置已变化，请重新比较")
        }
        try publish(trial.candidate.installation, replacing: trial.settings, access: access,
                    verified: trial.candidate.photos, authorized: authorized)
    }

    func rollback(access: AnalysisAccess, authorized: () throws -> Bool = { true }) throws {
        guard let settings, let prior = settings.previous else { throw fault("尚无可回退版本") }
        guard try authorized() else { throw fault("授权已变化或操作已取消") }
        try publish(prior, replacing: settings, access: access, verified: [], authorized: authorized)
    }

    private func publish(_ target: SemanticInstallation, replacing expected: SemanticSettings,
                         access: AnalysisAccess, verified: [Shot], authorized: () throws -> Bool) throws {
        let encoder = try target.encoder(resources: resources, access: access)
        let query = try encoder.text("校验")
        let index = try SemanticIndex(directory: directory, profile: target.profile)
        for shot in verified { _ = try access.stamps(shot) }
        guard try index.rank(verified, query: query, flag: StopFlag()).coverage == verified.count,
              try index.policyToken() == access.token, settings == expected,
              RecycledCopies(directory: directory).visible(verified).count == verified.count
        else { throw fault("样本、设置或授权已变化，请重新核对") }
        var next = expected
        next.previous = expected.installation
        next.selected = target.profile
        next.runtime = target.runtime
        // Comparison and rollback authorize local use only.
        next.mirrorNAS = false
        guard try authorized(), settings == expected else { throw fault("授权或设置已变化，或操作已取消") }
        try configure(next)
    }
}
