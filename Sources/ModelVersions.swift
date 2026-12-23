import Foundation

struct SemanticInstallation: Codable, Equatable {
    let profile: SemanticProfile
    let runtime: URL

    func encoder(resources: URL, access: AnalysisAccess) throws -> SemanticEncoder {
        try access.checkRuntime(runtime)
        return SemanticEncoder(runtime: runtime, resources: resources, profile: profile)
    }
}
