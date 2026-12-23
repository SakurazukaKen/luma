import Foundation

// A UI selection is only a proposal. Do not load Python or publish settings
// while discovering a runtime or moving between models.
struct SemanticSetup {
    enum Operation: Equatable {
        case local(SemanticInstallation)
    }

    struct Verified {
        fileprivate let settings: SemanticSettings
        fileprivate let approved: AnalysisAccess

        func enable(_ service: SemanticService, access: AnalysisAccess, replacing old: SemanticSettings? = nil) throws {
            guard approved == access, service.settings == old else {
                throw fault("模型设置或 AI 排除范围已变化，请重新核对")
            }
            try access.checkRuntime(settings.runtime)
            try service.configure(settings)
        }
    }

    let profiles: [SemanticProfile]
    let profile: SemanticProfile = .gemma560
    private var roots = [SemanticProfile: URL]()

    var selection: SemanticInstallation? {
        roots[profile].map { SemanticInstallation(profile: profile, runtime: $0) }
    }

    var operation: Operation? {
        guard let selection, profiles.contains(profile) else { return nil }
        var info = stat()
        guard lstat(selection.runtime.appendingPathComponent(".venv/bin/python", isDirectory: false).path, &info) == 0
        else { return nil }
        if lstat(selection.runtime.appendingPathComponent("model", isDirectory: true).path, &info) == 0 {
            return .local(selection)
        }
        return nil
    }

    mutating func select(root: URL) {
        roots[profile] = root
    }

    init(current: SemanticSettings?, applicationSupport: URL = support.deletingLastPathComponent()) {
        profiles = current == nil ? [.gemma560] : []
        if current == nil { roots[profile] = Self.discover(profile, in: applicationSupport) }
    }

    static func discover(_ profile: SemanticProfile, in base: URL) -> URL? {
        // Inspect just this fixed, user-owned tree. Never follow a model or
        // directory link. A venv can link its interpreter to a local Python.
        func owned(_ url: URL, _ kind: mode_t, allowLink: Bool = false) -> Bool {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_uid == geteuid() else { return false }
            if allowLink && info.st_mode & S_IFMT == S_IFLNK { return true }
            return info.st_mode & S_IFMT == kind && info.st_mode & 0o022 == 0
        }
        guard base.isFileURL, (try? base.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
        else { return nil }
        let path: [String], files: [String]
        var folders = [".venv", ".venv/bin", "model"]
        switch profile {
        case .gemma560:
            path = ["LumaModels", "embeddinggemma-2", "f9972ac22e696a105c482202646979e33e4b5a1e"]
            folders += ["model/1_Pooling", "model/2_Normalize"]
            files = ["model.safetensors", "tokenizer.json", "tokenizer.model", "tokenizer_config.json",
                     "config.json", "config_sentence_transformers.json", "processor_config.json",
                     "preprocessor_config.json", "modules.json", "1_Pooling/config.json", "2_Normalize/config.json",
                     "sentence_bert_config.json", "chat_template.jinja", "README.md"]
        }
        var root = base
        for name in path {
            root.appendPathComponent(name, isDirectory: true)
            guard owned(root, S_IFDIR) else { return nil }
        }
        for dir in folders {
            guard owned(root.appendingPathComponent(dir, isDirectory: true), S_IFDIR) else { return nil }
        }
        guard owned(root.appendingPathComponent(".venv/bin/python", isDirectory: false), S_IFREG, allowLink: true)
        else { return nil }
        for name in files {
            guard owned(root.appendingPathComponent("model/" + name, isDirectory: false), S_IFREG) else { return nil }
        }
        return root
    }
}

extension SemanticSetup.Operation {
    var target: SemanticInstallation {
        switch self {
        case .local(let installation): return installation
        }
    }

    // Invoked only by the explicit enable button. Caller rechecks the live
    // access snapshot on the main queue before publishing these settings.
    func verify(resources: URL, access: AnalysisAccess, flag: StopFlag = StopFlag()) throws -> SemanticSetup.Verified {
        let installation = target
        let root = installation.runtime
        try access.checkRuntime(root)
        guard root.isFileURL,
              try root.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
        else { throw fault("请选择本机磁盘上的模型环境") }
        try flag.checkpoint()
        _ = try installation.encoder(resources: resources, access: access).text("校验")
        let settings = SemanticSettings(runtime: root, selected: installation.profile, mirrorNAS: false)
        return SemanticSetup.Verified(settings: settings, approved: access)
    }
}
