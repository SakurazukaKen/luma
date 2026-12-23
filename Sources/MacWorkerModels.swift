#if LUMA2
import Foundation

enum MacWorkerModels {
    // Only the fixed user-owned installation trees. Neither a task payload
    // nor a saved local library, CLI option or network path chooses code.
    static func discover(in base: URL = support.deletingLastPathComponent(),
                         resources: URL, access: AnalysisAccess) -> [MacWorkerCapability] {
        #if arch(arm64)
        guard #available(macOS 14, *), base.isFileURL,
              (try? base.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else { return [] }
        func bundled(_ names: String...) -> Bool {
            names.allSatisfy { fm.isReadableFile(atPath: resources.appendingPathComponent($0 + ".py").path) }
        }
        func executable(_ root: URL) -> Bool {
            let python = root.appendingPathComponent(".venv/bin/python")
            return (try? access.checkRuntime(root)) != nil
                && (try? python.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
                && fm.isExecutableFile(atPath: python.path)
        }
        guard bundled("Semantic/mac_worker") else { return [] }
        var result = [MacWorkerCapability]()
        for profile in [SemanticProfile.shared, .gemma560] {
            guard bundled("Semantic/encoder"),
                  profile == .shared ? bundled("Benchmarks/Search/semantic", "Benchmarks/Search/vectors")
                    : bundled("Semantic/embedding_gemma"),
                  let root = SemanticSetup.discover(profile, in: base), executable(root) else { continue }
            result.append(MacWorkerCapability(profile: profile.remoteID, runtime: root, dimensions: profile.dimensions))
        }
        let pose = base.appendingPathComponent("LumaModels/pose-v4/mac", isDirectory: true)
        func trusted(_ path: String) -> Bool {
            var info = stat()
            return lstat(base.appendingPathComponent(path, isDirectory: true).path, &info) == 0
                && info.st_uid == geteuid() && info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o022 == 0
        }
        let poseRuntime = ["LumaModels", "LumaModels/pose-v4", "LumaModels/pose-v4/mac",
                           "LumaModels/pose-v4/mac/.venv", "LumaModels/pose-v4/mac/.venv/bin"].allSatisfy(trusted)
            && executable(pose)
        if poseRuntime, trusted("LumaModels/pose-v4/mac/model"), RTMPose.guidedFilesPresent(pose),
           bundled("Semantic/rtmpose", "Semantic/sam_body", "Semantic/pose_metal") {
            let mesh = trusted("LumaModels/pose-v4/mac/model/mhr") && RTMPose.surfaceFilesPresent(pose)
                && (try? access.checkRuntime(pose, models: "model/mhr")) != nil && bundled("Semantic/sam_surface")
            result.append(MacWorkerCapability(profile: RTMPose.guidedModel, runtime: pose, surface: mesh))
        }
        // LVFace uses either its own venv or the compatible pose venv. Model
        // selection never follows the interpreter into another installation.
        let face = base.appendingPathComponent("LumaModels/face-v2/mac", isDirectory: true)
        let models = face.appendingPathComponent("model", isDirectory: true)
        let assets = ["det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md", "LVFace-README.md"]
        if bundled("Benchmarks/Faces/detector", "Semantic/rtmpose"),
           ["LumaModels", "LumaModels/face-v2", "LumaModels/face-v2/mac", "LumaModels/face-v2/mac/model"].allSatisfy(trusted),
           (try? access.checkRuntime(face)) != nil,
           (try? models.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true,
           assets.allSatisfy({ name in
               var info = stat()
               let path = models.appendingPathComponent(name).path
               return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_size > 0
                   && info.st_nlink == 1 && fm.isReadableFile(atPath: path)
           }) {
            let own = trusted("LumaModels/face-v2/mac/.venv") && trusted("LumaModels/face-v2/mac/.venv/bin") && executable(face)
            if own || poseRuntime {
                result.append(MacWorkerCapability(profile: MacWorkerCapability.faceProfile, runtime: own ? face : pose,
                                                  modelDirectory: models))
            }
        }
        return result
        #else
        return []
        #endif
    }

    static func start(_ capability: MacWorkerCapability, resources: URL, pressure: @escaping () -> Bool) throws -> MacWorkerProcess {
        try MacWorkerProcess(interpreter: capability.runtime.appendingPathComponent(".venv/bin/python"),
                             script: resources.appendingPathComponent("Semantic/mac_worker.py"),
                             capability: capability, pressure: pressure)
    }
}
#endif
