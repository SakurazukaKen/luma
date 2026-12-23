import Foundation

func checkModels() throws {
    let support = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: support) }
    let root = support.appendingPathComponent("LumaModels/pose-v4/mac", isDirectory: true)
    let resources = URL(fileURLWithPath: fm.currentDirectoryPath)
    func files(_ folders: String, _ names: [String], under base: URL = root) throws {
        for name in names {
            let path = base.appendingPathComponent(folders).appendingPathComponent(name)
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: path)
        }
    }
    func profiles() -> [MacWorkerCapability] {
        MacWorkerModels.discover(in: support, resources: resources, access: AnalysisAccess(folders: []))
    }

    try files(".venv/bin", ["python"])
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent(".venv/bin/python").path)
    try files("model", ["yolox.onnx", "rtmpose-m.onnx", "sam-3d-body-vith-body.onnx"])
    precondition(profiles().isEmpty, "缺少 SAM 许可")
    try files("model", ["LICENSE-SAM.txt"])
    let pose = MacWorkerCapability(profile: RTMPose.guidedModel, runtime: root)
    precondition(profiles() == [pose], "只有 v4 时不报网格")
    try files("model/mhr", ["LICENSE.txt", "rig.npz"])
    precondition(profiles() == [pose])
    try files("model/mhr", ["lod1.npz"])
    precondition(profiles().count == 1 && profiles().first?.surface == true)
    let excluded = AnalysisAccess(folders: [root.path])
    precondition(MacWorkerModels.discover(in: support, resources: resources, access: excluded).isEmpty)
    let face = support.appendingPathComponent("LumaModels/face-v2/mac", isDirectory: true)
    try files("model", ["det_10g.onnx", "LVFace-B_Glint360K.onnx", "SCRFD-README.md"], under: face)
    precondition(profiles().count == 1, "缺少人脸许可时不得报到")
    try files("model", ["LVFace-README.md"], under: face)
    precondition(profiles().count == 2 && profiles().last?.profile == "face/SCRFD-10GF-LVFace-B-Glint360K-sRGB2560-960-v2")
    precondition(profiles().last?.runtime == root, "可复用姿态环境，但模型目录独立")
    precondition(profiles().last?.modelDirectory == face.appendingPathComponent("model", isDirectory: true))
    let excludedFace = AnalysisAccess(folders: [face.path])
    precondition(MacWorkerModels.discover(in: support, resources: resources, access: excludedFace).count == 1)
    try files(".venv/bin", ["python"], under: face)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: face.appendingPathComponent(".venv/bin/python").path)
    precondition(profiles().last?.runtime == face, "优先使用人脸独立环境")
    let model = face.appendingPathComponent("model/det_10g.onnx")
    try fm.removeItem(at: model)
    try fm.createSymbolicLink(at: model, withDestinationURL: root.appendingPathComponent("model/yolox.onnx"))
    precondition(profiles().count == 1, "模型替换为链接立即撤下该能力")
    try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: root.path)
    precondition(profiles().isEmpty)
    print("PASS · 发现阶段只查看本机目录和文件，不加载模型，按许可和 MHR 完整度报到")
}
